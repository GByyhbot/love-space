# Go 后端迁移：API 契约与黑盒对照套件

## 第三轮隔离与路由核对

在 contracts 根目录执行以下命令。路由表以[实际注册清单](go-route-inventory.md)为准，替代初始报告中的手工估算。请先在 core 的 backend-go 中运行 `go test -count=1 ./...`，由 chi.Walk 核对 Go 路由表。

```powershell
python -m tests.go_parity.isolation --candidate $binary
python -m tests.go_parity.route_inventory --core ../love-go-core
```

独立夹具用 setup、invite、join 建立两个账号。停止播种服务后生成同大小、不同摘要的合成文件及带坐标的记录。分别克隆给 Python 和 Go，双向检查普通照片、个人相册、共享锁定相册、软删动态和未引用文件。每次对照还单独断言可见集合或拒绝结果，结束后校验目录摘要。八个 Go 业务接口均测试匿名、未知和过期会话。

照片游标与 Python 一致，只提供排序位置。换账号或换相册时先按当前会话计算可见集合，再按位置分页。游标内含原页末项的 ID 和时间，不应作为保密凭据或写入日志。

## 第二轮增补

原 157 项对照保留 NTFY 关闭及目录不变断言。新增独立命令用于第一轮照片扩展与第二轮初始化验证，均自动生成合成临时库。下方初始报告的执行历史仅对应原基线。

```powershell
python -m tests.go_parity.photo_cases --candidate $binary
python -m tests.go_parity.ntfy_cases --candidate $binary
```

- Python 脚本候选使用 sys.executable，原生候选仍直接运行。测试用 Python 进程保留已绑定套接字，和 Go 一样通过 stdout 通告实际监听端口，再分别等待 /health 和 /healthz。Python 应用代码保持原样。
- 开启 NTFY 的单独测试在独立副本验证首次创建、关闭不写、已有主题复用、两进程竞争、重启和双向读取。对随机值先验证格式及落库，再复制快照供另一端逐字段比较。没有放宽原比较器。
- Go parity 工作流在两个 PR 上分别检出本 PR 的源提交和另一分支，在每个系统记录两条 SHA 并检查 app 目录 Git 树相同。复核时应同时核对工作流记录的两个 SHA。

## 初始报告

2026-12-27，基线 `78ffc5f`，执行 WorkBuddy B（`go/contracts` 分支）。
范围：`tests/go_parity/` 与 `docs/go-contracts.md`；不修改 `app/` 与其他任何生产代码。

本套件是 Go 只读服务迁移的**独立黑盒验证器**：

- 用真实 Python 基线的 HTTP 接口播种合成数据，停服后用 SQLite `backup()` 生成一致的两个临时副本；
- `--candidate` 同时拉起 Go 可执行文件与 Python 基线，对 5 个核心只读端点逐请求对照；
- `--benchmark` 在固定数据量、并发、预热下报告样本数、p50/p95、错误率与响应字节数。

## 1. 快速开始

```powershell
Set-Location D:/Dev/love-go-contracts
$env:DATA_DIR=Join-Path $env:TEMP ([guid]::NewGuid().ToString())   # 隔离数据目录（基线 / 测试约定）
$env:RUN_WORKER='false'
python -m pip check

# 1) 证明比较器能抓错（21 个刻意变异 + 2 个对照）
python tests/go_parity/run.py --self-test-mutants

# 2) 对真实 Python 基线跑硬断言（含只读性检查）
python tests/go_parity/run.py --baseline --json-out "$env:TEMP\baseline.json"

# 3) 基线基准测试（默认 100 样本 / 并发 4 / 预热 10）
python tests/go_parity/run.py --baseline --benchmark

# 4) Go 候选对照（由 Codex 联合测试执行；Windows 用绝对路径）
python tests/go_parity/run.py --candidate "$env:TEMP\love-core-check.exe" --benchmark

# 5) pytest 入口（含 --baseline 端到端）
python -m pytest -q tests/go_parity
```

退出码：`0` 全部通过；`1` 存在差异或断言失败；`2` 基础设施错误（播种/启动/请求失败）。
所有临时目录（`%TEMP%\love-go-parity-*`）与子进程在 `finally` 中关闭并删除；`--keep` 仅用于调试，不得提交。

## 2. 隔离与生命周期

