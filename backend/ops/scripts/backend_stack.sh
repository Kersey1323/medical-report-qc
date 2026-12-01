#!/usr/bin/env bash
# 本地后端一键启停。只管理本脚本启动的进程，不会去杀别人起的服务。
#
# 用法：
#   backend/ops/scripts/backend_stack.sh start [retrieval|api|worker ...]
#   backend/ops/scripts/backend_stack.sh stop  [retrieval|api|worker ...]
#   backend/ops/scripts/backend_stack.sh restart [retrieval|api|worker ...]
#   backend/ops/scripts/backend_stack.sh status
#   backend/ops/scripts/backend_stack.sh logs [retrieval|api|worker]
#
# 不带服务名时操作全部三个后端进程。启动顺序固定为：检索 -> 业务 API -> worker；
# 停止顺序相反。前端仍用 npm run dev 单独启动。

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
ROOT_DIR="$(cd -- "$BACKEND_DIR/.." && pwd)"

PYTHON="$ROOT_DIR/.venv/bin/python"
RETRIEVAL_PYTHON="$BACKEND_DIR/.venv-retrieval/bin/python"
VAR_DIR="${BACKEND_STACK_VAR_DIR:-$ROOT_DIR/var}"
RUN_DIR="$VAR_DIR/run/backend-stack"
LOG_DIR="$VAR_DIR/logs/backend-stack"

API_PORT=5100
RETRIEVAL_PORT=8102
ALL_SERVICES=(retrieval api worker)

STARTED_THIS_RUN=()

info() { printf '[backend] %s\n' "$*"; }
die() { printf '[backend] 错误：%s\n' "$*" >&2; exit 1; }

valid_service() {
  case "$1" in
    retrieval|api|worker) return 0 ;;
    *) return 1 ;;
  esac
}

pid_file() { printf '%s/%s.pid\n' "$RUN_DIR" "$1"; }
log_file() { printf '%s/%s.log\n' "$LOG_DIR" "$1"; }

service_pid() { cat "$(pid_file "$1")" 2>/dev/null || true; }

expected_marker() {
  case "$1" in
    retrieval) printf 'retrieval_runtime.main:app' ;;
    api)       printf 'app.main:app' ;;
    worker)    printf 'app.tasks.celery_app' ;;
  esac
}

# PID 文件可能过期，甚至 PID 被其他进程复用，所以除了 kill -0 再核对命令行。
is_running() {
  local name="$1" pid marker cmdline
  pid="$(service_pid "$name")"
  [[ -n "$pid" ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  marker="$(expected_marker "$name")"
  if [[ -r "/proc/$pid/cmdline" ]]; then
    cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
    [[ "$cmdline" == *"$marker"* ]] || return 1
  fi
  return 0
}

# worker 没有监听端口，只能按进程名找。输出用空格分隔的 pid 列表。
# 只认解释器是 python 的进程，避免把命令行里恰好带关键字的 shell / grep 也算进来。
external_worker_pids() {
  command -v pgrep >/dev/null 2>&1 || return 0
  local pid exe
  for pid in $(pgrep -f -- "$(expected_marker worker)" 2>/dev/null || true); do
    exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)"
    [[ "${exe##*/}" == python* ]] || continue
    printf '%s ' "$pid"
  done
}

port_listening() {
  local port="$1" rows
  if command -v ss >/dev/null 2>&1; then
    rows="$(ss -ltnH "sport = :$port" 2>/dev/null || true)"
    [[ -n "$rows" ]]
    return
  fi
  "$PYTHON" - "$port" <<'PY'
import socket, sys
s = socket.socket()
s.settimeout(0.3)
try:
    sys.exit(0 if s.connect_ex(("127.0.0.1", int(sys.argv[1]))) == 0 else 1)
finally:
    s.close()
PY
}

check_retrieval_ready() {
  curl -fsS --max-time 3 "http://127.0.0.1:$RETRIEVAL_PORT/health/ready" 2>/dev/null \
    | "$PYTHON" -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("status")=="success" and d.get("data",{}).get("ready") else 1)' 2>/dev/null
}

check_api_ready() {
  curl -fsS --max-time 5 "http://127.0.0.1:$API_PORT/api/v1/system/summary" 2>/dev/null \
    | "$PYTHON" -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("status")=="success" else 1)' 2>/dev/null
}

wait_until() {
  local description="$1" attempts="$2" check="$3" i
  printf '[backend] 等待%s' "$description"
  for ((i = 1; i <= attempts; i++)); do
    if "$check"; then
      printf ' … 就绪\n'
      return 0
    fi
    printf '.'
    sleep 1
  done
  printf ' … 超时\n'
  return 1
}

show_log_tail() {
  local name="$1" file
  file="$(log_file "$name")"
  if [[ -s "$file" ]]; then
    printf '\n----- %s 最后 30 行日志 (%s) -----\n' "$name" "$file" >&2
    tail -n 30 "$file" >&2
    printf '%s\n' '----------------------------------------' >&2
  fi
}

