# 恋爱空间 Go 只读核心服务报告 (`backend-go/`)

## 第三轮权限规则

- 登录校验使用最后一个同名会话 Cookie，与 Python 的选择顺序一致。末值为空、无效或过期时返回 401。有效期要求 expires 严格晚于当前时刻。
- 默认照片集合来自双方可见的普通动态。个人锁定相册只能由作者指定相册访问。按 Python 原规则，明确指定共享锁定相册时两人可见。by-ids 和查重均只匹配默认集合。地图与照片列表采用相同的相册过滤。
- 相册权限、引用和图片元数据在同一只读事务内读取。游标只决定排序位置，不能扩大当前账号的可见范围。同名标量查询参数取最后一个值。
- `internal/httpapi/testdata/routes.txt` 由 Go 测试用 chi.Walk 校验，并由 go/contracts 的路由扫描器对照 Python 的注册方法、路径及登录依赖。仅 /healthz 作为公开就绪探针。

## 第二轮更新（下方保留初始报告供追溯）

- 默认关闭 NTFY。主库和分库连接池始终只读。仅当开启 NTFY 且已认证账号没有主题时，`GET /api/me` 通过独立的短连接写入已有 love.db 的 push_topics。该路径要求数据库可写，禁止自动建库或建表。写入失败返回 503，不返回临时主题。
- 新主题使用 24 个随机字节和无填充 URL-safe Base64。事务按 user_id 处理并发冲突，并读回真正提交的主题。已有主题、重复请求及启动本身均不创建主题。Go 不运行 Python 的迁移、投放扫描或后台 worker，也不会触发 Python 进程内的 SSE 唤醒。
- Go 和 Python 测试启动器在绑定端口后向 stdout 输出 `listen=127.0.0.1:<port>`。分别用 /healthz 和 /health 判定就绪。测试使用本地临时目录和随机端口。
- 第一轮已实现压缩协商、照片游标及 map、by-ids、duplicates。原始报告中的待迁移清单、无压缩和无主题直接拒绝策略已过期。
- Go parity 工作流分别检出两个分支，在 Windows、Linux 记录实际 SHA 并运行 Go 构建、vet、测试、原始 157 项、照片补充与主题持久化验证。此工作流不合并分支。

## 初始报告

基线提交：`78ffc5f`（分支 `go/core`，工作树 `D:/Dev/love-go-core`）

## 1. 交付范围与分层架构

本批按施工令交付独立可执行的 Go 只读核心服务，位于 `backend-go/`，不接生产流量、不自动建库、禁止写库、不启动后台 worker：

- `backend-go/cmd/server/main.go`：读取配置、只读打开数据库（缺库或表结构不全直接非零退出）、监听 `LISTEN_ADDR`、注册 `SIGINT`/`SIGTERM` 优雅退出。
- `backend-go/internal/config/config.go`：解析并校验 `DATA_DIR`、`LISTEN_ADDR`、`RUN_WORKER`、`NTFY_ENABLED`、`NTFY_SERVER`、`PUBLIC_URL`、`ALLOWED_HOSTS`、`TRUSTED_PROXY_IPS`、`PROXY_AUTH_RULES`，内置 `SPACE_ROUTES` origin 与超时配置。
- `backend-go/internal/crypto/crypto.go`：只读加载 `<DATA_DIR>/secret.key`（按文件大小与 mtime 缓存派生密钥，永不创建密钥文件）；实现 `DigestToken`（SHA-256 hex）、`DecryptPrivateRecord`（HKDF-SHA256 + AES-256-GCM，AAD 绑定 `kind` 与 `record_id`）与 `OpenOwnerSealed`（纯 Go Fernet 解密，先试用途派生子密钥再回退主密钥）。
- `backend-go/internal/model/types.go`：精确对齐 Python/FastAPI 的 JSON 字段名、可空性与数值类型（`JSONFloat` 保证 SQLite REAL 输出带小数点/指数；`admin`、`seen` 保持整型 `0/1`；`love.db` 记录恒含 `published` 字段，`period.db` 记录省略 `published`）。
- `backend-go/internal/store/sqlite.go`：基于 `modernc.org/sqlite` 使用 `file:` URI、`mode=ro`、`_pragma=query_only(ON)` 与 `_pragma=busy_timeout(5000)` 打开 `love.db` 和可选的 `period.db`；全部 SQL 参数化并绑定 `context.Context`；批量加载 `likes`/`comments`/`answers`/`checks`/`media`（300 条分块）与照片 `media`（500 条分块）。
- `backend-go/internal/service/service.go`：实现 `GetMe`、`ListRecords`、`GetRecord`、`ListPhotos`、`ListNotices` 全部业务语义与情侣隔离规则。
- `backend-go/internal/httpapi/middleware.go` & `router.go`：使用 `github.com/go-chi/chi/v5`，实现 panic 恢复、15s 请求超时、代理认证与 HTTPS/LAN 访问策略、安全响应头（`X-Content-Type-Options`、`Referrer-Policy`、`X-Frame-Options`、`Content-Security-Policy`、`Cache-Control: no-store`、`Strict-Transport-Security`）、会话校验、FastAPI 风格中文 422 参数校验错误与未知路由默认拒绝（404/405）。

