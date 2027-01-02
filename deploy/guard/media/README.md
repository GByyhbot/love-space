# 业务错误旁路监控（待审批）

仅用于诊断，不修改 ls8 基线或自动执行回退。上线前在同构环境对实际 nginx -T 输出核对以下步骤。

1. 在 http 中加载 observe.inc，给 /audit 提供可写、限额、轮转的日志目录。若 server 或 location 重定义 access_log，须在实际记录层级并列加入该 access_log 行，保留原日志，逐入口检查有且只有一条记录。
2. 与现有 proxy_set_header 同层加载 trace.inc。当前五个 server 均通过 targets.inc 在 server 层设置请求头，可在该文件的命名 location 外加入一次 include。不要只在子 location 添加单个请求头，否则上级认证头不会继承。若将来子 location 自定义头，须在该层同步设置完整请求头，保留全部原有请求头规则，避免遮蔽父级继承。用 Nginx 生成的请求 ID 覆盖客户端同名头。使用 ID 关联 Go 日志，结合 header_seconds 检查是否收到上游响应头。仅靠 upstream_status 无法判定 502 来源。
3. 由外部监控每分钟运行 python3 check.py /audit/business.jsonl。读取当前文件末尾最多 8 MiB 中最近 300 秒的数据，截断且无法覆盖窗口时按未知处理，0 正常，1 有 5xx，2 无有效流量或数据异常。非零需通知值班人员，低流量时结合现有心跳判断。轮转需保留最近五分钟数据供检查，限制输入文件大小，另监控调度器停更。此目录不包含生产定时器或通知凭据。
4. 用断网容器将本目录只读挂到 /probe，/audit 使用 tmpfs，执行 sh /probe/smoke.sh。测试包含客户端伪造请求头、上游返回 502、连接失败和敏感查询参数。仅新增旁路日志做字段白名单，原有日志仍按现有隐私策略管理。