| 步骤 | 说明 |
|---|---|
| 播种（阶段 1） | 在空临时目录启动基线（`uvicorn app.main:app`，`--no-proxy-headers`，`RUN_WORKER=false`），用真实 HTTP 接口完成 setup/invite/join、上传、记录、互动、生理期、回收站、通知已读等 |
| 停服 + 静态变换 | 停掉播种服务后：把 `created/updated` 回填到互不重叠的 `RANGE_1`（2023-12-31–2025-03）/`RANGE_2`（2025-11–2026-12）；生成 preview 文件名、`music` 平铺区、删除一份原件（缺失文件语义） |
| 快照（阶段 2 之前） | 对 `love.db`、`period.db` 逐个用 SQLite **online backup API** 生成副本，`PRAGMA journal_mode=DELETE` 落盘；不复制 `-wal/-shm`；仅保留 `secret.key` 与两个库文件 |
| 阶段 2 播种 | 快照之后用在线接口新增内容（2026-01–02 记录、长文本、答案修改等）；创建完再停服回填时间戳 |
| 实例副本 | 每个待测实例拿到**独立副本**（快照克隆或最终目录克隆）；在每个副本的 `sessions` 表插入一条已过期会话，bogus token 不落库 |
| 只读校验 | 对每个实例测前/测后做 `DATA_DIR` 递归 SHA-256 清单对比（忽略 `logs/`），任何读写差异即断言失败 |

所有写入只发生在自建临时目录；不触碰 `D:/Dev/love-space`、真实数据、凭据、其他工作树、客户端、工作流或正式环境。
播种与对照都不访问外网（`AI_PROXY`、高德、LLM 等均未调用；装饰头像使用 8–24px 合成 PNG）。

## 3. 合成数据

- 账号：`parity_lover1`（A，admin=1）、`parity_lover2`（B，admin=0）；密码固定合成值（不写入本报告）。
- 空间：`theme=sky`、`since=2023-05-20`、封面照片、聊天背景 `photo`、`chat_bg_dim=40`、`chat_bubble_swap=false`。
- 记录（阶段 1，时间戳全部回填到 `RANGE_1`）：
  - 普通相册（2 张图 post）、共享加密相册（1 张图 post）、A 个人私密相册（1 张图 post）、已删除相册（软删）；
  - 公开动态、`album_only=true` 动态、A/B 各自 diary、草稿箱草稿、未来 `publish_at` 的 surprise；
  - 个人账本（`scope=personal`）与共同账本；问答（答 0/1/2 条）、习惯（打卡）、旅记 A/B、纪念日/农历/心愿/心情/随手记/音乐；
  - 聊天：普通两条、回复（`reply_to`）、置顶、贴纸、位置、带图、已撤回（`recalled=true`）；
  - 互动：点赞、评论、删除评论、打卡、问答答案；
  - 回收站：A 一条、B 一条；
  - 个人心愿（密码保护，作者本人可见内容）；
  - 生理期独立库 `period.db`：A 经期行、B 日记录行、B 未共享行；
  - 通知：聊天/活动/评论等自动生成，读掉两条（`seen=1`），其余 `seen=0`，含 `dedupe` 为 NULL 与有值两种；
  - 媒体特殊行：封面、聊天背景、两张头像（共享可见）、无引用照片（`orphan_a`）、缺失原件的照片（`broken_photo`）、带 preview 的照片（`<id>.preview.jpg`）、位于 `media/music/` 平铺区的音视频行。
- 记录（阶段 2，时间戳回填 `RANGE_2`）：引用阶段 1 消息的回复、带图聊天、公开动态、`album_only` 动态、账本、生理期、随手记；3 条 2 万字级 contentType 文本记录；答案修改（upsert）。

## 4. 用例矩阵（`python tests/go_parity/run.py --list-cases`）

共 **22 个 Case、157 个请求**（全部逐请求双端对照；每个请求都比较 HTTP 状态码、JSON 类型/字段/值/顺序、错误体、`Content-Type` 与下列响应头）。