## 2. 已迁移端点与语义核对

| 端点 | 状态 | 核心语义核对 |
| --- | --- | --- |
| `GET /healthz` | 就绪探针 | 校验 `love.db` 存在、`SELECT 1` 与 10 张必需核心表存在；返回 `200 {"ok":true}`，不可用返回 `503 {"ok":false,"detail":"数据库不可用"}`。 |
| `GET /api/me` | 已迁移（**条件不可切换**，见第 3 节） | 返回 `user`、`users`、`space`、`unread`、`chat_unread`、`ntfy_topic`、`ntfy_server`；`admin` 为整型、`bubble_swap` 保留 `null/bool`；`unread`/`chat_unread` 按当前用户隔离。 |
| `GET /api/records` | 已迁移（只读） | `kind`（逗号多选）、`exclude`、`author`、`date`（明文 SQL `json_extract` 与回收站/私密记录解密后内存过滤）、`q`（`content+title` 大小写不敏感匹配，聊天跳过 `recalled` 且额外匹配 `reply_to.text`）、`media_type`、`trash`（仅作者且 `deleted IS NOT NULL`）、`include_album_only`、`limit`（钳制 `[0,1000]`）、`before`+`before_id` 游标（`NaN`/`Inf` 返回 422）；加密私密记录（`diary`/`draft`/`surprise`/`period`）解密；个人私密相册与其中动态、个人账本隔离；`personal_wish` 仅作者可见 `sealed`，未解锁伴侣返回 `locked:true`，已解锁返回明文且绝不泄露 `password_hash`/`owner_sealed`/`readers_sealed`；`question` 仅双人答完才返回双方答案；`habit` 按 `day DESC` 返回 `checks`；合并可选 `period.db`（主库无遗留 `period` 行时纯 `kind=period` 直查分库）。 |
| `GET /api/records/{rid}` | 已迁移（只读） | 先查主库并校验 `visible_record`（含伴侣个人私密相册动态与遗留 `period` 的 `shared` 校验），再查 `period.db`（省略 `published`）；软删、他人私密或不存在均返回 `404 {"detail":"记录不存在"}`。 |
| `GET /api/photos` | 已迁移（只读） | `sort=upload|taken`（否则 422）、`limit` 钳制 `[0,200]`：`limit=0` 返回数组，`limit>0` 返回 `{items,next_cursor,has_more,total}`；仅取未删 `post` 引用的 `image/*` 媒体，按 `created DESC` 首次引用去重；未指定 `album` 时隐藏 `shared`/`personal` 两种加密相册内照片；指定伴侣 `personal` 相册返回空；游标严格实现三段式比较与 `sort` 一致性校验（含无 `taken_at` 边界）。 |
| `GET /api/notices` | 已迁移（只读） | 按 `user_id` 隔离、`created DESC`、`LIMIT 200`；`seen` 保持整型 `0/1`，`record_id`/`dedupe` 保留 `null`。 |
| 未知路由 / 写方法 | 默认拒绝 | 未知路径返回 `404 {"detail":"Not Found"}`，已注册读路径的非 `GET` 方法返回 `405 {"detail":"Method Not Allowed"}`。 |

