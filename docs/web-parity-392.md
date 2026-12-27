# 恋爱空间 Web 全功能同步 App 3.9.2 功能与验收矩阵

- **工作树**：`D:\Dev\love-space-web-392`
- **分支**：`antigravity/web-parity-392`
- **基线提交**：`4d4cfea`（App `3.9.2+392`）
- **基准来源**：
  - `app-flutter/lib/main.dart`（52 条路由、5 主标签）
  - `app-flutter/lib/features/**`（页面、子页签、弹窗与按钮）
  - 服务端 `app/` 18 个路由文件（157 个 HTTP 接口；其中 `watch_server.py` 的 18 个接口仅在 `WATCH_SERVER_HPP` 启用时挂载）
  - Web 前端：`static/app.js`、`chat.js`、`music.js`、`period.js`、`photo-map.js`（后续阶段按需拆出 `peer.js`、`trips.js`、`watch.js`）
- **状态枚举**：`已对齐` / `部分` / `缺失` / `平台限制`

---

## 一、基线检查与性能指标（阶段 1 采集，临时 `DATA_DIR`、`RUN_WORKER=false`）

| 检查项 | 命令 | 基线结果 |
|---|---|---|
| Python 语法检查 | `python -m py_compile app/*.py scripts/*.py` | ✅ Exit 0 |
| JS 语法检查 | `node --check static/*.js app/*.mjs` | ✅ Exit 0 |
| Node 单元与公式测试 | `node --test tests/hpp_android_bridge.test.mjs tests/music_web.test.mjs` + 3 个 `period_*.mjs` | ✅ 全通过（5/5 + 全部生理期用例） |
| Playwright 冒烟 | `python tests/e2e/smoke.py`（Edge） | ✅ 24/24 通过 |
| pytest 全量 | `python -m pytest -q` | 879 passed, 6 skipped, 2 failed（仅 `test_hpp_runner_env_strips_secrets_and_blocks_code_gen` 与 `test_hpp_runner_end_to_end_with_aes_image_and_hls`，均因本机未安装 Deno 报 503 `SANDBOX_UNAVAILABLE`，CI 环境安装 Deno） |
| 阶段 5 专项 E2E | `python tests/e2e/parity_392.py` | ✅ 53/53 通过（双账号闭环、相册锁、旅记 409、个人心愿、一起看同步、自动记账解析、非 admin 零请求重定向、手机/桌面浅深色截图、防重叠断言、SW v311 与退出清理） |
| 阶段 5 `smoke.py` | `python tests/e2e/smoke.py` | ✅ 24/24 通过 |

### 性能对比（`390×844`，基线 `4d4cfea` vs 改造后 `?v=311`）

| 指标 | 基线耗时 (ms) | 改造后耗时 (ms) | `shellReused` 对比 |
|---|---:|---:|---|
| 首页首屏渲染 | 545.5 | 392.5 | — |
| 切到时光 `timeline` | 71.8 | 65.9 | `false` → `true` |
| 切到相册 `albums` | 46.1 | 63.4 | `false` → `true` |
| 切到我们 `together` | 95.0 | 43.2 | `false` → `true` |
| 切到角落 `personal` | 59.9 | 44.1 | `false` → `true` |
| 切回首页 `home` | 31.7 | 90.1 | `false` → `true` |

### 视觉验收截图（位于已 `.gitignore` 的 `test-results/parity-392/`）
- `mobile-home-light.png` / `mobile-home-dark.png`：手机端海岸手账满幅背景、无整条底板顶/底栏、选中项玻璃胶囊、快捷报备条
- `mobile-peer-today.png`：报备中心四栏无底板导航、`+` 悬浮互动按钮、浏览器平台说明
- `mobile-trip-detail.png`：双人旅记详情页（5 子页签 + 天数选择 + 单行顶栏返回）
- `mobile-watch.png`：一起看房间 16:9 舞台与同步控制条
- `mobile-settings.png`：Apple 分组风格设置主页与彩色圆角徽章
- `desktop-home-light.png` / `desktop-home-dark.png` / `desktop-together-dark.png`：桌面双栏布局与深浅色主题