check_environment() {
  [[ "$(id -u)" != "0" ]] || die "不要用 root 运行。请使用项目普通用户。"
  [[ -f "$BACKEND_DIR/.env" ]] || die "缺少 backend/.env。先执行 cp backend/.env.example backend/.env 并填写配置。"
  [[ -x "$PYTHON" ]] || die "业务 Python 不存在：$PYTHON\n先创建根目录 .venv（见 README「第一次安装」）。"
  [[ -x "$RETRIEVAL_PYTHON" ]] || die "检索 Python 不存在：$RETRIEVAL_PYTHON\n先创建 backend/.venv-retrieval（见 README「第一次安装」）。"
  command -v curl >/dev/null 2>&1 || die "需要 curl 来检查服务健康状态。"
  mkdir -p "$RUN_DIR" "$LOG_DIR"
}

start_service() {
  local name="$1" port="" instance="" pid others=""
  local -a cmd

  if is_running "$name"; then
    info "$name 已在运行（pid $(service_pid "$name")），跳过"
    return 0
  fi
  rm -f "$(pid_file "$name")"

  case "$name" in
    retrieval)
      port="$RETRIEVAL_PORT"
      instance="retrieval"
      cmd=("$RETRIEVAL_PYTHON" -m uvicorn retrieval_runtime.main:app
        --host 127.0.0.1 --port "$RETRIEVAL_PORT" --workers 1)
      ;;
    api)
      port="$API_PORT"
      instance="api"
      cmd=("$PYTHON" -m uvicorn app.main:app
        --host 0.0.0.0 --port "$API_PORT" --workers 1)
      ;;
    worker)
      instance="worker"
      cmd=("$PYTHON" -m celery -A app.tasks.celery_app:celery_app worker
        --pool=threads --concurrency=4 --prefetch-multiplier=1 --loglevel=INFO)
      ;;
  esac

  # 端口被别的进程占着时直接报错，不去猜也不去杀。5555 模型服务不在本脚本管理范围。
  if [[ -n "$port" ]] && port_listening "$port"; then
    info "$name 无法启动：端口 $port 已被其他进程占用"
    info "可能是之前手动启动的同名服务。确认后可先停止它，或直接继续使用现有服务"
    info "查看占用：ss -ltnp 'sport = :$port'"
    return 1
  fi

  # worker 没有端口可查，用进程名兜底，避免两个 worker 同时抢队列任务。
  if [[ "$name" == "worker" ]]; then
    others="$(external_worker_pids)"
    if [[ -n "$others" ]]; then
      info "worker 无法启动：已有 Celery 进程在运行（pid ${others% }）"
      info "如果不是本脚本启动的，请先确认并手动停止，避免两个 worker 同时消费任务"
      return 1
    fi
  fi

  info "启动 $name ..."
  printf '\n===== backend_stack start %s %s =====\n' "$name" "$(date '+%F %T')" \
    >>"$(log_file "$name")"
  (
    cd "$BACKEND_DIR"
    exec nohup env "INSTANCE_ID=$instance" "${cmd[@]}" >>"$(log_file "$name")" 2>&1
  ) &
  pid=$!
  printf '%s\n' "$pid" >"$(pid_file "$name")"
  STARTED_THIS_RUN+=("$name")

  sleep 1
  if ! is_running "$name"; then
    rm -f "$(pid_file "$name")"
    info "$name 启动失败"
    show_log_tail "$name"
    return 1
  fi

  case "$name" in
    retrieval)
      # 索引首次加载约 30 秒，给足时间。
      wait_until "检索索引就绪" 120 check_retrieval_ready || {
        show_log_tail "$name"
        return 1
      }
      ;;
    api)
      wait_until "业务 API 就绪" 120 check_api_ready || {
        show_log_tail "$name"
        return 1
      }
      ;;
    worker)
      sleep 2
      if ! is_running "$name"; then
        info "worker 启动后退出"
        show_log_tail "$name"
        return 1
      fi
      info "worker 已启动；批量任务会通过 Redis 队列进入"
      ;;
  esac
  return 0
}