## 3. 写入语义与兼容性差距（重点标记）

1. **带写入副作用的读取（标记不可切换）**：
   - **`GET /api/me`（当 `NTFY_ENABLED` 为 `1/true/yes/on` 时）**：Python 基线 `app/account_routes.py:me()` 会调用 `db.ensure_push_topic(c, user['id'])`，当 `push_topics` 中无该用户记录时**自动执行 `INSERT` 写入副作用**。
   - **Go 只读处理策略**：默认 `NTFY_ENABLED=0` 时不查询、不写入，返回 `ntfy_topic: null, ntfy_server: null`，与基线默认行为完全一致；当 `NTFY_ENABLED` 开启且已有 topic 时返回既有值；**当 `NTFY_ENABLED` 开启且用户无已有 topic 时，Go 绝不写库、也不静默丢弃副作用，而是明确返回 `503 {"detail":"只读服务不支持自动创建推送主题，请回退原服务处理"}`**。因此**开启 ntfy 的环境下 `GET /api/me` 标记为不可切换**，须回退 Python 原服务或待后续读写拆分后再切流。
2. **其他已核对端点无写入副作用**：`GET /api/records`、`GET /api/records/{rid}`、`GET /api/photos`、`GET /api/notices` 在基线中均为纯读操作（`rev_cache` 仅为进程内缓存，不写库）。
3. **已知轻微兼容性差距**：
   - **无 GZip 中间件**：Python 使用 `SelectiveGZip`（>=1024B）；Go 当前未内置压缩（可由反向代理统一压缩）。
   - **无进程内 `rev_cache`**：Go 当前每次请求直查只读 SQLite；在数据量较大时需由 B 的 `--benchmark` 量化评估是否需要按 `overview_revision`+`user_revisions` 增加进程内缓存。
   - **JSON 键序与空白**：Go `encoding/json` 对 `map` 输出按键字母序排序，且 `json.Encoder` 末尾带换行符 `\n`；语义与 Python `json.loads` 完全一致，但字节级哈希不要求一致。
   - **Query 参数重复与错误文案细节**：FastAPI 对未知枚举/布尔的错误文案可能随版本略异；Go 已按 `app/validation.py` 输出中文 `detail` 与不含 `input` 的 `errors` 数组。
   - **`period.db` 缺失处理**：Go 只读打开 `period.db` 时若文件不存在则按空分库处理，绝不自动建库；若未来在线上新建了 `period.db`，Go 在下次查询时会自动按只读模式打开。

## 4. 剩余路由全量清点与分批迁移计划

基线 `app/` 中其余全部路由暂由原 Python 服务承担，按依赖与风险分批规划如下（准入条件：独立只读/双端对照零差异 + 回滚演练通过）：