| Case | 覆盖点 | 请求数 |
|---|---|---:|
| `me-auth` | 匿名 / 伪造 token / 过期会话 → 401 + 中文 `detail` + `cache-control: no-store` | 11 |
| `me-baseline` | A/B 两用户 `/api/me` 全量字段、`sqlite` 序列化（`bubble_swap: null`、`ntfy_topic: null`）、query 忽略 | 3 |
| `notices-auth` | 匿名 / 伪造 / 过期 → 401 | 3 |
| `notices-baseline` | `created DESC LIMIT 200`、`seen` 0/1、`dedupe` NULL/有值、`record_id` NULL、忽略未知 query | 3 |
| `detail-auth` | 记录详情的匿名 / 伪造 / 过期 | 3 |
| `detail-types` | 24 种 `kind`/状态的 `/api/records/{rid}`：body、`likes`、`comments`、`answers`/`answer_count`、`checks`、`media`、`published`/`deleted` 空值；含他人私密 404、已删记录 404、个人心愿锁定态 | 24 |
| `detail-likes-comments` | 点赞顺序、评论 `created ASC`、问答 `answer_count` 与可见性（≤2 条全量，否则仅本人）、打卡 `day DESC` | 6 |
| `records-baseline` | 默认列表：排除 diary/draft/surprise 与 `body.album_only=true`；`created DESC, id DESC`；A 看到自己个人私密相册动态、B 看不到该相册与其动态 | 2 |
| `records-kinds` | `kind=` 单值/逗号列表/未知值、`kind=period` 合并、`include_album_only=true` | 11 |
| `records-content-filters` | `author`、`date`（`$.date`）、非法日期、`media_type`（需配合列表结果过滤）、`exclude` 排除列表 | 11 |
| `records-search` | `q=` 大小写不敏感、`content+title` 匹配、聊天 `reply_to.text`、已撤回跳过、中文/百分号、`kind=chat&q=` | 9 |
| `records-pagination` | `limit` 0/负数/上限 1000、`before`+`before_id` 元组游标、`before=NaN/非数字` → 422、`before_id` 单独出现 | 10 |
| `records-trash` | `trash=true/1/yes/0`、只返回当前用户删的、`author` 叠加、跨用户隔离 | 6 |
| `records-private` | B 视角：diary/draft/surprise/ledger/post 列表不含 A 私密、个人账本、个人私密相册动态 | 6 |
| `records-period` | `kind=period` 合并排序、A 视角 `author=B` 合并、按日期过滤（`date` 只匹配 `$.date`） | 3 |
| `records-post-only` | `kind=post` 默认/含 album_only/`media_type`/长文本检索 | 4 |
| `photos-auth` | 匿名 / 伪造 / 过期 | 3 |
| `photos-baseline` | `limit=0` 返回 List 形状；`album=` 过滤；共享/个人加密相册隐藏（A、B 两种视角）；`has_gps`、`taken_at: null`、`caption` 空串；同 media 去重 | 8 |
| `photos-sort-paging` | `sort=upload|taken|bogus|""`、`limit` 1..200 夹紧（201→200、-1→0 List）、非法 cursor → 422、`e30` 空对象 cursor、`limit=0` 兼容 List | 10 |
| `photos-map` | 空 GPS 数据契约 `{coord_sys:gcj02,total_with_gps:0,bounds:null,clusters:[]}`；zoom 夹紧 1–20、非法 zoom → 422、NaN bbox → 422、按 album 过滤 | 8 |
| `photos-by-ids` | 空 ids → []、非数组 → 422、空请求体、缺 `ids` 字段 | 4 |
| `photos-duplicates` | `files` 为空/非数组/坏 digest → 422、合法 digest 未命中 → `{duplicates:[], complete:true}` | 4 |

> 说明：`detail-types` 的 24 条在 `--list-cases` 中各占一行；上表请求数与 `--list-cases` 输出一致。

## 5. 比较规则

- **状态码**：必须一致。
- **JSON**：解析后递归比较；数值区分 `int` 与 `float`（`5` ≠ `5.0`），`bool` 单独成类型（`True` ≠ `1`），`null` ≠ `""`；对象比较键集合（缺键/多键都报）；数组比较长度与**顺序**。
- **非 JSON 响应**（404/HTML 等）按字节比较。
- **响应头**（大小写不敏感）：`content-type`（仅媒体类型）、`cache-control`、`pragma`、`vary`、`www-authenticate`、`retry-after`、`x-content-type-options`、`x-frame-options`、`referrer-policy`、`content-security-policy`、`strict-transport-security`、`set-cookie`、`allow`、`x-accel-buffering`、`location`；其中 `cache-control`/`csp`/`vary`/`set-cookie` 视为无序集合。
- **忽略的传输噪声**：`date`、`server`、`connection`、`keep-alive`、`transfer-encoding`、`content-length`、`content-encoding`、`x-process-time`、`x-request-id`、`via`、`etag`、`last-modified`、`expires`、`age`。
- **白名单（显式动态字段）**：
  - 请求级 `{alias}` 占位符由套件在每一侧用**该侧自己返回的 id**替换（同一场景两端的 id 天然不同，属于预期动态值，不是响应白名单）；
  - 对照套件当前对 5 个只读端点**没有时间字段白名单**（`created/updated/published` 都是种子里的固定值）；`whitelist`/`mask_paths`/`mask_patterns` 能力已实现并由 `--self-test-mutants` 的对照组验证；
  - `/api/me` 的 `unread`/`chat_unread` 由种子固定（读已读接口在种子阶段调用过，对照阶段不再调用）。