---

## 二、5 个主标签与壳层导航对照

| # | 主标签 | App 3.9.2 规范 | 基线 Web (`4d4cfea`) | 状态 | 差距说明与验收标准 |
|---|---|---|---|---|---|
| T0 | 首页 (`home`) | `HomePage`，海岸手账默认封面 + 快捷报备条 + 今日心情/纪念日 + 历史上的今天 + 年报 | 仅 4 栏导航，无海岸手账默认图，无报备条，年报内嵌无独立页 | 部分 | 补齐 `coast.png`、暖粉→暖白→浅青不透明渐变、快捷报备条、独立 `#on-this-day` / `#yearbook` / `#memories*` |
| T1 | 时光 (`timeline`) | `TimelinePage`，搜/筛 + 我们的回忆入口 + 无限分页 | 已有搜/筛/分页，无回忆入口、无附带歌曲 | 部分 | 补齐回忆入口、附带歌曲、滚动位置恢复 |
| T2 | 相册 (`albums`) | `AlbumPage`，分类/时间/地图 + 3/4 列密度 + 月份跳转 + 加密相册锁 | 已有分类/时间/地图，无相册锁、无密度切换、无月份跳转、无上传去重预检 | 部分 | 补齐双作用域相册锁、隐私门禁、密度切换、月份跳转、重复预检 |
| T3 | 我们 (`together`) | `TogetherPage`，生理期/报备双宽卡 + 日常互动 7 项 + 计划与回忆 7 项 | 无报备中心、无双人旅记、无一起看，混入个人心愿与个人入口 | 部分 | 重组为 App 3.9.2 分组布局，保留 Web 独有聊天记录导入与摆拍参考 |
| T4 | 角落 (`personal`) | `PersonalPage`，5 页签（私密日记/草稿箱/定时惊喜/回收站/个人心愿） | 未作为第 5 个主标签（挂在侧栏底部），仅 4 页签（个人心愿在「我们」下） | 部分 | 升级为第 5 个主标签，合并 5 页签并保留 `#together/personal-wish` 兼容别名 |
| C1 | 顶栏与底栏玻璃态 | 无整条实色底板，仅选中项与顶栏按钮胶囊玻璃态；正文不覆盖标题与标签 | 已去掉整条底板，仅保留选中项玻璃指示；预留安全区与顶/底渐隐遮挡带 | 已对齐 | 阶段 2 已提交，阶段 5 截图与坐标断言复核 |
| C2 | 快捷记录入口 | Dock 把手点击/上滑原地展开 6 格面板（发动态/传照片/记心情/写日记/留惊喜/记一笔） | 手机端 Dock 把手点击/上滑原地展开 6 格抽屉，桌面端侧栏按钮打开同源 6 格弹窗 | 已对齐 | 阶段 2 已提交 |
| C3 | 避免整壳重绘 | `IndexedStack` 常驻，切页不重建顶栏/底栏 | `renderShell()` 复用现有 `.shell` / `.sidebar` / `.topbar` DOM，仅局部更新状态、角标与 `#page` | 已对齐 | 阶段 2 已提交，阶段 5 复测 `shellReused: true` |
| C4 | Hash 深链、前进返回与草稿 | `go_router` 52 路由，保滚动位置与草稿 | 已支持嵌套深链解析、旧 hash 兼容、`scrollByRoute` 恢复、`composer`/`chat-text` 草稿保持 | 已对齐 | 阶段 2 已提交，阶段 5 端到端验证 |

---

## 三、App 3.9.2 全量 52 路由对照矩阵