| 批次 | 路由模块 | 路由与方法清单 | 读写/依赖/副作用 | 建议策略 |
| --- | --- | --- | --- | --- |
| 第 2 批（纯读低风险） | `main.py` | `GET /api/status`, `GET /api/routes`, `GET /api/admin/proxy-status`, `GET /health` | 读 SQLite/环境变量/进程内 `worker.maintenance_state()`、`static/apk-notes.txt` | 状态接口依赖 Python 进程内维护活性，需先暴露共享状态或暂留 Python |
| 第 2 批（纯读低风险） | `album_routes.py` | `GET /api/photos/map`, `POST /api/photos/by-ids`, `GET /api/album-lock/status`, `GET /api/media/images`, `GET /api/media/videos` | 纯读 SQLite + `wgs84_to_gcj02` 坐标转换 + `media_visible` | 适合第二批迁 Go；`POST /api/photos/by-ids` 需保留 `X-Love-Space` 与 Origin 校验 |
| 第 2 批（纯读低风险） | `overview_routes.py` | `GET /api/dashboard`, `GET /api/weekly`, `GET /api/yearbook`, `GET /api/calendar`, `GET /api/memories`, `GET /api/memories/stories`, `GET /api/memories/annual`, `GET /api/on-this-day` | 读 SQLite + 农历转换（`lunar_compat`）+ `rev_cache` | 需先补齐农历库或对照测试，计算密集型非常适合 Go |
| 第 2 批（纯读低风险） | `space_routes.py` | `GET /api/bubbles`, `GET /api/bubbles/{pack}/{name}` | 读静态资源目录 + `Cache-Control: immutable` | 纯静态读，低风险 |
| 第 2 批（纯读低风险） | `peer_routes.py` / `report_routes.py` | `GET /api/peer/{places,home,status,track,state-daily,usage-daily,policy-audit,events,settings,collector-state,report-presets}` | 读 SQLite + 轨迹抽稀/吸附缓存读取 | 注意部分读取是否触发吸附计算缓存写库，需核对后再迁 |
| 第 3 批（文件/流/导出） | `media_routes.py` | `GET /media/{mid}` | 读 SQLite + 本地 `data/media/<zone>` 文件 + Range/ETag | 需确保路径安全防穿越与 304 协商缓存 |
| 第 3 批（文件/流/导出） | `backup_routes.py` | `GET /api/storage`, `GET /api/backups`, `GET /api/backups/{name}`, `GET /api/export`, `GET /api/export/markdown`, `GET /api/export/ics` | 读文件/流式打包/解密导出 | 涉及大流导出与敏感备份权限 |
| 第 3 批（文件/流/导出） | `import_routes.py` | `GET /api/imports`, `GET /api/imports/{iid}/messages` | 纯读 SQLite | 低风险，可随第 2 批或第 3 批迁 |
| 第 3 批（文件/流/导出） | `event_routes.py` | `GET /api/events` (SSE) | 长连接内存槽位 + `wake_sse()` + 跨进程唤醒（若双进程需引入通知机制） | Python/Go 双进程期须保留在写服务所在进程 |
| 第 4 批（核心写入） | `account_routes.py` | `POST /api/{setup,login,logout,invite,join}` | 写 SQLite（`users`/`sessions`/`invites`/`auth_attempts`）+ `scrypt` + 限流 + Cookie | 须统一写锁与跨服务会话协议 |
| 第 4 批（核心写入） | `record_routes.py` | `POST /api/records`, `PUT /api/records/{rid}`, `DELETE /api/records/{rid}`, `DELETE /api/trips/{rid}/revisions/{revision}`, `POST /api/records/{rid}/{restore,purge}`, `POST /api/ledger/{parse,auto}`, `POST /api/personal-wishes`, `POST /api/personal-wishes/{rid}/unlock` | 写主库与 `period.db` + 触发 `notice` + `nudge_worker` + 在线音乐异步下载 | 必须单点写入或通过 SQLite `WAL`+`BEGIN IMMEDIATE` 严格串行化 |
| 第 4 批（核心写入） | `interaction_routes.py` | `POST /api/records/{rid}/{recall,pin,like,comments,answer,check}`, `DELETE /api/comments/{cid}`, `POST /api/typing` | 写 SQLite + `typing` 内存态 + `wake_sse` | 与 SSE 强耦合 |
| 第 4 批（核心写入） | `space_routes.py`, `event_routes.py`, `album_routes.py` | `PUT /api/{profile,space}`, `POST /api/notices/{notice_id}/read`, `POST/DELETE /api/notices/read`, `POST /api/photos/duplicates`, `POST /api/album-lock/{password,verify}` | 写 SQLite + PBKDF2 + 磁盘 SHA-256 去重 | 涉及写入与限流 |
| 第 4 批（核心写入） | `channel_routes.py`, `media_routes.py`, `import_routes.py`, `backup_routes.py` | `GET /api/{webpush,channels,deliveries}`, `POST/PUT/DELETE /api/{native-push,webpush,channels,deliveries}/*`, `POST /api/media`, `POST /api/media/chunk{,/status}`, `POST /api/storage/clear-partials`, `POST /api/imports{,/preview}`, `DELETE /api/imports/{iid}`, `POST /api/{backups,music-drop/scan}` | 写 SQLite + 大文件分片上传 + 通知渠道加解密 + `worker` 唤醒 | 暂留 Python |
| 第 4 批（核心写入） | `peer_routes.py`, `report_routes.py` | `PUT /api/peer/{places,home,settings,collector-state,report-presets}`, `POST /api/peer/{location,events,sos,report,usage-snapshot}`, `POST /api/peer/events/{event_id}/ack` | 写 SQLite + 地理围栏/审计/通知 | 暂留 Python |
| 第 5 批（外部集成/媒体/重依赖） | `main.py` | `GET /apk/download`, `POST /api/proxy`, `GET/PUT /api/pose-ai/{config,history}`, `GET/PUT /api/watch`, `GET /api/watch/image`, `GET/POST/PUT/DELETE /api/drama-*`, `GET /api/dramas/*`, `POST /api/asr`, `GET /`, `GET /manifest.webmanifest` | 外部 HTTP 出网（SSRF 防护/代理）、`ffmpeg`/ASR 子进程、`watch_revision`、静态外壳 | 最后考虑，外部代理与 ASR 可长期保留独立 Python 服务 |
| 第 5 批（外部集成/媒体/重依赖） | `music_routes.py`, `music_login.py`, `trip_routes.py`, `watch_server.py` | `/api/music/*`（11 路由）、`/api/music/login{,/status}`、`/api/trips/{road,weather,plan,places}`、`/api/watch/hpp/*` & `/api/watch/{proxy,sources,search,stream,part}`（18 路由，受 `WATCH_SERVER_HPP` 开关控制） | Node 运行时（`lx_runner.mjs`/`hpp_runner.mjs`）、外部音乐/影视/高德 API、音频流 Range、登录状态 | 暂留 Python/Node |