- **差异即失败**：任一比较失败退出码 1；比较器自检（`--self-test-mutants`）覆盖状态码、缺键、多键、int→str、int→float、null→""、列表顺序、分页顺序、嵌套数组顺序、数组成员丢失、错误文案、404/401→403、cache-control、安全头、content-type、数值精度、非 JSON 响应、多余字段共 19 个变异，以及"相同响应不误报""白名单字段不判错"两个对照，全部命中。

## 6. 基线数据与基准结果

`python tests/go_parity/run.py --baseline --benchmark` 实测（本机 Windows，Python 3.14.6，`uvicorn 0.53.0`，`fastapi 0.141.1`）：

- 播种规模：52 行 `records`、14 行 `media`、60 行 `notices`、2 个会话；`love.db` 约 790 KB、`period.db` 约 28 KB（不同次运行有 ±1 行浮动，取决于自动生成的 `answer` 行时间）。
- 快照：`love.db` + `period.db` + `secret.key` 共 3 个文件，无 WAL/SHM。
- 断言：**130/130 通过**；`baseline_readonly_changes: []`（GET 场景前后 `DATA_DIR` 逐文件哈希一致）。
- 基准（固定数据、并发 4、预热 10、样本 100；以下为最终一次本地运行，数字随负载浮动）：

| label | samples | errors | p50_ms | p95_ms | err_rate | bytes |
|---|---:|---:|---:|---:|---:|---:|
| `GET /api/me` | 100 | 0 | 26.93 | 46.54 | 0.0000 | 1042.0 |
| `GET /api/records?limit=50` | 100 | 0 | 49.62 | 72.73 | 0.0000 | 302715.0 |
| `GET /api/records?kind=chat&limit=200` | 100 | 0 | 30.93 | 55.60 | 0.0000 | 3468.0 |
| `GET /api/records/{rid}` | 100 | 0 | 30.49 | 61.27 | 0.0000 | 457.0 |
| `GET /api/photos?limit=50` | 100 | 0 | 29.96 | 56.37 | 0.0000 | 1947.0 |
| `GET /api/notices` | 100 | 0 | 25.05 | 43.09 | 0.0000 | 3422.0 |

基准原理：每项先预热 `warmup` 次，再由 `concurrency` 个线程各循环取队列中的请求，统计成功延迟（仅 2xx 计入 p50/p95/平均，错误率 = 错误 / 完成数，字节数 = 成功响应体均值）。`--benchmark` 可配合 `--baseline` 或 `--candidate` 使用；候选模式另在 `checks.benchmarks_candidate` 中以 JSON 输出候选基准。

## 7. 验证实况（WorkBuddy 本地）

| 命令 | 结果 |
|---|---|
| `python -m pip check` | `No broken requirements found.` |
| `python tests/go_parity/run.py --self-test-mutants` | 21 场景：19 变异全部命中，2 对照符合预期，退出码 0 |
| `python tests/go_parity/run.py --baseline` | 130/130 断言通过，只读性检查通过，退出码 0 |
| `python tests/go_parity/run.py --baseline --benchmark` | 退出码 0；断言 130/130；6 项基准 0 错误（见上表） |
| `python -m pytest -q tests/go_parity` | 16 passed（含 `--baseline` 端到端、基准冒烟、`--candidate` 自对照冒烟） |
| `--candidate` 对真实 Go 可执行文件的对照 | **未验证**：按施工令由 Codex 联合测试执行 |

`pytest` 中的 candidate 冒烟是"把 Python 应用包装成讲同样 stdout 契约（`listen=127.0.0.1:<port>`）与 `/healthz` 的伪候选"，用于证明对照引擎在 157 个请求上对等价语义零差异（`SUMMARY: 157/157 comparisons passed`），并不是 Go 实现已验证。

