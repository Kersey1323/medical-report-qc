# 医学影像报告质控系统

一个给医学影像报告做「机器初筛 + 人工复核」的桌面 Web 工具。

医生粘贴或批量导入报告后，系统分别检查四件事，给出能定位回原文的修改建议和检索证据，最后由人在页面上逐条接受、驳回或改写，并可以导出 Excel。

| 检查项 | 做什么 |
| --- | --- |
| 诊断一致性 | 根据影像描述生成参考诊断，再和医生原诊断比对，指出可能不一致的地方 |
| 字符纠错 | 查错字、少字、多字，给出字符级的修改建议 |
| 语法纠错 | 结合检索到的医学表达和教师参考修正句子，同时尽量不动病例事实 |
| 检索定位 | 在相似历史报告里找依据，定位原文中需要核对的片段 |

有两种用法：

- **单份即时质控**：在页面上贴一份报告，边跑边看。结果不写数据库，刷新或离开页面就清空。
- **批量质控**：导入 CSV / XLSX 或选已有报告，创建任务后在后台执行。任务、结果、人工意见都会存进 MySQL，可以重试、复核、导出。

模型给的只是建议，最终判断由人做。系统不会偷偷切换或降级模型，依赖没准备好时会明确报错。

---

## 整体结构

```text
浏览器
  │  :5174  前端 Vite 开发服务器（/api 代理到 5100）
  ▼
业务 API :5100 ──────────> MySQL（报告、任务、结果、复核意见）
  │                        └ Redis（Celery 队列、限流）
  ├──> Celery worker（执行批量质控任务）
  ├──> 模型服务 :5555（独立项目 medicalReportModelService）
  └──> CPU 检索服务 :8102（独立 Python 环境）
```

业务 API 和 worker 本身不加载模型。推理全部通过 5555 的 HTTP 接口完成，检索索引也只放在 8102 的独立环境里。

## 目录

```text
backend/app/                API、数据库、任务编排、四条质控 pipeline
backend/retrieval_runtime/  CPU 检索服务（单独依赖，单独启动）
backend/configs/            在线模型、检索索引、部署模板
backend/prompts/            提示词
backend/ops/                运维脚本（预检、日志清理、systemd 渲染等）
frontend/src/               生产 Web
frontend/src/prototype/     离线演示原型，和生产代码隔离
docs/                       运维、设计、验收、论文方法说明
var/                        上传、导出、日志等运行时文件（不进 Git）
```

---

## 环境要求

- Python 3.11+
- Node.js 22.12+
- MySQL 8，提前建好 schema（默认 `medical_report_qc`）
- Redis，本机默认 DB8 做任务队列、DB9 做限流
- 模型服务 `:5555` 可访问

模型服务在另一个项目 `/mnt/mydrive/project/medicalReportModelService` 里，本仓库不负责启动它。没有它，诊断、字符、语法三项都跑不了。

---

## 第一次安装

下面的命令都在项目根目录 `/mnt/mydrive/project/medical-report-qc` 下执行。

### 1. 装业务后端依赖

```bash
python3.11 -m venv .venv
.venv/bin/python -m pip install -r backend/requirements.lock.txt
.venv/bin/python -m pip install --no-deps -e backend
```

### 2. 装检索服务依赖

检索要装 numpy、LlamaIndex 这些比较重的包，所以单独放一个环境，业务进程不加载它们。

```bash
python3.11 -m venv backend/.venv-retrieval
backend/.venv-retrieval/bin/python -m pip install -r backend/requirements-retrieval.lock.txt
backend/.venv-retrieval/bin/python -m pip install --no-deps -e backend
```

### 3. 配置环境变量

```bash
cp backend/.env.example backend/.env
chmod 600 backend/.env
```

然后编辑 `backend/.env`，至少把这几项改成真实值：

| 变量 | 说明 |
| --- | --- |
| `DATABASE_URL` | MySQL 连接串 |
| `REDIS_BROKER_URL` / `REDIS_URL` | 任务队列 / 限流用的 Redis 库 |
| `MODEL_SERVICE_URL` | 模型服务地址，默认 `http://127.0.0.1:5555` |
| `RETRIEVAL_SERVICE_URL` | 检索服务地址，默认 `http://127.0.0.1:8102` |
| `JUDGE_API_KEY` / `TEACHER_API_KEY` / `LOCALIZER_API_KEY` | 三个在线角色的 API Key，缺一不可 |

