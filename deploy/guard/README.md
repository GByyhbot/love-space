# 3.5.1 升级交接

基线为 3.5.0（ce83602）。仅在分支 CI 通过后由 WorkBuddy 合并、先发 app-v3.5.1，再发 v3.5.1 镜像。部署前保留现网镜像摘要、三库快照、.env、护栏配置与 Compose，单独保管原备份口令。请勿将凭据、渲染后的完整配置或解密文件写入 Git 或日志。

## 升级现有 NAS

保留现网 love-guard、网络和端口配置，只更新应用镜像及需要的新增环境变量。仓库根 Compose 单独启动会恢复后端端口映射。不要用它覆盖现网。无数据库结构迁移。回退时恢复本次升级前的 3.5.0 镜像和配套配置，保留数据与备份，复查端口和四线。旧版副本逻辑会自动建目录，回退前先确认副本挂载有效。

1. 预留临时空间，约为媒体的三倍、数据库的四倍再加 60 MiB。演练会增加磁盘读写和备份耗时，请避开上传高峰。
2. 手动创建新备份。列表应显示恢复验证通过，旧包缺记录时应显示暂无记录。首次部署后旧包不会自动补传。用下面的命令把文件名替换为真实加密包名，检查退出码为 0 和 verified 为 true。命令只做演练，不改列表记录。容器从环境读取原备份口令。

   ```sh
   docker exec love-space python -m app.manage verify-backup /data/backups/backup-YYYYMMDD-HHMMSS-xxxxxx.zip.enc
   ```
3. 在隔离环境测试故障告警与补传。手动和自动备份时间分开，副本失败不使本地验证失效。每轮最多重试一个到期副本，失败间隔一小时，同类提醒按 UTC 日去重。保留七份，超期未传会提醒。核对手机通知和两台设备的备份列表。列表表示生成时验证结果，不监控后续远端删除。
4. 验证实际入口、双机登录写入、附件及 SSE、旅行 AI、服务器插件。失败先保留现场，勿用演练目录覆盖线上数据。

## 选配异地副本

默认关闭。需另备独立异地存储及可靠挂载，限制写权限和挂载超时。使用专用目录，避免混放其他实例同名归档。提前在远端根目录建立 .love-backup-target 普通文件，写入与 BACKUP_EXTRA_MARKER 一致的短标识。目录须允许容器用户写入、改权限、改时间、同步和原子替换。仅配置变量不会创建异地存储。未提供标识时兼容已有挂载，但无法识别掉线后残留的空目录。

将以下片段合入现网 love 服务，保留其原有挂载和环境。宿主路径须替换为真正的挂载点。

```yaml
services:
  love:
    volumes:
      - type: bind
        source: /mnt/offsite/love
        target: /replica
        bind:
          create_host_path: false
    environment:
      BACKUP_EXTRA_DIR: /replica
      BACKUP_EXTRA_MARKER: ${BACKUP_EXTRA_MARKER:?}
```

验证新包和副本摘要相同，再用 verify-backup 对 /replica 下的文件做一次恢复演练。保留一份离线或不可变副本，防止在线副本同步丢失。不要将密钥与副本放在一起。

## 护栏重建参考

模板根据 3.5.0 部署回执整理，未导出现网文件。仅作重建参考。假设两个网段的 .2 是后端、.3 是护栏，网段不得冲突。先核实 GUARD_LUCKY_PEER、GUARD_CF_PEER、GUARD_ECS_PEER 为护栏实际看到的独占受控 IPv4 来源，节点小宝假定来自 NAS 自身。若共享网关也转发不可信流量，先隔离回源。节点小宝仅归一化已知回源 Origin，无法还原隧道已改写的原始值。保留应用来源校验和自定义请求头检查。

指定已验证、支持 envsubst 的官方 Nginx 镜像摘要 GUARD_IMAGE，分别设置 GUARD_LUCKY_TOKEN、GUARD_IEPOSE_TOKEN、GUARD_ECS_TOKEN、GUARD_CF_TOKEN，使用四个独立随机的 43 至 128 位 URL 安全字符。限制配置和容器访问权限。需要支持 !reset 的 Compose。先离线校验，禁止打印完整配置。

```sh
docker compose -f docker-compose.yml -f deploy/guard/compose.guard.yml config --quiet
docker exec love-space python -m app.proxy_check
```

第二条仅检查当前运行实例。确认后端无宿主端口，护栏只绑定 127.0.0.1 和 192.168.31.95 的 1314。核对四线 proxy-status 均为 credential、https、10.99.0.3 且域名端口正确，家庭 Wi-Fi 直连走 10.98.0.3 且无 HSTS。检查错误 Origin 被拒绝，内网来源不能靠公共 Host 获取线路凭据。