## 8. 对候选（Go 服务）的契约要求

- 环境变量：`DATA_DIR`、`LISTEN_ADDR=127.0.0.1:0`、`RUN_WORKER=false`；不自动建库、不写库；`GET /healthz` 返回 200 且 JSON 为 `{"ok":true}`（无可用数据库时不得就绪）。
- **启动地址通告**：进程在 stdout 打印一行可解析的监听地址，套件接受 `listen=127.0.0.1:<port>`、`LISTEN_ADDR=127.0.0.1:<port>`、`listening on 127.0.0.1:<port>`、`{"listen":"127.0.0.1:<port>"}`、`{"address":"127.0.0.1:<port>"}` 或单独一行 `127.0.0.1:<port>`。**未打印即视为启动失败**（`InstanceError`）。
- 读请求不得产生任何文件变更（套件对 `DATA_DIR` 做逐文件 SHA-256 前后对比）；注意 SQLite WAL 模式下只读连接仍可能创建 `-wal/-shm`，候选侧应确保只读连接不落盘副作用。
- 错误语义与基线一致：未登录/失效会话 401 `{"detail":"请先登录"}`；不存在/不可见 404 `{"detail":"记录不存在"}`/`{"detail":"附件不存在"}`；参数校验 422 中文 `detail`；未知路由 404 `{"detail":"Not Found"}`；所有 `/api/*` 响应 `cache-control: no-store`。
- 需复现的"有写入语义的读取"（不得悄悄丢失）：`GET /api/me` 在 `NTFY_ENABLED=1` 时会 `ensure_push_topic` 写 `push_topics`；当前测试环境 `NTFY_ENABLED=0`，`/api/me` 对 `push_topics` 只读。候选若实现该分支必须按基线保持写入语义或明确标记为不可切换。

## 9. 限制与未验证项

1. 真实 Go 可执行文件的候选对照与 Go 侧 `go test` 未在本分支执行（由 Codex 联合测试执行）。
2. 进程时间与种子时间被有意钉死（`created=2024` 等），因此"实时相对时间"路径（如推送、定时任务）不在本套件范围内；仅验证响应结构不依赖当前时钟。
3. 套件只覆盖 5 个核心只读端点及其直接关联的辅助只读端点（`/api/photos/map`、`/api/photos/by-ids`、`/api/photos/duplicates`、`/api/records` 各过滤组合）；`/api/records/{rid}` 在 A/B 两种视角下的私密与错位 id 覆盖见 `detail-types`，`/api/photos` 对个人私密相册的隐藏见 `photos-baseline`。
4. 聊天撤回 2 分钟窗口、SSE、媒体二进制读取、上传/写入接口未纳入（原服务保留）。
5. JSON 对象键顺序不比较（键集合 + 值比较）；如果客户端依赖键序则另议。
6. Windows/Linux 行为一致；脚本用纯标准库 HTTP 客户端（不用 httpx 做对照），确保独立于被测实现。当前仅在 Windows/Python 3.14 实测。
7. 基准数字受本机负载影响，仅作基线参考，不代表生产容量。

## 10. 文件清单

| 文件 | 作用 |
|---|---|
| `tests/go_parity/run.py` | CLI：`--baseline` / `--candidate` / `--benchmark` / `--self-test-mutants` / `--list-cases` / `--json-out` / `--keep` |
| `tests/go_parity/fixture.py` | 两阶段播种、SQLite backup 快照、静态变换、过期会话注入、数据目录摘要/对比 |
| `tests/go_parity/scenarios.py` | 22 个 Case / 157 个请求的矩阵定义 |
| `tests/go_parity/comparator.py` | 状态码、头、JSON 类型/值/顺序比较与白名单/掩码 |
| `tests/go_parity/http_client.py` | 无外部依赖的 HTTP/1.1 客户端（显式 Cookie 回放、chunked、原始请求） |
| `tests/go_parity/runner.py` | 子进程管理、`listen=` 解析、`/healthz` 就绪等待、live 驱动、基准 |
| `tests/go_parity/common.py` | 请求/场景数据类型、时间戳键、服务端 id 识别 |
| `tests/go_parity/mutants.py` | 19 个突变 + 2 个对照的自我检验 |
| `tests/go_parity/test_go_parity.py` | pytest 入口（15 个单测 + 4 个集成/冒烟） |