在线模型配置在 [backend/configs/profiles.yaml](backend/configs/profiles.yaml)，检索索引位置在 [backend/configs/retrieval.yaml](backend/configs/retrieval.yaml)。

> 本机注意：当前 `backend/.env` 是符号链接，真实内容在 `/home/dell/.config/medical-report-qc/backend.env`，权限 600。不要把 `.env` 提交到 Git。

### 4. 初始化数据库

```bash
cd backend
../.venv/bin/python -m alembic upgrade head
```

### 5. 装前端依赖

```bash
cd frontend
npm ci
```

---

## 日常启动

后端有三个进程（检索、业务 API、worker），前端一个。可以手动逐个起，也可以用一个脚本把后端三个一起拉起。

### 一键启动后端（推荐）

```bash
backend/ops/scripts/backend_stack.sh start
```

脚本按「检索 → 业务 API → worker」的顺序启动，等检索索引加载完成后才继续；中途任何一个失败，会回滚本次已经启动的进程。它只管理自己 pid 文件里的进程，不会去杀别处启动的服务，也不会碰 5555 的模型服务。

常用命令：

```bash
backend/ops/scripts/backend_stack.sh status        # 查看状态和健康检查
backend/ops/scripts/backend_stack.sh logs api      # 实时看某个服务的日志
backend/ops/scripts/backend_stack.sh restart api   # 只重启 API
backend/ops/scripts/backend_stack.sh stop          # 停掉全部，worker 会先等手头任务结束
```

脚本日志在 `var/logs/backend-stack/`。前端不在脚本范围内，仍需执行 `cd frontend && npm run dev`。

如果服务是之前手动启动的，脚本会显示为「运行中（外部进程）」，不会接管或停止它们。想让脚本统一管理，先把这些手动启动的进程停掉，再执行 `start`。

### 手动逐个启动

一共四个进程，各开一个终端。**建议按下面的顺序启动**，前一个就绪后再起下一个。

#### 终端 1：CPU 检索服务（8102）

```bash
cd /mnt/mydrive/project/medical-report-qc/backend
INSTANCE_ID=retrieval .venv-retrieval/bin/python -m uvicorn retrieval_runtime.main:app \
  --host 127.0.0.1 --port 8102 --workers 1
```

首次加载索引大约要 30 秒，可能占用几 GiB 内存。只有「语法纠错」和「检索定位」需要它，但建议一起启动。

#### 终端 2：业务 API（5100）

```bash
cd /mnt/mydrive/project/medical-report-qc/backend
INSTANCE_ID=api ../.venv/bin/python -m uvicorn app.main:app \
  --host 0.0.0.0 --port 5100 --workers 1
```

单份即时质控走的就是这个服务，不经过 worker。

启动时它会尝试恢复上次没跑完的任务；恢复失败只会记日志，不影响 API 启动。

#### 终端 3：Celery worker（批量任务）

```bash
cd /mnt/mydrive/project/medical-report-qc/backend
INSTANCE_ID=worker ../.venv/bin/python -m celery -A app.tasks.celery_app:celery_app worker \
  --pool=threads --concurrency=4 --prefetch-multiplier=1 --loglevel=INFO
```

批量任务靠它执行。只做单份质控的话可以不起；但没有 worker，批量任务会一直停在 pending。

#### 终端 4：前端（5174）

```bash
cd /mnt/mydrive/project/medical-report-qc/frontend
npm run dev
```

### 打开页面

- 本机浏览器：`http://127.0.0.1:5174`
- 局域网其他设备：`http://<服务器局域网IP>:5174`

注意 `0.0.0.0` 只是监听地址，浏览器里要填实际 IP。

### 确认服务是否正常

```bash
# 检索服务
curl http://127.0.0.1:8102/health/ready

# 业务 API + 依赖预检（会顺带检查 MySQL、Redis、模型和检索）
curl http://127.0.0.1:5100/api/v1/system/status
```

两个接口都返回 `"status": "success"`，且 `data.ready` 为 `true`，才算真的可用。

### 停止

脚本启动的用：

```bash
backend/ops/scripts/backend_stack.sh stop
```

手动启动的在对应终端按 `Ctrl+C`。只停自己终端里启动的进程，不要用 `pkill -f uvicorn` 这类命令误伤 5555 的模型服务。

---

## 页面入口

