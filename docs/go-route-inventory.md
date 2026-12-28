# 第三轮路由核对

默认 150 项。启用 HPP 和图库后共 173 项，含 167 个方法与路径组合及 6 个挂载点。Go 覆盖 8 项，其余 165 项保留 Python。

按 HTTP 方法和路径精确匹配。Go 另有公开的 `GET /healthz` 就绪探针，不替代 Python 的 `GET /health`。Go 未注册的方法或路径返回 405 或 404，不代理到 Python。

“登录”表示声明 current_user 依赖。无会话依赖的接口仍可能要求初始化令牌、密码、邀请码或来源校验。仅核对注册和迁移范围，未对保留在 Python 的写接口发起请求。

在 contracts 分支运行 `python -m tests.go_parity.route_inventory --core ../love-go-core`。Go 测试通过 chi.Walk 核对实际路由。变更清单需逐条复核后用 --write 更新。

| 方法和路径 | 注册模块 | 启用条件 | 会话 | 第三轮结论 |
|---|---|---|---|---|
| `GET /api/me` | account_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `POST /api/invite` | account_routes | 默认 | 登录 | 保留 Python，账户、会话写入与限流 |
| `POST /api/join` | account_routes | 默认 | 无会话依赖 | 保留 Python，账户、会话写入与限流 |
| `POST /api/login` | account_routes | 默认 | 无会话依赖 | 保留 Python，账户、会话写入与限流 |
| `POST /api/logout` | account_routes | 默认 | 登录 | 保留 Python，账户、会话写入与限流 |
| `POST /api/setup` | account_routes | 默认 | 无会话依赖 | 保留 Python，账户、会话写入与限流 |
| `GET /api/album-lock/status` | album_routes | 默认 | 登录 | 保留 Python，相册密码、限流及媒体可见性 |
| `GET /api/media/images` | album_routes | 默认 | 登录 | 保留 Python，相册密码、限流及媒体可见性 |
| `GET /api/media/videos` | album_routes | 默认 | 登录 | 保留 Python，相册密码、限流及媒体可见性 |
| `GET /api/photos` | album_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `GET /api/photos/map` | album_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `POST /api/album-lock/password` | album_routes | 默认 | 登录 | 保留 Python，相册密码、限流及媒体可见性 |
| `POST /api/album-lock/verify` | album_routes | 默认 | 登录 | 保留 Python，相册密码、限流及媒体可见性 |
| `POST /api/photos/by-ids` | album_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `POST /api/photos/duplicates` | album_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `GET /api/backups` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `GET /api/backups/{name}` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `GET /api/export` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `GET /api/export/ics` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `GET /api/export/markdown` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `GET /api/storage` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `POST /api/backups` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `POST /api/music-drop/scan` | backup_routes | 默认 | 登录 | 保留 Python，文件、导出与备份权限 |
| `DELETE /api/channels/{cid}` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `GET /api/channels` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `GET /api/deliveries` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `GET /api/webpush` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `POST /api/channels` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `POST /api/channels/{cid}/test` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `POST /api/deliveries/{did}/retry` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `POST /api/native-push/test` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `POST /api/webpush/test` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `POST /api/webpush/unsubscribe` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `PUT /api/webpush/subscription` | channel_routes | 默认 | 登录 | 保留 Python，推送凭据、订阅与外部投递 |
| `DELETE /api/notices/read` | event_routes | 默认 | 登录 | 保留 Python，通知写入或进程内 SSE |
| `GET /api/events` | event_routes | 默认 | 登录 | 保留 Python，通知写入或进程内 SSE |
| `GET /api/notices` | event_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `POST /api/notices/read` | event_routes | 默认 | 登录 | 保留 Python，通知写入或进程内 SSE |
| `POST /api/notices/{notice_id}/read` | event_routes | 默认 | 登录 | 保留 Python，通知写入或进程内 SSE |
| `DELETE /api/imports/{iid}` | import_routes | 默认 | 登录 | 保留 Python，导入库与消息访问控制 |
| `GET /api/imports` | import_routes | 默认 | 登录 | 保留 Python，导入库与消息访问控制 |
| `GET /api/imports/{iid}/messages` | import_routes | 默认 | 登录 | 保留 Python，导入库与消息访问控制 |
| `POST /api/imports` | import_routes | 默认 | 登录 | 保留 Python，导入库与消息访问控制 |
| `POST /api/imports/preview` | import_routes | 默认 | 登录 | 保留 Python，导入库与消息访问控制 |
| `DELETE /api/comments/{cid}` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/records/{rid}/answer` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/records/{rid}/check` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/records/{rid}/comments` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/records/{rid}/like` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/records/{rid}/pin` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/records/{rid}/recall` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `POST /api/typing` | interaction_routes | 默认 | 登录 | 保留 Python，互动写入与实时通知 |
| `DELETE /api/drama-sources/{sid}` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /` | main | 默认 | 无会话依赖 | 保留 Python，前端外壳 |
| `GET /api/admin/proxy-status` | main | 默认 | 登录 | 保留 Python，额外要求管理员及 HTTPS |
| `GET /api/drama-check/{sid}/{provider}` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/drama-cover` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/drama-part` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/drama-sources` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/drama-sources/diagnostics` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/dramas/{sid}/{provider}` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/dramas/{sid}/{provider}/{item_id}` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/dramas/{sid}/{provider}/{item_id}/playback/{episode}` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/dramas/{sid}/{provider}/{item_id}/stream/{episode}` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `GET /api/pose-ai/config` | main | 默认 | 登录 | 保留 Python，AI 配置、凭据或历史 |
| `GET /api/pose-ai/history` | main | 默认 | 登录 | 保留 Python，AI 配置、凭据或历史 |
| `GET /api/routes` | main | 默认 | 无会话依赖 | 保留 Python，线路发现 |
| `GET /api/status` | main | 默认 | 无会话依赖 | 保留 Python，维护状态和构建信息 |
| `GET /api/watch` | main | 默认 | 登录 | 保留 Python，一起看进程状态及图像代理 |
| `GET /api/watch/image` | main | 默认 | 登录 | 保留 Python，一起看进程状态及图像代理 |
| `GET /apk/download` | main | 默认 | 无会话依赖 | 保留 Python，安装包及重定向 |
| `GET /health` | main | 默认 | 无会话依赖 | 保留 Python，原客户端健康响应，与 Go 探针分开 |
| `GET /manifest.webmanifest` | main | 默认 | 无会话依赖 | 保留 Python，Web 清单 |
| `POST /api/asr` | main | 默认 | 登录 | 保留 Python，语音识别模型与媒体 |
| `POST /api/drama-sources` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `POST /api/proxy` | main | 默认 | 登录 | 保留 Python，外部代理与目标校验 |
| `PUT /api/drama-sources/enabled` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `PUT /api/drama-sources/proxy` | main | 默认 | 登录 | 保留 Python，外部剧集源、代理及播放 |
| `PUT /api/pose-ai/config` | main | 默认 | 登录 | 保留 Python，AI 配置、凭据或历史 |
| `PUT /api/pose-ai/history` | main | 默认 | 登录 | 保留 Python，AI 配置、凭据或历史 |
| `PUT /api/watch` | main | 默认 | 登录 | 保留 Python，一起看进程状态及图像代理 |
| `GET /media/{mid}` | media_routes | 默认 | 登录 | 保留 Python，媒体权限、分片、文件和 Range |
| `POST /api/media` | media_routes | 默认 | 登录 | 保留 Python，媒体权限、分片、文件和 Range |
| `POST /api/media/chunk` | media_routes | 默认 | 登录 | 保留 Python，媒体权限、分片、文件和 Range |
| `POST /api/media/chunk/status` | media_routes | 默认 | 登录 | 保留 Python，媒体权限、分片、文件和 Range |
| `POST /api/storage/clear-partials` | media_routes | 默认 | 登录 | 保留 Python，媒体权限、分片、文件和 Range |
| `MOUNT /assets` | mount | 图库目录存在 | 静态挂载 | 保留 Python，静态目录与前端资源 |
| `MOUNT /data` | mount | 图库目录存在 | 静态挂载 | 保留 Python，静态目录与前端资源 |
| `MOUNT /img` | mount | 图库目录存在 | 静态挂载 | 保留 Python，静态目录与前端资源 |
| `MOUNT /pose-gallery` | mount | 图库目录存在 | 静态挂载 | 保留 Python，静态目录与前端资源 |
| `MOUNT /static` | mount | 默认 | 静态挂载 | 保留 Python，静态目录与前端资源 |
| `MOUNT /thumbs` | mount | 图库目录存在 | 静态挂载 | 保留 Python，静态目录与前端资源 |
| `GET /api/music/login/status` | music_login | 默认 | 登录 | 保留 Python，第三方音乐登录凭据 |
| `POST /api/music/login` | music_login | 默认 | 登录 | 保留 Python，第三方音乐登录凭据 |
| `GET /api/music/check` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `GET /api/music/config` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `GET /api/music/library/{rid}` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `GET /api/music/lyrics` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `GET /api/music/search` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `GET /api/music/stream` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `POST /api/music/audition` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `POST /api/music/import` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `POST /api/music/library/{rid}/replace` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `POST /api/music/test` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `PUT /api/music/config` | music_routes | 默认 | 登录 | 保留 Python，音乐服务、文件或外部调用 |
| `GET /api/calendar` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/dashboard` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/memories` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/memories/annual` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/memories/stories` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/on-this-day` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/weekly` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/yearbook` | overview_routes | 默认 | 登录 | 保留 Python，聚合统计、历法与缓存 |
| `GET /api/peer/collector-state` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/events` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/home` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/places` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/policy-audit` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/settings` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/state-daily` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/status` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/track` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `GET /api/peer/usage-daily` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `POST /api/peer/events` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `POST /api/peer/location` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `POST /api/peer/sos` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `PUT /api/peer/collector-state` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `PUT /api/peer/home` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `PUT /api/peer/places` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `PUT /api/peer/settings` | peer_routes | 默认 | 登录 | 保留 Python，定位、设备数据与隐私策略 |
| `DELETE /api/records/{rid}` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `DELETE /api/trips/{rid}/revisions/{revision}` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `GET /api/records` | record_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `GET /api/records/{rid}` | record_routes | 默认 | 登录 | Go 已实现并双端验证 |
| `POST /api/ledger/auto` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `POST /api/ledger/parse` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `POST /api/personal-wishes` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `POST /api/personal-wishes/{rid}/unlock` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `POST /api/records` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `POST /api/records/{rid}/purge` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `POST /api/records/{rid}/restore` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `PUT /api/records/{rid}` | record_routes | 默认 | 登录 | 保留 Python，记录写入、账本解析或私密解锁 |
| `GET /api/peer/report-presets` | report_routes | 默认 | 登录 | 保留 Python，报备、确认与预设 |
| `POST /api/peer/events/{event_id}/ack` | report_routes | 默认 | 登录 | 保留 Python，报备、确认与预设 |
| `POST /api/peer/report` | report_routes | 默认 | 登录 | 保留 Python，报备、确认与预设 |
| `POST /api/peer/usage-snapshot` | report_routes | 默认 | 登录 | 保留 Python，报备、确认与预设 |
| `PUT /api/peer/report-presets` | report_routes | 默认 | 登录 | 保留 Python，报备、确认与预设 |
| `GET /api/bubbles` | space_routes | 默认 | 登录 | 保留 Python，空间设置或气泡资源 |
| `GET /api/bubbles/{pack}/{name}` | space_routes | 默认 | 登录 | 保留 Python，空间设置或气泡资源 |
| `PUT /api/profile` | space_routes | 默认 | 登录 | 保留 Python，空间设置或气泡资源 |
| `PUT /api/space` | space_routes | 默认 | 登录 | 保留 Python，空间设置或气泡资源 |
| `POST /api/trips/places` | trip_routes | 默认 | 登录 | 保留 Python，地图与行程外部服务 |
| `POST /api/trips/plan` | trip_routes | 默认 | 登录 | 保留 Python，地图与行程外部服务 |
| `POST /api/trips/road` | trip_routes | 默认 | 登录 | 保留 Python，地图与行程外部服务 |
| `POST /api/trips/weather` | trip_routes | 默认 | 登录 | 保留 Python，地图与行程外部服务 |
| `DELETE /api/watch/hpp/subscriptions/{sub_id}` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/catalog` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/{plugin_id}/categories` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/{plugin_id}/detail` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/{plugin_id}/home` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/{plugin_id}/list` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/{plugin_id}/playback` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/hpp/{plugin_id}/search` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/part` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/proxy` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/search` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/sources` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `GET /api/watch/stream` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `POST /api/watch/hpp/subscriptions` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `POST /api/watch/hpp/sync` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `POST /api/watch/proxy/test` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `PUT /api/watch/hpp/plugins/{plugin_id}` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
| `PUT /api/watch/proxy` | watch_server | HPP 开启 | 登录 | 保留 Python，可选 HPP 插件和流媒体代理 |
