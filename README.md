# 恋爱空间

一个**只属于两个人的私密恋爱空间**：发动态、存照片、聊天、听歌、写日记、记纪念日、留惊喜、规划双人旅记、一起看，还有定位守护与情侣报备。手机体验优先，Docker 自行部署，数据完全自己掌握。

当前开发版本 **v3.4.7**（Flutter Android App `3.4.7+347` / 后端 Docker `v3.4.x`）。已完成真液态折射玻璃视觉（Impeller GLSL 着色器）、双人旅记（AI 行程 + 高德地点）、多源在线音乐（网易云 / 酷狗 / 酷我 / LX 无权限 Deno 沙箱 / 扫码与短信登录）、加密相册、自动记账与定位守护全链路落地。

### 3.4.7 访问边界与升级检查

**升级前先配置反代和防火墙。** 默认只把 1314 发布到回环地址。原来的双栈公网直连不再支持。应用的五条线路地址保留，公网 IPv6 走 Lucky 的 HTTPS 4019，家中 Wi-Fi 可按下列步骤保留 NAS 直连。

1. 保留当前镜像、配置和可恢复备份。先确认四个 HTTPS 入口的最后一跳，记录应用容器实际看到的代理 IP。若 Docker 转发把普通直连和代理合并为同一网关地址，先改用独立代理网络或独立监听入口，不能把共享网关加进白名单。
2. 防火墙同时阻止公网 IPv4 和 IPv6 直达后端 1314。需要内网线路时明确设置 `LOVE_BIND_ADDRESS=192.168.31.95`，只允许家庭网段和指定代理访问，调整反代上游为该内网地址。绑定单个内网地址后，本机原来的 127.0.0.1 映射也会改变。容器内部健康检查仍使用自身回环。
3. 按实测设置 `TRUSTED_PROXY_IPS`。入口代理应校验对外域名，覆盖 `X-Forwarded-Host`（含非默认端口）、`X-Forwarded-Proto`（外部协议）、`X-Real-IP`（真实客户端地址），清理客户端自带的转发头，保留原始 Origin。无 X-Real-IP 时使用 X-Forwarded-For 最后一项。多层代理先在受控代理链内归一化。禁止在 Uvicorn 再次解析这些头。
4. 逐条检查 Lucky、节点小宝、CloudBase、Cloudflare 的证书、登录、刷新和写入，确认 HTTPS 响应的会话 Cookie 带 Secure。内网直连应能重新登录且不跳转，限可信 Wi-Fi 使用。明文不享受 TLS 保护。通过反代首次初始化必须设置 SETUP_TOKEN。若出现循环重定向或来源校验失败，检查代理来源、协议和端口，暂停切流，不放开公网 1314。
5. 服务端 HPP 只允许无授权参数的 Deno 执行，缺少运行时时停止插件调用。存储面板统计本地完成的 `.zip.enc` 和旧版 `.zip`，不含异地副本。上线前核对备份字节数并做独立恢复验证。需要回退时恢复旧镜像并保留防火墙和端口限制。

### 3.4.6 性能与稳定性

- 五个主标签页首次访问时才挂载，已打开的页面保留状态。首页汇总仅拉心情和纪念日，时光动态独立分页。离线升级可读取同一会话的旧首页摘要。
- 后台通知建连失败释放重入锁，探测期间恢复心跳则保留连接。会话失效后暂停探测，重新登录、切线或回前台时再尝试。
- 启动时保留上次线路的 350 毫秒优先窗口，随后自动选线使用首个成功响应。手动选择的线路仍优先等到探测结束。
- 时光页合并请求期间的实时刷新。翻页失败保留已读内容和游标，点列表底部重试，避免滚动反复触发请求。
- 视频首帧内存缓存增加 8 MiB 压缩字节上限，保留原有 48 条限制。磁盘缓存和全局图片解码缓存不变。
- 后台启动暂缓建立前台事件流，短暂失焦不重连。按流解码 UTF-8，异常未完成行超过 256 Ki 个代码单元时断开并退避重连。定位和后台消息服务参数不变。

### 3.4.5 双人回忆故事与自动相册