stop_service() {
  local name="$1" pid timeout i port others=""
  pid="$(service_pid "$name")"

  if ! is_running "$name"; then
    rm -f "$(pid_file "$name")"
    case "$name" in
      retrieval) port="$RETRIEVAL_PORT" ;;
      api)       port="$API_PORT" ;;
      *)         port="" ;;
    esac
    if [[ -n "$port" ]] && port_listening "$port"; then
      info "$name 不在本脚本管理下（端口 $port 有监听），未处理"
      return 0
    fi
    if [[ "$name" == "worker" ]]; then
      others="$(external_worker_pids)"
      if [[ -n "$others" ]]; then
        info "worker 不在本脚本管理下（检测到 Celery 进程 ${others% }），未处理"
        return 0
      fi
    fi
    info "$name 未运行"
    return 0
  fi

  timeout=15
  [[ "$name" == "worker" ]] && timeout=60

  info "停止 $name（pid $pid）..."
  kill -TERM "$pid" 2>/dev/null || true
  for ((i = 0; i < timeout; i++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$(pid_file "$name")"
      info "$name 已停止"
      return 0
    fi
    sleep 1
  done

  info "$name 在 ${timeout}s 内未退出，发送 SIGKILL"
  kill -KILL "$pid" 2>/dev/null || true
  sleep 1
  rm -f "$(pid_file "$name")"
  info "$name 已强制停止"
}

rollback_started() {
  local i
  (( ${#STARTED_THIS_RUN[@]} )) || return 0
  info "启动过程中失败，回滚本次已启动的进程..."
  for ((i = ${#STARTED_THIS_RUN[@]} - 1; i >= 0; i--)); do
    stop_service "${STARTED_THIS_RUN[$i]}"
  done
}

build_wanted() {
  local service
  declare -gA WANTED=()
  if (( $# )); then
    for service in "$@"; do
      valid_service "$service" || die "未知服务：$service（可选 retrieval、api、worker）"
      WANTED["$service"]=1
    done
  else
    for service in "${ALL_SERVICES[@]}"; do
      WANTED["$service"]=1
    done
  fi
}

cmd_start() {
  local service
  check_environment
  build_wanted "$@"

  for service in "${ALL_SERVICES[@]}"; do
    [[ -n "${WANTED[$service]:-}" ]] || continue
    if ! start_service "$service"; then
      rollback_started
      exit 1
    fi
  done

  printf '\n'
  info "后端已启动"
  info "  检索服务  http://127.0.0.1:$RETRIEVAL_PORT"
  info "  业务 API  http://127.0.0.1:$API_PORT"
  info "  工作日志  $LOG_DIR/*.log"
  info "  前端请另开终端：cd $ROOT_DIR/frontend && npm run dev"
}

cmd_stop() {
  local i service
  mkdir -p "$RUN_DIR" "$LOG_DIR"
  build_wanted "$@"

  for ((i = ${#ALL_SERVICES[@]} - 1; i >= 0; i--)); do
    service="${ALL_SERVICES[$i]}"
    [[ -n "${WANTED[$service]:-}" ]] || continue
    stop_service "$service"
  done
  info "停止流程结束"
}

cmd_status() {
  local service pid port state health others=""
  check_environment

  for service in "${ALL_SERVICES[@]}"; do
    case "$service" in
      retrieval) port="$RETRIEVAL_PORT" ;;
      api)       port="$API_PORT" ;;
      worker)    port="-" ;;
    esac

    if is_running "$service"; then
      state="运行中（本脚本）"
      pid="$(service_pid "$service")"
      case "$service" in
        retrieval)
          if check_retrieval_ready; then health="ready"; else health="not-ready"; fi
          ;;
        api)
          if check_api_ready; then health="ok"; else health="not-ready"; fi
          ;;
        worker)
          health="-"
          ;;
      esac
    else
      state="已停止"
      pid="-"
      health="-"
      if [[ "$port" != "-" ]] && port_listening "$port"; then
        state="运行中（外部进程）"
        health="端口被非本脚本进程占用"
      elif [[ "$service" == "worker" ]]; then
        others="$(external_worker_pids)"
        if [[ -n "$others" ]]; then
          state="运行中（外部进程）"
          health="检测到 Celery 进程 ${others% }"
        fi
      fi
    fi
    printf '[%s] 状态：%s；PID：%s；端口：%s；健康：%s\n' \
      "$service" "$state" "$pid" "$port" "$health"
  done

  printf '\n日志目录：%s\n' "$LOG_DIR"
}

cmd_logs() {
  local service="${1:-}"
  mkdir -p "$LOG_DIR"
  if [[ -z "$service" ]]; then
    printf '日志文件：\n'
    for service in "${ALL_SERVICES[@]}"; do
      printf '  %-10s %s\n' "$service" "$(log_file "$service")"
    done
    printf '\n实时查看：%s logs <service>\n' "$0"
    return 0
  fi
  valid_service "$service" || die "未知服务：$service（可选 retrieval、api、worker）"
  tail -n 100 -f "$(log_file "$service")"
}

usage() {
  cat <<EOF
本地后端一键启停（只管理本脚本启动的进程）

用法：
  $(basename "$0") start [retrieval|api|worker ...]
  $(basename "$0") stop  [retrieval|api|worker ...]
  $(basename "$0") restart [retrieval|api|worker ...]
  $(basename "$0") status
  $(basename "$0") logs [retrieval|api|worker]

不带服务名时操作全部：retrieval、api、worker。
启动顺序为 检索 -> 业务 API -> worker，停止顺序相反。
前端不在本脚本内：cd frontend && npm run dev
EOF
}

command="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi

case "$command" in
  start)   cmd_start "$@" ;;
  stop)    cmd_stop "$@" ;;
  restart) cmd_stop "$@"; cmd_start "$@" ;;
  status)  cmd_status ;;
  logs)    cmd_logs "$@" ;;
  help|-h|--help|"") usage ;;
  *) usage >&2; exit 1 ;;
esac