## 5. 运行配置与验证

### 环境变量
- `DATA_DIR`：数据目录路径（默认 `data`，**必须预先存在且包含有效 `love.db`**，禁止自动建库）。
- `LISTEN_ADDR`：监听地址（默认 `127.0.0.1:8000`，仅本地测试使用 `127.0.0.1:<端口>`）。
- `RUN_WORKER`：接受 `false`（Go 只读核心服务始终不启动任何后台 worker）。
- `NTFY_ENABLED`：默认 `0`；开启时若当前用户缺少既有 `push_topics` 记录，`GET /api/me` 返回 `503`。
- `NTFY_SERVER`：默认 `https://ntfy.350921.xyz`（校验规则同 `app/http_policy.py`）。
- `PUBLIC_URL`、`ALLOWED_HOSTS`、`TRUSTED_PROXY_IPS`、`PROXY_AUTH_RULES`：对齐 `app/request_context.py` 校验。

### 构建与自动化测试命令
```powershell
Set-Location D:/Dev/love-go-core/backend-go
$env:Path="D:/Dev/love-space/.tmp/go-sdk/go/bin;$env:Path"
go mod tidy
go fmt ./...
go vet ./...
go test -v -count=1 ./...
go build -o "$env:TEMP/love-core-check.exe" ./cmd/server
```

### 测试覆盖范围（全部使用 `t.TempDir()` 合成 SQLite 夹具）
- `internal/crypto`：`DigestToken`、缺失 `secret.key` 不自动创建、AES-256-GCM 私密记录解密与 AAD/篡改校验、Fernet 子密钥与主密钥回退解密及 HMAC/PKCS7 校验。
- `internal/httpapi`：缺库/缺表 fail-closed 且不建库、只读连接拒写且 `love.db` size/mtime 不变、`/healthz` 就绪探针、未登录/错误 token/过期会话 401、未知路由 404 与非 GET 方法 405、安全响应头、`GET /api/me`（整型 `admin`、`bubble_swap`、`unread`、`chat_unread`、`NTFY_ENABLED` 开关与无 topic 503 拒写）、`GET /api/records`（空值/类型/多过滤/搜索含 `reply_to` 且跳过撤回/回收站隔离/私密记录解密/个人相册与账单隔离/`personal_wish` 解锁与防泄密/`question` 答案可见性/`habit` 打卡倒序/`period.db` 合并与省略 `published`/分页并列时间 tie-breaking/422 校验）、`GET /api/records/{rid}`、`GET /api/photos`（去重/加密相册规则/`upload` 与 `taken` 排序/游标分页跨 null 边界/422）、`GET /api/notices`（隔离/排序/200 上限/整型 `seen`）、`context.Context` 取消。