## 11. 剩余路由清点与后续分批替换（供 Codex / A 对齐）

以 `app/main.py` 实际注册为准（`_IncludedRouter` 展开后共 136 个端点方法，含 mounted `/static`）。本批 5 个核心只读端点之外，按"是否只读、是否有写入/外部副作用、是否依赖后台任务"分四类：

### 11.1 已迁移（本批 5 个核心端点 + 其直接辅助只读端点）

`GET /api/me`、`GET /api/records`、`GET /api/records/{rid}`、`GET /api/photos`、`GET /api/notices`；辅助只读：`GET /api/photos/map`、`POST /api/photos/by-ids`、`POST /api/photos/duplicates`、`GET /api/album-lock/status`、`GET /api/media/images`、`GET /api/media/videos`。比较套件覆盖前 5 个及 3 个 photos 辅助端点。

### 11.2 有写入副作用的"读"（**不得切换**，候选若返回则必须原样保留副作用）

| 端点 | 副作用 | 触发条件 |
|---|---|---|
| `GET /api/me` | `ensure_push_topic` 写 `push_topics`（`db.py:806`） | `NTFY_ENABLED=1`（默认 0） |
| `GET /api/events`（SSE） | 连接槽位、每 5s 探针；吊销会话后 45s 内断开 | 长连接 |
| `GET /api/status` | 仅读，但含 `worker.maintenance_state()` 进程内状态（`app_state` 的 `content_revision` 等由触发器维护） | — |
| `GET /api/watch` | 播放中按 `now()` 推进 `position`（纯计算，不落库） | — |
| `GET /api/records` | 对 `period` 类型读取 `period.db`；`_photo_candidates` 使用 `rev_cache` 进程内缓存（不落库） | — |
| `GET /api/photos` | `_cached_photo_candidates` 命中 `rev_cache`；不落库 | — |
| `GET /api/media/{mid}` | `FileResponse` + 条件请求（304），无写 | — |
| `GET /api/async` 类无 | — | — |

### 11.3 其余只读端点（可按批次迁移，均无 `POST/PUT/DELETE` 写库）

- 概览/统计：`GET /api/dashboard`、`/api/weekly`、`/api/yearbook`、`/api/calendar`、`/api/memories`、`/api/memories/stories`、`/api/memories/annual`、`/api/on-this-day`（依赖 `rev_cache`，键含当天日期）。
- 媒体/相册只读：`GET /media/{mid}`、`/api/photos/map`、`/api/media/images`、`/api/media/videos`、`POST /api/photos/by-ids`、`POST /api/photos/duplicates`、`GET /api/album-lock/status`。
- 音乐只读：`GET /api/music/config`、`/api/music/search`、`/api/music/lyrics`、`/api/music/check`、`/api/music/library/{rid}`、`/api/music/stream`。
- 定位守护只读：`GET /api/peer/places`、`/api/peer/home`、`/api/peer/status`、`/api/peer/track`、`/api/peer/state-daily`、`/api/peer/usage-daily`、`/api/peer/policy-audit`、`/api/peer/events`、`/api/peer/settings`、`/api/peer/collector-state`。
- 导入只读：`GET /api/imports`、`/api/imports/{iid}/messages`。
- 通知渠道只读：`GET /api/webpush`、`/api/channels`、`/api/deliveries`、`/api/native-push/test`（POST 但仅写 `push_outbox`，见写入类）。
- 导出：`GET /api/export`、`/api/export/markdown`、`/api/export/ics`（只读，重计算）。
- 静态/站点：`GET /`、`/static/*`、`/api/routes`、`/api/bubbles`、`/api/bubbles/{pack}/{name}`、`/apk/download`、`/manifest.webmanifest`。
- 短剧/一起看只读：`GET /api/drama-sources`、`/api/drama-sources/diagnostics`、`/api/dramas/{sid}/{provider}`、`/api/dramas/{sid}/{provider}/{item_id}`、`/api/drama-cover`、`/api/drama-check/{sid}/{provider}`、`/api/dramas/{sid}/{provider}/{item_id}/playback/{episode}`、`/api/dramas/{sid}/{provider}/{item_id}/stream/{episode}`、`/api/drama-part`、`/api/watch/image`、`/api/watch`（GET）。
- 音乐登录状态：`GET /api/music/login/status`。

### 11.4 写入 / 后台任务 / 外部调用（继续由原服务承担）