| 地址 | 页面 |
| --- | --- |
| `/#home` 或不带 hash | 展示主页（介绍四项能力和论文方法） |
| `/#overview` | 工作台：统计、近期任务、待复核概览 |
| `/#single` | 单份即时质控 |
| `/#batch` | 批量任务列表与导入 |
| `/#review` | 人工复核：按任务汇总待复核报告 |
| `/#settings` | 运行配置与依赖状态 |

任务详情、报告详情的 URL 会带 run / report / branch 标识，刷新后可恢复。

---

## 使用流程

1. 在 `#single` 贴一份报告直接检查，或者在 `#batch` 导入 CSV / XLSX。
2. 批量任务提交后，选择检查项并启动。后台会按报告、按分支逐项执行。
3. 在任务详情里查看进度；失败的项可以单独重试，不会重跑已经成功的部分。
4. 到 `#review` 进入待复核任务，逐条接受、驳回或修改建议。人工意见按代际保存，重试后不会自动套用旧意见。
5. 需要归档时点击导出，生成 7 个工作表的 XLSX。导出是点击那一刻的快照，之后重新生成会得到新文件。

---

## 测试

后端：

```bash
cd backend
../.venv/bin/python -m pytest tests/unit tests/integration -q
```

前端：

```bash
cd frontend
npm run test        # Vitest 单元测试
npm run build       # TypeScript 检查 + 生产构建
npm run test:e2e    # Playwright 浏览器测试，需要 5100 / 5174 空闲
```

端到端测试会自己起测试 API 和测试 Web，使用独立的测试 MySQL，不会碰业务库。浏览器默认用 `/usr/bin/google-chrome`。

真实模型联调会花钱，需要显式开启：

```bash
cd backend
MEDICAL_QC_REAL_SMOKE=1 ../.venv/bin/python ops/scripts/run_synthetic_acceptance.py \
  --api http://127.0.0.1:5100 --output ../var/acceptance/live-single
```

这只用合成报告做功能验收，不代表医学准确率。

---

## 常见问题

**页面能打开，但提示「无法连接业务服务」**
业务 API（5100）没起，或者 Vite 代理没生效。先确认 `curl http://127.0.0.1:5100/api/v1/system/summary` 有响应。

**预检失败**
看 `GET /api/v1/system/status` 的 `data.branches`，里面会写清楚是模型服务、检索服务、Redis 还是某个 Key 的问题。

**检索启动报 `embedding_provenance_unknown`**
历史索引没有记录 embedding 摘要。本机确认过之后，可以在 `.env` 里设 `ALLOW_UNKNOWN_EMBEDDING_PROVENANCE=true`。生产环境不要随手打开，要先核对索引来源。

**批量任务一直 pending**
worker 没起，或者 worker 连不上 Redis。看 worker 终端和 `var/logs/worker/` 下的日志。

**单份质控刷新后结果没了**
这是设计如此，单份结果只存在当前页面，不落库。要留存请走批量任务。

**端口被占用**
5100、5174、8102 任一被占都会启动失败。先查清占用进程是谁，不要直接杀模型服务。

**日志在哪**
`var/logs/{service}/{instance_id}/pid-{pid}/app/`，按天轮转、保留 30 天。日志清理脚本默认 dry-run：

```bash
cd backend
../.venv/bin/python ops/scripts/prune_logs.py --log-root ../var/logs --older-than-days 30
```

---

## 一些设计上的硬约束

- 内部错误统一返回 HTTP 200，用 `status=error` 和 `detail` 表达；前端只认这个封装，没有样例数据兜底。
- 远端调用状态不确定时不会换新请求 ID 重发，必须先按原 ID 核对。生产要开每 60 秒一次的恢复任务。
- 检索的索引、embedding、CPU 配置、重排模型身份会冻结进任务快照；资产变了就拒绝旧配置，需要新建任务。
- 原文、模型结果、人工意见分开保存。人工意见是追加记录，带 revision，不能覆盖历史。
- 系统没有登录页，只应该部署在受控内网。API、worker、模型接口都不要直接暴露到公网。

---

## 更多文档

- [运行、配置与维护（启动细节、systemd、日志、验收）](docs/operations.md)
- [后端说明](backend/README.md) · [前端说明](frontend/README.md)
- [验收说明与限制](docs/acceptance/README.md)
- [设计文档](docs/design/) · [方法规格](docs/superpowers/specs/) · [实施计划](docs/superpowers/plans/2026-10-15-medical-qc-implementation.md)
- [日志规范](docs/通用项目日志规范.md) · [本项目日志约定](docs/日志落地约定.md)
- [离线审核原型（合成数据）](frontend/prototype/index.html)
