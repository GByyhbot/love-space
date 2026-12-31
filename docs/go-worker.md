# 原生 Go Worker 迁移与回退

Go 服务读取 RUN_WORKER。仅允许同一 DATA_DIR 有一个后台任务所有者。媒体处理和音乐扫描要求 ffmpeg、ffprobe。后台任务不调用 Python。在线 ASR 的既有独立脚本仍需其运行时，不能据此删掉整个服务镜像中的 Python。

## 本地复现

使用独立合成库，禁用外部推送，不加载生产环境文件。仓库根目录下按以下顺序运行。测试驱动和旧服务使用 Python。

```sh
(cd backend-go && go mod verify && go vet ./... && LOVE_TEST_SLOW_MEDIA=1 go test -count=1 ./...)
(cd backend-go && LOVE_TEST_SOAK=30m go test -count=1 -timeout=33m -run '^TestIndependentLongSSE$' ./internal/httpapi)
(cd backend-go && CGO_ENABLED=0 go build -o /tmp/worker ./cmd/server)
python -m pytest -q -rs
python -m tests.go_parity.worker_native /tmp/worker
python -m tests.go_parity.worker_failover /tmp/worker
python -m tests.go_parity.worker_media /tmp/worker
```

Linux 上在隔离目录构建 cmd/worker-guard，设置 TEST_LEGACY_GUARD 为该程序绝对路径，重复 worker_native 并追加 --large。大文件模式需要磁盘工作区。旧版镜像包含 /srv/app、/usr/local/bin/python3 与 /usr/bin/ffmpeg 时，用 sh tests/go_parity/worker_no_python.sh "$LOCAL_IMAGE" /tmp/worker 验证遮蔽 Python 后的 Go 进程。只用可信本地镜像。测试脚本使用临时 Docker 卷，结束后删除该卷。

## 上线门槛

1. 核实候选摘要、旧镜像、路由、卷及恢复点。先在隔离副本验证密钥、备份解密、数据库完整性、媒体恢复和副本目录标记。不得用生产数据库运行演练。
2. 以部署 UID 在同类型卷的独立临时目录验证 flock 跨容器互斥、fallocate、mmap、同步与原子重命名。核算媒体和库文件总量的四倍再加 60 MiB，并为副本和并发写入另留余量。Windows 锁测试不能代替 Linux 验证。
3. 关闭旧 Worker 的自动拉起途径。旧版本自身不认新锁，必须先停旧任务并确认所有进程退出，或先经 worker-guard 包装旧版启动并实测双方争锁。保留旧 HTTP 服务时须确认 RUN_WORKER=false 生效，心跳不再推进。两个进程都要挂载同一真实锁文件，禁止删除锁文件解锁。
4. 验证现网守卫的健康探针、默认上游和故障回退均有可用替代，模拟摘流、故障回退、重载及重启。未确认之前不得停用 Python 容器。
5. 放行后只启一个 Go Worker，验证至少两轮维护时间及各步骤成功时间推进、队列无重复、实收通知、首份自动备份可恢复且副本一致。心跳单独不能证明每一步成功。
6. 锁异常、维护停滞、清理越界、投递重复、归档或入口失败即停止迁移。保留写入数据，先停 Go Worker 并确认退出和锁释放，再恢复旧服务及单个旧 Worker。核对原会话、新写记录、队列、心跳及备份锚点。禁止用旧数据库直接覆盖切换后的数据。

手工中断可能留下发送结果未知的消息，需核对实际收件再重发。外部渠道不能保证恰好一次投递。