| # | App 路由 | 模块 / 弹窗 / 按钮 | 后端 API & 权限校验 | 基线状态 | 差距说明 | 验收标准 / 测试证据 |
|---|---|---|---|---|---|---|
| 1 | `/splash` | 启动恢复态 | `GET /api/status`（公开）、`GET /api/me`（登录） | 已对齐 | `index.html` 启动加载屏 | `smoke.py` 首屏通过 |
| 2 | `/login` | 登录 / 初始化 / 邀请加入 | `POST /api/setup`、`POST /api/login`、`POST /api/join` | 已对齐 | 完整支持 | 双账号建立与登录回归 |
| 3 | `/home` | 首页、封面裁切、导出恋爱卡片、今日心情、快捷报备条 | `GET /api/me`、`GET /api/on-this-day`、`GET /api/yearbook`、`GET /api/peer/report-presets`、`POST /api/peer/report` | 部分 | 缺 `coast.png` 默认封面、缺快捷报备条 | 截图验证 + 双账号报备回归 |
| 4 | `/on-this-day` | 历史上的今天独立二级页（选日期/回今天/故事详情） | `GET /api/on-this-day?date=` | 已对齐 | 阶段 4 已实现 `#on-this-day` 独立页与日期选择 | `parity_392.py` |
| 5 | `/yearbook` | 年度回忆报告页 + 跳转双人年度回忆 | `GET /api/yearbook?year=`、`GET /api/memories/annual` | 已对齐 | 阶段 4 已实现 `#yearbook` 与 `#memories/annual` | `parity_392.py` |
| 6 | `/messages` | 私聊、引用/置顶/撤回/搜索、语音/位置/图片/贴纸/歌曲、正在输入、ASR、壁纸、气泡 | `GET/POST /api/records(kind=chat)`、`POST /api/typing`、`POST /api/asr`、`POST /api/records/{id}/recall\|pin\|like`、`GET /api/bubbles`、`GET /api/media/images` | 已对齐 | 阶段 4 已补齐 typing/ASR/新消息提示/16宫格报备旅记一起看 | `smoke.py` + `parity_392.py` |
| 7 | `/profile` | 账号资料、头像、修改密码、退出登录 | `PUT /api/profile`（本人）、`POST /api/logout` | 已对齐 | 阶段 4 已实现独立 `#profile` 路由 | `parity_392.py` |
| 8 | `/settings` | 设置主页（分组索引 + 关于页脚 + APK 下载/检查更新） | `GET /api/status`、`GET /api/storage`（仅 admin） | 已对齐 | 阶段 4 已改为分组索引 | `parity_392.py` |
| 9 | `/settings/theme` | 7 套主题 + 自定义色 + 浅深色 + 字号 + 减弱动画 | `PUT /api/space`（全量合并） | 已对齐 | 阶段 4 已拆出 `#settings/theme` | `parity_392.py` |
| 10 | `/settings/cover` | 主页背景封面选择与平移缩放裁切 | `POST /api/media`、`PUT /api/space`（`cover`, `cover_pos`） | 已对齐 | 阶段 4 已拆出 `#settings/cover` | `parity_392.py` |
| 11 | `/settings/links` | 线路与连接测速 | `GET /api/routes` | 已对齐 | `#settings/links` 测速正常、明确平台差异 | `parity_392.py` |
| 12 | `/settings/notify` | 浏览器通知权限、Web Push 订阅/退订/测试 | `GET /api/webpush`、`PUT /api/webpush/subscription`、`POST /api/webpush/unsubscribe`、`POST /api/webpush/test` | 已对齐 | 阶段 4 已拆出 `#settings/notify` + 平台差异说明 | `parity_392.py` |
| 13 | `/settings/peer-share` | 报备设置（映射报备中心 tab 3） | `GET/PUT /api/peer/settings`、`GET/PUT /api/peer/places`、`GET/PUT /api/peer/home`、`GET /api/peer/policy-audit` | 已对齐 | 阶段 3 已在 `static/peer.js` 实现策略、常用地点、预设、停止共享与审计流水 | `parity_392.py` 双账号回归 |
| 14 | `/settings/export` | 数据导出（ZIP / Markdown / ICS） | `GET /api/export`、`GET /api/export/markdown`、`GET /api/export/ics` | 已对齐 | 阶段 4 已拆出 `#settings/export` | `parity_392.py` |
| 15 | `/settings/invite` | 邀请另一半入住（24h 一次性链接） | `POST /api/invite`（未满 2 人） | 已对齐 | 阶段 4 已拆出 `#settings/invite` | `parity_392.py` |
| 16 | `/settings/space` | 空间信息（名称、纪念起始日） | `PUT /api/space`（全量合并） | 已对齐 | 阶段 4 已拆出 `#settings/space` | `parity_392.py` |
| 17 | `/settings/chat-wallpaper` | 聊天背景设置 | `PUT /api/space`（`chat_bg*`） | 已对齐 | 阶段 4 已拆出 `#settings/chat-wallpaper` | `parity_392.py` |
| 18 | `/settings/chat-bubble` | 聊天气泡皮肤选择 | `GET /api/bubbles`、`PUT /api/profile` / `PUT /api/space` | 已对齐 | 阶段 4 已拆出 `#settings/chat-bubble` | `parity_392.py` |
| 19 | `/channels` | 外部通知渠道（10 种渠道、12+ 事件、静默时段、发送记录重试） | `GET/POST/DELETE /api/channels`、`POST /api/channels/{id}/test`、`GET /api/deliveries`、`POST /api/deliveries/{id}/retry` | 已对齐 | 保留 Web Push 入口，核对事件表一致 | `test_i18n_batch_288.py` + 页面回归 |
| 20 | `/notices` | 通知中心（按事件分组折叠、单条已读跳转、全部已读、删除已读） | `GET /api/notices`、`POST /api/notices/{id}/read`、`POST /api/notices/read`、`DELETE /api/notices/read` | 已对齐 | 阶段 4 已实现分组折叠与单条已读直达 | `parity_392.py` |
| 21 | `/backups` | 完整备份与存储占用（仅管理员） | `GET /api/backups`、`POST /api/backups`、`GET /api/backups/{name}`、`GET /api/storage`、`POST /api/storage/clear-partials` | 已对齐 | 阶段 4 已补齐非 admin 零请求重定向与清理未完成上传 | `parity_392.py` |
| 22 | `/period` | 生理期主页面 | `GET/POST/PUT/DELETE /api/records(kind=period)`、`POST /api/records/{id}/restore` | 已对齐 | 核对软删恢复与最新卡片文案 | `smoke.py` + 3 个 `period_*.mjs` 全过 |
| 23 | `/period/analysis` | 生理数据分析（13 节图表报告） | 同上（纯前端同源计算） | 已对齐 | 核对与 App 指标一致性 | 页面渲染无报错 |
| 24 | `/personal/diary-form` | 新建/编辑私密日记 | `POST/PUT /api/records(kind=diary)` | 已对齐 | 通过弹窗编辑，补深链支持 | `#personal/diary-form` 可用 |
| 25 | `/personal/publish` | 草稿发布到时光 | `POST/PUT /api/records(kind=post)` | 已对齐 | 阶段 4 草稿箱增加「发布到时光」 | `parity_392.py` |
| 26 | `/personal/surprise-form` | 新建/编辑定时惊喜 | `POST/PUT /api/records(kind=surprise)` | 已对齐 | 补深链支持 | `#personal/surprise-form` 可用 |
| 27 | `/personal/wish-form` | 创建个人加密心愿（6–128 位密码） | `POST /api/personal-wishes` | 已对齐 | 阶段 4 已移入「角落 → 个人心愿」并保留旧别名 | `parity_392.py` |
| 28 | `/personal/wish-unlock` | 伴侣解锁个人心愿 | `POST /api/personal-wishes/{rid}/unlock`（错误限流） | 已对齐 | 同上 | `parity_392.py` 双账号解锁 |
| 29 | `/together/mood` | 每日心情 | `GET/POST/PUT/DELETE /api/records(kind=mood)` | 已对齐 | 核对零占位按钮 | 页面 CRUD 正常 |
| 30 | `/together/note` | 悄悄留言 | `GET/POST/PUT/DELETE /api/records(kind=note)` | 已对齐 | 核对零占位按钮 | 页面 CRUD 正常 |
| 31 | `/together/wish` | 共同愿望 | `GET/POST/PUT/DELETE /api/records(kind=wish)` | 已对齐 | 核对完成态与发动态联动 | 页面 CRUD 正常 |
| 32 | `/together/anniversary` | 纪念日 | `GET/POST/PUT/DELETE /api/records(kind=anniversary)` | 已对齐 | 公历/农历/一次性与倒计时 | 页面 CRUD 正常 |
| 33 | `/together/calendar` | 共同年历 | `GET /api/calendar?month=` | 已对齐 | 月份切换与当日详情 | 页面渲染正常 |
| 34 | `/together/question` | 情侣问答（双盲揭晓） | `POST /api/records/{id}/answer` | 已对齐 | 题库 + 双盲揭晓 | 双账号验证 |
| 35 | `/together/habit` | 共同打卡 | `POST /api/records/{id}/check`（每日幂等） | 已对齐 | 打卡与连胜显示 | 双账号验证 |
| 36 | `/together/quest` | 恋爱清单（40 灵感 + 自定义 + 进度条） | `GET/POST/PUT/DELETE /api/records(kind=quest)` | 已对齐 | 进度与记录时刻联动 | 页面 CRUD 正常 |
| 37 | `/together/trips` | 双人旅记列表（创建/编辑/预报/AI 规划/顺延/导出） | `GET/POST/PUT/DELETE /api/records(kind=trip)`、`POST /api/trips/weather`、`POST /api/trips/plan` | 已对齐 | 阶段 3 已在 `static/trips.js` 实现 | `parity_392.py` |
| 38 | `/together/trips/:id` | 旅记详情（行程/地图/花费/行李/回忆 5 页签） | `PUT /api/records/{id}`（乐观锁 409）、`DELETE /api/trips/{rid}/revisions/{rev}`、`POST /api/trips/road`、`POST /api/trips/places`、`POST /api/media` | 已对齐 | 阶段 3 已在 `static/trips.js` 实现（严格匹配 Pydantic 字段、小票上传、双人偏好与确认） | `parity_392.py` |
| 39 | `/together/ledger` | 共同账本（共同/我的范围、统计、自动记账解析） | `GET/POST/PUT/DELETE /api/records(kind=ledger)`、`POST /api/ledger/parse`、`POST /api/ledger/auto` | 已对齐 | 阶段 4 补齐范围切换与粘贴文本解析入账（无障碍截屏列平台限制） | `parity_392.py` |
| 40 | `/together/music` | 音乐库、播放器、歌词、收藏、在线设置、登录、修复 | `GET/POST/PUT/DELETE /api/records(kind=music)`、`/api/music/config`、`/api/music/test`、`/api/music/search`、`/api/music/lyrics`、`/api/music/audition`、`/api/music/import`、`/api/music/library/{rid}/replace`、`/api/music/login*`、`/api/music-drop/scan` | 已对齐 | 阶段 4 补齐搜索/收藏/设置/扫码登录/修复替换/投递箱扫描 | `music_web.test.mjs` + `smoke.py` |
| 41 | `/watch` | 一起看房间（16:9 舞台、播放同步、邀请、边看边聊） | `GET/PUT /api/watch`、`GET /api/media/videos`、SSE `watch`/`chat` | 已对齐 | 阶段 3 已在 `static/watch.js` 实现 | `parity_392.py` 双端同步 |
| 42 | `/watch/browse` | 片源浏览（空间视频 + Happy Capy + 可选 HPP 聚合搜索） | `GET /api/drama-sources`、`GET /api/dramas/{sid}/{provider}*`、`GET /api/drama-check/*`、可选 `/api/watch/search` & `/api/watch/hpp/*` | 已对齐 | 阶段 3 已实现并兼容 `WATCH_SERVER_HPP=0` 诚实提示 | `parity_392.py` |
| 43 | `/watch/plugins` | 来源管理（Capy 服务增删启停代理诊断 + 可选 HPP 订阅） | `POST/DELETE /api/drama-sources`、`PUT /api/drama-sources/enabled\|proxy`、`GET /api/drama-sources/diagnostics`、可选 `/api/watch/hpp/*` & `/api/watch/proxy*` | 已对齐 | 阶段 3 已实现并明确服务端开关状态 | `parity_392.py` |
| 44 | `/together/dashboard` | 数据看板 | `GET /api/dashboard` | 已对齐 | 核对图表与浅深色对比度 | 页面渲染正常 |
| 45 | `/together/weekly` | 回忆周报（切周 + 一键复制文字版） | `GET /api/weekly?offset=` | 已对齐 | 核对 4 行文字复制格式 | 页面渲染与复制验证 |
| 46 | `/together/peer-report` | 报备中心 · 今日（状态/使用摘要/足迹/事件流/回应/互动/SOS） | `GET /api/peer/status`、`/events`、`/state-daily`、`/usage-daily`、`/track`、`POST /api/peer/report`、`/events/{id}/ack`、`/sos` | 已对齐 | 阶段 3 已在 `static/peer.js` 实现（含手动单次定位签到与平台说明） | `parity_392.py` |
| 47 | `/together/peer-report/track` | 报备中心 · 轨迹（14 天、Leaflet GCJ-02 地图、回放、street 降级） | `GET /api/peer/track?date=` | 已对齐 | 阶段 3 已实现并复用 `PhotoMap.ensureLeaflet` | `parity_392.py` |
| 48 | `/together/peer-report/phone` | 报备中心 · 手机使用（24h 图、时间流/Top5/网络记录、策略降级） | `GET /api/peer/usage-daily?date=` | 已对齐 | 阶段 3 已实现 | `parity_392.py` |
| 49 | `/settings/peer-share/preview` | 对方视角预览 | `GET /api/peer/settings`、`/usage-daily`、`/track` | 已对齐 | 阶段 3 已实现 | `parity_392.py` |
| 50 | `/settings/peer-share/sensitive` | 敏感软件过滤清单 | `GET/PUT /api/peer/settings`（`policy.sensitivePkgs`） | 平台限制（已提供替代） | 浏览器不可枚举已装应用，已支持编辑 `sensitive_pkgs` 并引导 App 选择 | `parity_392.py` |
| 51 | `/album/map` | 照片地图（独立路由 + 旅记足迹叠加 `?trips=1` + 隐私锁门禁） | `GET /api/photos/map`、`POST /api/photos/by-ids`、`GET /api/records(kind=trip)` | 已对齐 | 阶段 3 补齐 `#albums/map` 与共同旅行足迹叠加 | `parity_392.py` |
| 52 | `/album/viewer` | 全屏照片查看器（缩放/左右滑/下拉关闭/删除/下载/隐私门禁） | `GET /media/{mid}`、`DELETE /api/records/{id}` | 已对齐 | 阶段 3 补齐未解锁拦截与立即上锁 | `parity_392.py` |