- 「我们的回忆」右上角打开「回忆故事与自动相册」。沿用当前月份与地点筛选，未选月份时打开最近有记录的月份。左右翻阅每日故事，点「回看这一天」查看原记录。
- 切换到「自动相册」可浏览整月去重照片，或选择单趟旅记。点照片可放大、滑动查看。地点沿用每日筛选口径，展示匹配日期的全部共享内容。
- 相册只读，按媒体 ID 去重，不创建文件副本，不修改原相册。先部署含 GET /api/memories/stories 的后端，无需数据库迁移。

### 3.4.4 双人年度回忆与旅行统计

- 在「今年的我们」或「我们的回忆」点右上角书本，默认打开最近有共享回忆的年份，可切换往年。点月份或记录最多的一天回看原始记录。
- 共享回忆沿用每日卡片的可见范围。照片按媒体 ID 全年去重，双方同一天都留下记录才算共同记录日。首页原年度小结保持原统计范围。
- 旅记按出发年归档。到访次数按已勾选且行程日期不晚于今天的站点统计，重复到访分别计数，常去地点按名称合并。仅有照片不算到访。
- 先部署包含 GET /api/memories/annual 的后端，再更新客户端。只读聚合，不需要数据库迁移。

### 3.4.3 旅行足迹与照片地图

- 安卓双人旅记列表可打开「足迹与照片地图」。全部照片地图右上角可切换足迹图层，单独相册不叠加旅记。
- 蓝色标记仅展示已勾选到访且有坐标的站点。点标记可查看同址的多次到访，点顶部地点数可浏览全部站点并返回旅记。
- 照片仍按自身 GPS 聚合，不用站点补坐标，不读取定位轨迹。没有带位置的照片时也能查看足迹。沿用现有接口，无需迁移。

### 3.4.2 我们的回忆

- 时光页右上角的书本按钮打开双人回忆。按记录日期自动生成每日卡片，支持月份和旅记地点组合筛选，点开可回看原记录。
- 整理共享动态、照片、心情、纪念日和已有到访或照片的旅记。旅记按出发日归档。未填写日期时使用空间时区的创建日。每天的照片按媒体 ID 去重。
- 不收录聊天、私人日记、草稿、心愿、锁定相册和未来日期。服务端只读聚合，不生成副本，不调用外部 AI。请先部署配套后端。

### 3.4.1 定位守护与界面清理

- 安卓端可在高德地图上分别选择家和单位。已有家的位置继续有效，关闭提醒保留地点，删除家同步关闭提醒。常用地点仅标注本人轨迹。
- 旧定位补传不再覆盖较新的位置。精简报备、账号、更新与插件管理页的诊断信息。
- 请先部署配套后端再更新客户端。常用地点使用现有 app_state 存储，无需手动迁移。

### 3.4.0 相册存储加固与全局 UI 精修（P0/P1 里程碑收官）

- 相册与存储：普通相册原图查重（覆盖本次所选与库内已有照片，支持跳过或继续上传，排除加密相册）；断点续传起点由 8 MiB 降至 2 MiB 且重试前先查已上传进度；新增相册分区占用、未完成上传占用展示与闲置分片清理。
- 全局 UI 精修：提升液态玻璃在高反差背景及深色模式下的可读性，优化弹窗层次与大字体适配、按钮按压/禁用/加载态反馈，统一空状态与错误页并修复嵌套滚动冲突。

### 3.3.9 定位与陪伴专项及设置清理

- 轨迹准确性与停留识别：减少定位漂移、误连线和虚假里程，不插值、断档自动断线；区分真实停留、定位抖动与长时间失联。
- 到家提醒：由本人主动授权设置围栏（坐标仅存服务端），自动识别离家与到家、支持稀疏心跳并防路过误报和重复提醒。
- 报备规则与设置瘦身：统一最高级别双人报备，移除旧的颗粒度/定时暂停/关闭区域及所有开发诊断、自检、测试通知与密钥展示入口，保留主动撤回授权能力，严重错误统一走顶部胶囊提示。

### 3.3.8 网络、聊天与性能合并更新