### 自动化测试与构建实录（已执行通过）
- `go fmt ./...`、`go vet ./...`、`go test -v -count=1 ./...` 全部退出码 `0`：
  - `internal/crypto`：4/4 PASS（0.038s）—— `TestDigestToken`、`TestKeyStoreNeverCreatesSecretKey`、`TestDecryptPrivateRecord`、`TestOpenOwnerSealedWithDerivedAndFallback`
  - `internal/httpapi`：8/8 PASS（15.640s）—— `TestFailClosedMissingAndEmptyDB`、`TestReadOnlyEnforcementAndHealthz`、`TestAuthUnknownRoutesAndHeaders`、`TestGetMeAndNtfyWriteGuard`、`TestRecordsSemanticsAndIsolation`、`TestPhotosPaginationAndLocks`、`TestNoticesIsolationOrderAndLimit`、`TestContextCancellation`
- `go build -o "$env:TEMP/love-core-check.exe" ./cmd/server` 成功产出 `love-core-check.exe`。

### 自建临时库手动启动验证实录（已执行通过，目录已清理）
- **空目录无库启动**：`DATA_DIR=<temp-empty>`，`LISTEN_ADDR=127.0.0.1:0`，`RUN_WORKER=false` → 输出 `数据库打开失败（不会自动建库）`，退出码 `1`，目录新建文件数 `0`。
- **合成临时库实时 HTTP 冒烟**（`127.0.0.1:1899`，`RUN_WORKER=false`，`NTFY_ENABLED=0`）：
  - `GET /healthz` → `200 {"ok":true}`
  - `GET /api/me`（无 Cookie）→ `401`
  - `GET /api/me`（有效会话 Cookie）→ `200`
  - `GET /api/records` → `200`（含 `body`、`media`、`likes`、`comments`、`published` 字段）
  - `GET /api/records/r1` → `200`
  - `GET /api/photos` → `200`（含 `has_gps:false`、`taken_at:null`、`preview:null`）
  - `GET /api/notices` → `200`（`seen:0`、`dedupe:null`）
  - `GET /api/unknown` → `404`
  - 测毕终止进程并清理全部临时目录。

## 6. 未验证项、风险与回滚方案

### 未验证项
- 与 WorkBuddy B（`tests/go_parity/run.py --candidate "$env:TEMP/love-core-check.exe" --benchmark`）的联合双端对照及性能基准尚未执行（按施工令由 Codex 在联合审核阶段执行）。
- 真实线上规模 SQLite 库（含历史迁移残余行、大附件量、真实 `period.db` 与多设备并发 WAL 读）尚未压测。
- Linux 容器（`linux/amd64` / `arm64`）交叉编译与生产反向代理转发头实测尚未执行。

### 已知风险
- **无进程内缓存**：高频请求直查 SQLite，在 `GET /api/photos` 候选集很大时延迟可能高于 Python `rev_cache` 命中路径。
- **`GET /api/me` 写入副作用差异**：若环境开启 `NTFY_ENABLED=1` 且存在无 `push_topics` 的账号，切流到 Go 会返回 503；上线前须确认 `NTFY_ENABLED=0` 或已完成主题初始化。
- **JSON 数字精度与时间字段**：`JSONFloat` 对极端浮点数或 SQLite 中以 INTEGER 存储的时间戳字段需以联合对照验证结果为准。
- **只读连接与 WAL 文件**：只读打开处于 WAL 模式的 SQLite 库时，如果目录只读且 `-shm` 文件尚未创建，SQLite 驱动行为需在容器只读挂载场景下实测验证。

### 回滚方案
1. **流量回退条件**：出现任一 5xx 升高、双端对照差异、`401/404` 误判、私密数据越权迹象、延迟超出阈值或 `love.db` 出现异常错误。
2. **回退步骤**：反向代理按路径将 `/api/me`、`/api/records`、`/api/records/*`、`/api/photos`、`/api/notices` 指回原 Python Uvicorn 服务并 reload 配置（秒级完成）；由于 Go 服务完全只读、无 schema 变更、无数据写入、无后台 worker，回退**无需恢复备份或执行数据回滚**。
3. **停止进程**：向 Go 服务发送 `SIGTERM`（或停止容器），等待优雅退出完成（最长 10s）。