---

## 四、Web 端额外对齐的共享回忆路由（非 52 条顶层独立注册但 App 内存在页面）

| 页面 | Web 路由 | 后端 API | 基线状态 | 计划 |
|---|---|---|---|---|
| 我们的回忆 | `#memories` | `GET /api/memories` | 已对齐 | 阶段 4 已实现 |
| 回忆故事 | `#memories/stories` | `GET /api/memories/stories` | 已对齐 | 阶段 4 已实现 |
| 双人年度回忆 | `#memories/annual` | `GET /api/memories/annual` | 已对齐 | 阶段 4 已实现 |

---

## 五、Web 独有能力（必须完整保留）

| 能力 | Web 路由 / 入口 | 后端 API | 状态 |
|---|---|---|---|
| 聊天记录导入（微信 / QQ / 抖音，预览、筛选、搜索、分页、转草稿、删除） | `#imports`、`#importdetail` | `POST /api/imports/preview`、`POST /api/imports`、`GET /api/imports`、`GET /api/imports/{id}/messages`、`DELETE /api/imports/{id}` | 保留 |
| 浏览器 Web Push 订阅与测试（VAPID） | `#channels` / `#settings/notify` | `GET /api/webpush`、`PUT /api/webpush/subscription`、`POST /api/webpush/unsubscribe`、`POST /api/webpush/test` | 保留 |
| 数据直下（回忆 ZIP、Markdown 第二大脑 ZIP、ICS 日历） | `#settings/export` | `GET /api/export`、`GET /api/export/markdown`、`GET /api/export/ics` | 保留 |
| 情侣摆拍参考图库 iframe（含 AI 合成台同源转发） | `#figure` | `/pose-gallery/poses`、`POST /api/proxy`、`GET/PUT /api/pose-ai/*` | 保留 |