- 先升级后端，再升级两部手机。设置中的「线路与连接」可查看近 24 个小时桶的探测结果和最近切换原因。自动切线只选预置 HTTPS 候选。手选线路正常时保持选择。网关故障或连接超时时，自动重放限读取请求和携带 client_id 的记录创建请求。
- 有可用登录凭据时，部分页面可回看最近 7 天内的同步快照。只保存有大小上限的摘要，大列表不拼接不同时间的分页。相册缩略图和音乐依赖本机已有缓存。新增账单遇到临时网络故障会加密暂存，重新连通后按原账号及原 client_id 补发。离线编辑、删除不排队。
- 历史消息输入后先筛本机内容，再查服务端。失败重试保留引用、贴纸和媒体信息。聊天、发布和照片上传使用文件路径时，8 MiB 起按 2 MiB 分片续传。临时分片保留约 24 小时，旧后端返回 404/405 时退回原上传方式。
- 验收建议：测试两台手机 Wi-Fi 与移动网络切换、断网重启及换账号。核对账单与引用回复只出现一次。上传长视频时断网再试，确认进度恢复。性能需在同一台设备上对比冷启动、长列表与后台待机。

### 3.3.7 音乐库可靠性

- 重新投放时核对在用的歌曲记录、媒体关联与原件摘要。即使扫描清单丢失，也可依据数据库中已有的 SHA-256 去重。直接放在音乐库顶层的重复文件保留，旧投放目录里的副本仅在确认入库后清理。
- 在线下载复用前检查原件。缺失、大小异常或与已有摘要不符时不复用。没有历史摘要的旧记录只能核对文件状态和大小。并发下载在发布文件前再次查重。
- 预期时长至少 90 秒、文件小于 950 KiB 且无法测出时长时，不再按完整歌曲入库。已有错曲仍需通过歌曲菜单试听并替换原曲，升级不会批量改写历史文件。

### 3.3.6 升级与验收

- 先升级服务端，再更新两部手机。旧客户端未发送编辑前的正文，仍按原方式保存。对同一项的并发修改，新版返回 409，账本保留输入。不同字段合并，列表作为一个字段比较。
- 汇总页按创建时间和记录 ID 连续翻页。数据量大时会多发请求。可用同一秒创建的 1000 首歌、1 笔账和 1 个纪念日核对，账本和纪念日都应正常显示。
- 建议升级后手动执行一次加密备份，并在独立空目录试恢复。旧版失败时可能写入过不准确的成功时间，本次不推算历史成功时间。自动备份仍每 24 小时一次，失败后 1 小时重试，手动备份不顺延自动任务。
- 已关联的媒体原件缺失或字节数不符会阻止生成备份或恢复。按报错的媒体 ID 找回原件后重试，保留旧备份。可重建的预览文件缺失不阻止备份。