- 账户与会话：`POST /api/setup`、`/api/login`、`/api/logout`、`/api/invite`、`/api/join`；`PUT /api/profile`、`/api/space`；`POST /api/typing`（内存）。
- 记录写入与互动：`POST/PUT/DELETE /api/records/{rid}`、`/api/trips/{rid}/revisions/{revision}` DELETE、`/api/records/{rid}/{restore,purge,recall,pin,like,comments,answer,check}`、`DELETE /api/comments/{cid}`、`POST /api/personal-wishes`、`/api/personal-wishes/{rid}/unlock`、`POST /api/ledger/parse`（只读但重）、`/api/ledger/auto`（写）、`POST /api/records/{rid}/comments`、`/api/records/{rid}/answer`、`/api/records/{rid}/check`。
- 通知已读：`POST /api/notices/{notice_id}/read`、`POST/DELETE /api/notices/read`。
- 媒体写入：`POST /api/media`、`/api/media/chunk`、`/api/media/chunk/status`、`POST /api/storage/clear-partials`。
- 相册锁：`POST /api/album-lock/password`、`/api/album-lock/verify`（仅在失败或设置时写 `auth_attempts`/`settings`）。
- 一起看/短剧写入：`PUT /api/watch`、`POST/PUT/DELETE /api/drama-sources*`、`POST /api/asr`、`POST /api/native-push/test`、`GET /api/webpush` 相关写接口、`/api/channels*`、`/api/deliveries/{did}/retry`、`POST /api/backups`。
- 音乐写入/外呼：`POST /api/music/login`、`PUT /api/music/config`、`POST /api/music/test`、`POST /api/music/audition`、`POST /api/music/library/{rid}/replace`、`POST /api/music/import`、`POST /api/music-drop/scan`、`POST /api/storage`（回收站/用量）。
- 导入：`POST /api/imports/preview`、`POST /api/imports`、`DELETE /api/imports/{iid}`。
- 定位/守护写入：`PUT /api/peer/places`、`PUT /api/peer/home`、`POST /api/peer/location`、`POST /api/peer/events`、`POST /api/peer/sos`、`GET/PUT /api/peer/settings`、`PUT /api/peer/collector-state`、`POST /api/peer/report`、`POST /api/peer/events/{event_id}/ack`、`PUT /api/peer/report-presets`、`POST /api/peer/usage-snapshot`。
- 旅记外呼：`POST /api/trips/road`、`/api/trips/weather`、`/api/trips/plan`、`/api/trips/places`（高德/LLM，需外网或密钥）。
- `POST /api/proxy`（AI 合成台出图代理，外部网络 + 24MB 请求体）。
- 后台任务：`worker.run()` 维护循环（schedule/cleanup/peer_cleanup/backup/peer_collector_stale）、媒体转码、音乐投放、推送投递（`push_outbox`/`webpush_outbox`/`deliveries`）、`maintenance_state()`。
- 启动副作用：`db.init()`、`migrate_media_layout()`、`period.init()/migrate_from_main()`、`migrate_media_zones()`、`migrate_album_only_media()`、`music_drop.flatten_library()/scan_once()`、`cipher()`（可能创建 `secret.key`）。Go 只读服务按令**不执行**这些迁移，只要求库与 `secret.key` 已就绪。

### 11.5 后续分批替换与回退条件

- 第 2 批（纯聚合只读）：dashboard/weekly/yearbook/calendar/memories/on-this-day、imports 只读、导出只读、peer 只读——依赖 `rev_cache` 语义与当天日期，需要先固化"缓存失效口径"。
- 第 3 批（二进制与条件请求）：`GET /media/{mid}`、`/api/bubbles/{pack}/{name}`（304/ETag/Range）、`/static/*`——需另做二进制级对照。
- 第 4 批（需要写事务与状态机）：`PUT /api/records/{rid}`、互动、回收站、`POST /api/media*`、账户登录/会话。
- 第 5 批（后台/外呼）：`/api/events` SSE、`/api/proxy`、短剧、音乐外呼、ASR、备份、推送。
- 回退条件（任一条成立即回退到 Python 原服务）：`--candidate` 出现任一非白名单差异；`/healthz` 不返回 `{"ok":true}`；`DATA_DIR` 在只读请求后出现文件变化；`run.py` 退出码非 0；Go 进程未在 stdout 通告监听地址；压测错误率高于基线或 p95 明显劣化且未获批准；候选与基线共用同一副本导致互相写脏（禁止）。