---

## 六、平台限制清单（严禁伪造数据或降低隐私）

| 原生能力 | 浏览器限制原因 | Web 替代方案 / 接续指引 |
|---|---|---|
| 后台持续定位 / 轨迹采样与围栏触发 | 浏览器无常驻后台 GPS 守护服务 | 展示 App 同步的真实历史状态与轨迹；提供需用户显式点击授权的「单次手动位置签到」 |
| Android UsageStats 应用使用时长采集 | 浏览器无法读取系统亮屏/解锁/前台应用统计 | 展示 App 已同步的真实使用数据与策略裁剪视图；提示在 App 中开启采集 |
| 已安装应用列表枚举（敏感软件多选） | 浏览器沙箱禁止读取设备安装应用 | 支持查看与手动维护 `policy.sensitivePkgs` 包名过滤列表，并引导在 App 中勾选 |
| Android 通知权限/前台服务常驻/小米 HyperOS 保活引导 | 仅适用原生 Android 壳 | 提供浏览器 `Notification` 权限与 Web Push 订阅状态，并明确提示原生保活需在 App 设置 |
| 系统生物识别解锁（指纹/面容） | Web 端无原生密钥库生物识别回退链（除非 WebAuthn 绑定） | 使用服务端 PBKDF2 校验的共享/个人密码解锁，解锁态仅驻留内存并在登出/上锁时清空 |
| 无障碍截屏自动记账 | 浏览器无法监听其他 App 界面 | 提供「粘贴账单文本解析」调用 `POST /api/ledger/parse` 预填并 `POST /api/ledger/auto` 入账 |
| 本地 APK 下载更新与校验安装 | 浏览器不执行原生安装包校验与安装 | 展示服务端 `/api/status` 版本信息与 GitHub Release / 直链下载指引 |
| Android 原生线路切换（`LinkBridge`） | 浏览器同源限制无法替换 WebView 宿主源 | Web 端展示多线路测速结果并注明原生切换需在 App 内完成 |
| 服务端 HPP JS 插件执行 | 后端默认 `WATCH_SERVER_HPP=0`（Android 在端侧运行插件） | 若服务端未启用，页面明确提示「服务端未开启 HPP 扩展源」，保留空间视频与 Happy Capy 源 |