📄 **项目展示页**：[在线版（GitHub Pages）](https://gbyyhbot.github.io/love-space/showcase/) —— 源码在 [`docs/showcase/index.html`](docs/showcase/index.html)，随发版节奏同步更新。

## 功能一览

- **首页** — 恋爱天数、双方今日心情、下个纪念日倒计时、「历史上的今天」、「今年的我们」年度小结、快捷报备胶囊条
- **时光** — 图文/视频/语音动态，点赞评论，支持补记过去、按日期/作者/类型/关键词筛选；「传照片」可只进相册、不进时光
- **相册** — 动态照片自动汇总，支持拍摄时间排序、吸顶月份、3/4 列切换与照片地图；支持普通相册、**共享加密相册**与**个人私密相册**（完全账号隔离）
- **消息** — 双人即时聊天（文字/图片/语音/视频/歌曲卡/位置/表情贴纸），语音转文字（ASR）、逐人气泡皮肤、自定义壁纸，断线重连、失败重试、防重复发送（`client_id` 去重）
- **音乐** — 独立音乐页（只收录 `kind=music` 的歌曲，聊天语音不混入）；支持把音频放入 `data/media/music/` 自动扫描入库、多音源在线搜索/256k 试听/换源纠错（网易云 / 酷狗 / 酷我 / LX 脚本无权限 Deno 沙箱 / 平台扫码与短信登录）、本地缓存瞬时播放与通知栏全局播放器（详见 [`docs/music-sources.md`](docs/music-sources.md)）
- **双人旅记** — 共同旅行计划、AI 行程与预订预览、高德地点检索与地图标点、行囊清单、照片笔记、旅行预算与自动回忆生成（详见 [`docs/trip-rollout.md`](docs/trip-rollout.md)）
- **一起看** — 双人同步放映区与进度同步；Android 端本地运行 HPP 插件并兼容 Happy Capy 片源；服务端 HPP 兼容开关 `WATCH_SERVER_HPP` 默认关闭（详见 [`docs/watch-rollout.md`](docs/watch-rollout.md)）
- **我们** — 纪念日（公历/农历、每年重复/提前提醒）、共同愿望清单、每日心情、留言板、情侣问答、共同打卡、共同账本与自动记账、生理期（独立加密库 `period.db`，动态加权预测，双方可见可改）、报备信息卡
- **个人角落** — 私密日记（完全账号隔离）、草稿箱、定时惊喜（到期自动公开）、个人心愿、回收站（**永不自动删除**，只能由作者手动彻底删除）
- **通知** — App 前台服务保持 SSE 长连接发原生通知；外部渠道以企业微信机器人为主，另支持浏览器系统推送、SMTP、Bark、Server酱、PushPlus、Webhook、Telegram、钉钉、飞书、ntfy；铃铛未读数与通知中心均不计聊天消息
- **数据保障** — 每日自动备份（强制 AES-GCM 流式加密）、手动备份、个人数据导出（HTML/JSON 与 Obsidian Markdown）、完整恢复与迁移；媒体按来源分区存放（`chat` / `timeline` / `album` / `music` / `private` / `space` / `inbox`）

## 定位守护与情侣报备

- **后端** — peer 五表（最新状态 / 轨迹点 / 围栏点 / 报备事件 / 使用统计）、轨迹与事件上报接口（Cookie 鉴权 + 写门禁、`client_id` 幂等）、双方状态与按日轨迹查询、SOS 强推送口径、SSE 第 7 段 `peer_revision`（只刷定位与报备，不触发整站刷新）；落点带来源标记（`src`），服务端按源设精度门（高德 100 m / 原生 50 m）；轨迹保留 15 天滚动删除
- **App 采集** — 高德连续定位为主源、原生 LocationManager 为回退兜底（零 GMS），端上 GCJ-02 转换；轨迹页为可拖动的高德真地图 + 道路吸附；采样频率自适应三档（步行 60 s / 中速 30 s / 车速 15 s，迟滞防抖档），驻留侧有点位吸收与 15 分钟心跳补点
- **自动报备** — 报备页四页签（今日 / 轨迹 / 手机 / 设置）：足迹与轨迹回放、设备状态（电量 / 网络 / 解锁）、应用使用时间流与「正在使用」；分档策略可关、全局可停、暂停不补报，敏感应用端侧脱敏后才出设备，双方审计透明；手动报备不被 15 天清理误删
- **保活与兜底** — L1 被杀自恢复（前台服务协同复活 + WorkManager 周期看门狗，凭据经 AndroidKeyStore 加密续跑）；系统强行停止等端侧无解场景由 L2 服务端断联巡检兜底（白天 45 分钟 / 夜间 90 分钟无落点经企业微信告警机主，恢复自动消警）

## 快速开始（Docker Compose，推荐）

要求：服务器/NAS 已安装 Docker 与 Docker Compose。

运行只需要两个文件：`docker-compose.yml` 和 `.env`——镜像由 GitHub Actions 构建好推到镜像仓库，服务器/NAS 上不编译源码。

```bash
# 1. 建目录，放上仓库根目录的 docker-compose.yml
mkdir -p /path/to/love-space && cd /path/to/love-space

# 2. 首次远程初始化时设置一次性随机口令与加密备份密码（.env 已被忽略，不会提交）
echo "LOVE_IMAGE=ghcr.io/gbyyhbot/love-space:v3.3.2" >> .env
echo "SETUP_TOKEN=<改成你的随机口令>" >> .env
echo "BACKUP_PASSWORD=<妥善保存在密码管理器中的强密码>" >> .env

# 3. 拉镜像并启动（数据目录 ./data 会自动创建）
docker compose pull
docker compose up -d

# 4. 查看状态
docker compose ps
curl http://127.0.0.1:1314/health
```

通过配置好的 HTTPS 域名访问空间：

1. 第一个账号在页面完成初始化（需输入 `SETUP_TOKEN`）
2. 初始化完成后从 `.env` 删除 `SETUP_TOKEN` 并重启容器
3. 首页点「发送邀请」生成链接给另一半注册；双方绑定后注册自动关闭

### 镜像与标签

镜像由 GitHub Actions 构建，正式版由 `v*` tag 推送 `latest` + 版本标签，`main` 分支构建推送 `edge`：

| 仓库 | 地址 |
| --- | --- |
| GHCR（首选） | `ghcr.io/gbyyhbot/love-space` |
| Docker Hub（备用） | `2126263229/love-space` |

```bash
# 固定到某个版本，改 .env 后重建（用 down/up 才能真正换容器）
echo "LOVE_IMAGE=ghcr.io/gbyyhbot/love-space:v3.3.2" >> .env
docker compose pull && docker compose down && docker compose up -d
```

> ⚠️ 升级后以 `curl <地址>/api/status` 返回的 **build 号**验真，不要只看 pull 输出。
> GHCR 直连不可达时，可从 Docker Hub **按 digest** 拉同一构建产物再 retag；不要拿 Hub 的 `latest` 顶替。

容器默认带了日志轮转（`10m × 3`）、2G 内存上限、只读根文件系统与 `cap_drop: ALL`，避免长期运行把宿主拖垮。内存上限可用 `.env` 覆盖：

```bash
echo "LOVE_MEM_LIMIT=3g" >> .env
```

## Android App（Flutter）

正式 App 是 `app-flutter/` 的 Flutter 工程（Android 为主，iOS 目前搁置），采用 Impeller 自定义 GLSL 液态折射玻璃着色器与自适应背景明暗文字系统。

- **出包**：GitHub Actions 的「APK Release」工作流**手动触发**，产物发布到 GitHub Release `app-v<版本>`，App 内在线更新以 Releases 的资产 digest 对账
- **签名**：正式签名密钥通过仓库 secrets 注入；密钥缺失/损坏时工作流**硬失败**，禁止回退 debug 签名

```
ANDROID_KEYSTORE_BASE64      # base64 -w0 release.jks
ANDROID_KEYSTORE_PASSWORD
ANDROID_KEY_ALIAS            # love-space
ANDROID_KEY_PASSWORD
```

- **版本管理**：修改 `app-flutter/pubspec.yaml` 的 `version:`（如 `3.3.4+334`），发布 tag 与版本名对应为 `app-v3.3.4`
- **本地开发**：需要 Flutter 3.47.9（Dart 3.13.7）+ JDK 17。门禁以全量 `dart analyze` + `flutter test` 为准

```bash
cd app-flutter
flutter pub get --enforce-lockfile
dart analyze
flutter test
```

## 配置项（环境变量）

| 变量 | 默认 | 说明 |
|---|---|---|
| `DATA_DIR` | `/data` | 数据目录（主库 `love.db`、生理期独立库 `period.db`、媒体、备份、密钥），必须持久化 |
| `SETUP_TOKEN` | 空 | 首次远程初始化口令；使用一次性随机值，初始化完成后删除 |
| `LOVE_BIND_ADDRESS` | `127.0.0.1` | Compose 发布 1314 的宿主机 IP |
| `TRUSTED_PROXY_IPS` | 空 | 逗号分隔的精确 IPv4 或 IPv6 地址，不支持网段和通配符 |
| `ALLOWED_HOSTS` | 空 | 额外允许的 HTTPS 来源，逗号分隔的域名，可带端口 |
| `SECURE_COOKIES` | 已停用 | HTTPS 强制 Secure，只有确认的内网 HTTP 直连例外 |
| `PUBLIC_URL` | 空 | 对外访问地址（如 `https://love.example.com`），用于通知附带的跳转链接与来源校验 |
| `MAX_UPLOAD_MB` | `250` | 单文件上传上限 |
| `LOW_STORAGE_MB` | `1024` | 剩余存储低于该值（MB）时告警 |
| `BACKUP_EXTRA_DIR` | 空 | 额外备份目录（第二块盘/NAS 挂载路径） |
| `BACKUP_PASSWORD` | 空 | 强烈建议配置；新备份强制使用 AES-GCM 加密，忘记密码无法恢复 |
| `RUN_WORKER` | `true` | 是否运行内置定时任务（媒体转码、备份、通知投递、保留期清理） |
| `NOTIFY_ALLOWED_PRIVATE_HOSTS` | 空 | 允许通知发往的内网地址白名单（自建 Bark/Webhook 用） |
| `WATCH_SERVER_HPP` | `0` | 是否启用服务端 HPP 插件路由（默认关闭，Android 端使用本地插件） |
| `AMAP_WEB_KEY` | 空 | 高德 Web 服务 Key（用于轨迹道路吸附与双人旅记地点搜索） |
| `TRIP_AI_URL` / `TRIP_AI_MODEL` / `TRIP_AI_KEY` | 空 | 双人旅记 AI 行程规划接口配置（详见 [`docs/trip-rollout.md`](docs/trip-rollout.md)） |
| `MUSIC_API_BASE` / `MUSIC_GO_API_BASE` / `MUSIC_KUGOU_API_BASE` | 空 | 可选自建音乐 API 地址（详见 [`docs/music-sources.md`](docs/music-sources.md)） |

### 通知方式说明

- 安卓 App 使用自建前台服务保活 SSE 长连接并弹本地通知，零第三方推送依赖；系统强行停止 App 后连接中断，重新打开即恢复
- 实际外部触达以**企业微信机器人**为兜底主渠道；App 原生通知不可靠时以它为准
- 网页版可在「通知渠道与提醒偏好」开启浏览器系统推送，它绑定当前浏览器，和 App 是两套设备订阅
- 小米手机需允许恋爱空间自启动、通知与后台运行，并将电池策略设为「无限制」；定位共享另需开电池豁免与「后台高耗电时不限制」

## 云服务器与 NAS 部署要点

1. **域名与 HTTPS**：将域名解析到服务器，用 Nginx/Caddy 反代到容器 1314 端口并配置证书。
   Caddy 示例（自动 HTTPS）：

   ```
   love.example.com {
       reverse_proxy 127.0.0.1:1314 {
           header_up X-Real-IP {remote_host}
       }
   }
   ```

2. 设置 `PUBLIC_URL=https://love.example.com`，按升级检查填写 `TRUSTED_PROXY_IPS` 并重新创建容器。
3. **防火墙与网络**：公网只放行所需 TLS 入口（如 443 或 Lucky 4019）及证书验证端口，不要将 1314 明文 HTTP 端口直接暴露到公网；家庭 NAS 远程访问推荐走 HTTPS 反代或 Tailscale/WireGuard。
4. **备份**：每日自动备份在 `data/backups/`；可设 `BACKUP_EXTRA_DIR` 异地再存一份。备份包内含 `love.db` 与 `period.db`，恢复时一并还原。重要数据请另做异地副本。
5. **NAS 音乐目录**：把音频复制到 `data/media/music/` 顶层即可自动扫描入库（启动和每 5 分钟扫描顶层，跳过最近 2 分钟内修改的文件；兼容 `data/music-drop/`）。请勿直接改名或覆盖已入库歌曲。

## 恢复与迁移

在服务器上执行（`love-space` 为容器名）：

```bash
# 手动完整备份
docker exec love-space python -m app.manage backup

# 恢复 / 迁移到新目录（用于换设备、换服务器）
docker cp love-space:/data/backups/backup-XXXX.zip.enc .
docker run --rm -v /path/to/target:/target -v $PWD:/src 镜像名 \
    python -m app.manage restore /src/backup-XXXX.zip.enc /target/love-space-new
# 然后把 compose 的 data 卷指向 love-space-new，重启即可
```

恢复目标必须是新的空目录；恢复后所有登录会话与待发通知会被安全重置。

## 本地开发

后端 / Web 测试需安装 Deno 2 并加入 PATH。

```bash
python -m venv .venv && . .venv/bin/activate   # Windows: .venv\Scripts\activate
pip install -r requirements-dev.txt
uvicorn app.main:app --reload --port 8000 --no-proxy-headers
python -m pytest    # 全部测试：API 验收 + 媒体链路 + 安全 + 版本一致性
```

仓库共有三个工作流：`ci.yml`（后端 + Flutter 门禁）、`docker.yml`（镜像构建推送）、`apk-release.yml`（手动出包）。

### 改前端必须同时改两个版本号（否则用户会拿到「新 JS + 旧 CSS」）

`static/sw.js` 顶部的 `const VERSION` 与 `static/index.html` 里全部 `?v=` **必须同号**。`sw.js` 对 CSS 是 cache-first，版本号脱钩时旧 CSS 缓存会一直被命中，表现为样式莫名错乱。

前端拆成了多个 classic script（共享全局作用域，靠 `defer` 保证顺序）：

| 文件 | 职责 |
| --- | --- |
| `static/chat.js` | 私聊消息流 / 壁纸 / 表情 / 气泡 / 贴纸面板 |
| `static/music.js` | 歌单页与选歌弹窗 |
| `static/period.js` | 生理期日历 / 分析 / 记录表单 |
| `static/vendor/leaflet/leaflet.js` | 照片地图引擎 |
| `static/photo-map.js` | 照片地图聚合与交互 |
| `static/app.js` | 其余页面渲染核心 |

⚠️ 上述脚本 **必须排在 `app.js` 之前**（`app.js` 末尾的 `boot()` 会调用它们）。新增/拆分文件要同步三处：`static/index.html` 的 `<script>`、`static/sw.js` 的 `BUNDLES`、`tests/test_version_consistency.py` 校验。

### 网页版本号从 git tag 来

`/api/status` 的 `version` / `build` 是构建期注入的：`LOVE_VERSION` 取最近的 `v*` tag（`--match 'v*'`，避免撞上 APK 的 `app-v*` tag），`LOVE_BUILD` 为短 commit + 日期。发版只需打 tag：`git tag v3.3.x && git push --tags`。

### 专题文档

- 音乐音源与登录说明：[`docs/music-sources.md`](docs/music-sources.md)
- 双人旅记配置与验收：[`docs/trip-rollout.md`](docs/trip-rollout.md)
- 一起看兼容与开关说明：[`docs/watch-rollout.md`](docs/watch-rollout.md)

## 安全与隐私设计

- 未登录无法访问任何 API 与媒体文件；所有媒体经 `media_visible` 权限校验后流式返回；写接口一律需要 `X-Love-Space: 1` 头
- 鉴权为纯 Cookie（`love_session`，HttpOnly + SameSite=Strict，30 天）；实时通道是 SSE（`/api/events`）
- Service Worker 仅缓存静态页面资源；登录记录与媒体不支持离线读取，退出时清除本机草稿与推送订阅
- 私密日记、草稿、未公开惊喜、个人私密相册与个人账单均按账号隔离，不出现在对方的页面、搜索、相册、统计、通知与导出中；生理期数据存独立加密库 `period.db`
- 外部脚本运行（LX 音源、可选服务端 HPP）优先在零权限 Deno 沙箱（或 Node `--permission`）及最小化环境变量下隔离执行，禁止访问宿主密钥与文件
- 渠道密钥用 Fernet 加密存储；密码使用 scrypt 哈希；登录/注册/相册密码校验均有频率限制
- 通知仅发送安全摘要，聊天/私密内容不带正文；外发通知强制 HTTPS 与公网校验（防 SSRF）
- 定位数据只存自有服务器，轨迹点 15 天滚动删除；对方关闭共享时界面明示「已关闭」
- 备份文件权限 600，支持流式 AES-GCM 加密；导出仅包含本人有权查看的内容

## 已知约定

- 时区默认北京时间，可在空间设置修改
- 静态资源与 JSON 走 gzip（`app.main.SelectiveGZip`）；但 `/api/events`（SSE）、`/media/`、`/api/export` 原样直出，以保证实时帧与视频 Range 拖动正常
- iPhone 网页推送需 iOS 16.4+ 先「添加到主屏幕」后使用
- 回收站内容永不自动删除；手动彻底删除仅限作者，且必须先软删进回收站再执行