---

## 七、服务端 18 个路由文件覆盖索引（157 接口）

- `main.py` (29): status/health/routes/apk/proxy/pose-ai/watch/drama*/asr/index/manifest
- `account_routes.py` (6): setup/login/logout/invite/join/me
- `space_routes.py` (4): profile/space/bubbles
- `record_routes.py` (12): records CRUD/ledger parse&auto/personal-wishes/trips revisions/restore/purge
- `interaction_routes.py` (8): recall/pin/typing/like/comments/answer/check
- `album_routes.py` (9): duplicates/photos/map/by-ids/album-lock/media images&videos
- `peer_routes.py` (17): places/home/location/events/sos/status/track/state-daily/usage-daily/policy-audit/settings/collector-state
- `report_routes.py` (5): report/ack/report-presets/usage-snapshot
- `trip_routes.py` (4): road/weather/plan/places
- `overview_routes.py` (8): dashboard/weekly/yearbook/calendar/memories*/on-this-day
- `media_routes.py` (5): chunk/clear-partials/upload/media
- `event_routes.py` (5): notices/read/delete/events(SSE)
- `channel_routes.py` (11): native-push/webpush/channels/deliveries
- `backup_routes.py` (8): export*/backups*/music-drop/storage
- `import_routes.py` (5): imports preview/create/list/messages/delete
- `music_routes.py` (11): config/test/search/lyrics/check/library/audition/replace/import/stream
- `music_login.py` (2): login status/action
- `watch_server.py` (18): 仅 `WATCH_SERVER_HPP` 启用时挂载（catalog/proxy/sources/hpp*/search/stream/part）
