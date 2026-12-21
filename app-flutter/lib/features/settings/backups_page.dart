/// 「数据管理与通知渠道」章 · 段 C · 2.2.7 / VC227：完整备份与存储占用页。
///
/// 结构逐项对齐 Web `app.js:1500` `backupsPage()`：
/// heading「让回忆，有一个安心的家」/「完整备份、迁移和恢复。」→「立即备份」
/// 按钮（`_busy` 期间禁用 + 「备份中…」）→ 存储占用卡（三格 + 三类媒体条
/// + meta 行）→ hint 逐字 → 备份列表卡（名称/加密标记/时间/大小/下载）。
///
/// 🔴 D5：恢复**只放说明文案，不放按钮、不做假入口**（后端无 HTTP 恢复
/// 端点）；页面里没有任何 restore 请求、没有「恢复」可点控件。
///
/// 🔴 数字纪律：存储卡所有数字**只呈现服务端下发值**（`backups_api.dart`
/// `StorageUsage.fromJson`），不估算/不补算；POST 成功后重拉列表确认新
/// 备份出现（同时重拉 storage 反映服务端下发的新占用）。
///
/// 错误通道：GET 4xx 原文页面内呈现；POST 503/403、下载 4xx 原文走顶部
/// error 通知，均不假成功、不刷列表。
library;

import '../shell/glass_page_scaffold.dart';
import '../../core/ui/apple_ui.dart' show ApplePageBackground;
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/timeline/timeline_data.dart' show timelineDateLabel;
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import 'backups_api.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/glass_dialog.dart';

class BackupsPage extends ConsumerStatefulWidget {
  const BackupsPage({super.key});

  @override
  ConsumerState<BackupsPage> createState() => _BackupsPageState();
}

class _BackupsPageState extends ConsumerState<BackupsPage> {
  StorageUsage? _storage;
  List<BackupItem>? _backups;
  bool _loading = true;
  String? _error;
  bool _busy = false;
  String? _downloading;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<Dio> _dio() => ref.read(api.dioProvider.future);

  /// 重拉 storage + backups（初始加载 / 下拉刷新 / POST 成功后）。
  /// 任一 GET 4xx → `_error` 呈现服务端 detail **原文**，不呈现假数据。
  Future<void> _load() async {
    final dio = await _dio();
    final (storage, sErr) = await fetchStorage(dio);
    final (backups, bErr) = await fetchBackups(dio);
    if (!mounted) return;
    setState(() {
      _loading = false;
      final err = sErr ?? bErr;
      if (err != null) {
        _error = err;
      } else {
        _error = null;
        _storage = storage;
        _backups = backups;
      }
    });
  }

  /// 「立即备份」：`_busy` 防重入；POST 503/403 原文 error 通知、不刷列表；
  /// 成功 → 重拉列表（+storage）确认新备份出现，success 通知。
  Future<void> _createBackup() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final (name, err) = await createBackup(await _dio());
      if (!mounted) return;
      if (err != null) {
        ref
            .read(chatToastProvider.notifier)
            .show(err, tone: ChatToastTone.error);
        return;
      }
      // 成功：重拉列表确认新备份出现（storage 一并重拉，只呈现服务端下发值）
      await _load();
      if (!mounted) return;
      final current = _backups?.where((b) => b.name == name).firstOrNull;
      if (_error != null || current == null) {
        ref.read(chatToastProvider.notifier).show(
          '暂未确认新备份，请刷新列表核对',
          tone: ChatToastTone.error,
        );
        return;
      }
      final pending = current.replica == 'pending';
      ref.read(chatToastProvider.notifier).show(
        pending ? '本地已验证，副本待重试' : '备份已创建：${name ?? ''}',
        tone: pending ? ChatToastTone.error : ChatToastTone.success,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 单份备份下载：复用段 B 落盘范式（`downloadBackup`）；下载中防连点；
  /// 成功/失败都走顶部通知（同款「已保存到本地：downloads/<文件名>」）。
  Future<void> _download(BackupItem item) async {
    if (_downloading != null) return;
    setState(() => _downloading = item.name);
    try {
      final (saved, err) = await downloadBackup(await _dio(), item.name);
      if (!mounted) return;
      if (err != null) {
        ref
            .read(chatToastProvider.notifier)
            .show(err, tone: ChatToastTone.error);
        return;
      }
      ref.read(chatToastProvider.notifier).show(
            '已保存到本地：downloads/${saved!.filename}',
            tone: ChatToastTone.success,
          );
    } finally {
      if (mounted) setState(() => _downloading = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        // automaticallyImplyLeading 不关 → AppBar 自动返回 + 系统手势可回
        title: backupsPageTitle,
        body: RefreshIndicator(
          onRefresh: _load,
          edgeOffset: glassPageTopInset(context),
          child: _body(context),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    final topInset = glassPageTopInset(context);
    if (_loading) {
      return ListView(
        padding: EdgeInsets.only(top: topInset),
        children: const <Widget>[
          SizedBox(height: 160),
          Center(child: CircularProgressIndicator()),
        ],
      );
    }
    if (_error != null) {
      return ListView(
        padding: EdgeInsets.only(top: topInset),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(Spacing.xxl),
            child: Text(
              _error!,
              key: const Key('backups-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      );
    }
    final s = _storage!;
    final items = _backups ?? const <BackupItem>[];
    final theme = Theme.of(context);
    return ListView(
      padding: EdgeInsets.fromLTRB(16, topInset + 16, 16, 16),
      children: <Widget>[
        Text(backupsHeading, style: theme.textTheme.headlineSmall),
        const SizedBox(height: 4),
        Text(backupsSubtitle, style: theme.textTheme.bodyMedium),
        const SizedBox(height: 14),
        FilledButton.icon(
          key: const Key('backups-now'),
          onPressed: _busy ? null : _createBackup,
          icon: const Icon(Icons.backup_outlined, size: 20),
          label: Text(_busy ? backupBusyLabel : backupNowLabel),
        ),
        const SizedBox(height: 16),
        _storageCard(context, s),
        const SizedBox(height: 12),
        Text(
          backupsHint,
          key: const Key('backups-hint'),
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
        _backupsCard(context, items),
      ],
    );
  }

  bool _cleaning = false;

  Future<void> _clearPartials(StorageUsage usage) async {
    if (_cleaning) return;
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: const Text('清理未完成的上传？'),
        content: Text('将清理两人超过 1 小时没有进度的上传分片，预计释放 ${formatStorageSize(usage.reclaimable)}。这些文件需要重新上传。已保存的照片、视频和备份不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认清理')),
        ],
      ),
    );
    if (!mounted || ok != true || _cleaning) return;
    setState(() => _cleaning = true);
    try {
      final dio = await _dio();
      final data = api.readPayload<Map>(await dio.post('/api/storage/clear-partials'));
      final removed = data['removed'] as num;
      if (!mounted) return;
      ref.read(chatToastProvider.notifier).show(
        '已释放 ${formatStorageSize(removed)}', tone: ChatToastTone.success,
      );
      await _load();
    } catch (_) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show('清理结果未确认，请刷新查看', tone: ChatToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _cleaning = false);
    }
  }

  Widget _storageCard(BuildContext context, StorageUsage s) {
    final theme = Theme.of(context);
    final kinds = <String, num>{
      'image': s.imageBytes,
      'video': s.videoBytes,
      'audio': s.audioBytes,
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.cardPad),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('存储占用', style: theme.textTheme.titleMedium),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                _stat(context, 'backups-stat-used', '已使用',
                    formatStorageSize(s.total)),
                _stat(context, 'backups-stat-free', '可用空间',
                    formatStorageSize(s.diskFree)),
                _stat(context, 'backups-stat-pct', '磁盘占用率',
                    '${storageUsedPercent(s.diskFree, s.diskTotal)}%'),
              ],
            ),
            const SizedBox(height: 16),
            for (final entry in kinds.entries)
              _mediaBar(
                context,
                entry.key,
                mediaKindLabels[entry.key]!,
                entry.value,
                s.mediaTotal,
              ),
            const SizedBox(height: 10),
            Text(
              storageMetaLine(s),
              key: const Key('backups-meta'),
              style: theme.textTheme.bodySmall,
            ),
            if (s.albumBytes != null || s.partialBytes != null) ...[
              const Divider(height: 24),
              if (s.albumBytes != null)
                Text('相册分区  ${formatStorageSize(s.albumBytes!)}'),
              if (s.partialBytes != null)
                Text('未完成上传  ${formatStorageSize(s.partialBytes!)}'),
              if (s.reclaimable > 0)
                TextButton.icon(
                  key: const Key('clear-stale-uploads'),
                  onPressed: _cleaning ? null : () => _clearPartials(s),
                  icon: const Icon(Icons.cleaning_services_outlined),
                  label: Text('清理闲置分片 · ${formatStorageSize(s.reclaimable)}'),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _stat(
    BuildContext context,
    String key,
    String label,
    String value,
  ) {
    final theme = Theme.of(context);
    return Expanded(
      child: Column(
        key: Key(key),
        children: <Widget>[
          Text(value,
              style: theme.textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(label, style: theme.textTheme.labelSmall),
        ],
      ),
    );
  }

  Widget _mediaBar(
    BuildContext context,
    String key,
    String label,
    num value,
    num mediaTotal,
  ) {
    final pct = mediaKindPercent(value, mediaTotal);
    return Padding(
      key: Key('backups-media-$key'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: <Widget>[
          SizedBox(width: 40, child: Text(label)),
          Expanded(
            child: LinearProgressIndicator(
              value: pct / 100,
              minHeight: 8,
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 76,
            child: Text(
              formatStorageSize(value),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }

  Widget _backupsCard(BuildContext context, List<BackupItem> items) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: items.isEmpty
            ? Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  children: <Widget>[
                    Text(backupsEmptyTitle, style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(backupsEmptySubtitle,
                        style: theme.textTheme.bodySmall),
                  ],
                ),
              )
            : Column(
                children: <Widget>[
                  for (final b in items) _backupTile(context, b),
                ],
              ),
      ),
    );
  }

  Widget _backupTile(BuildContext context, BackupItem b) {
    final downloading = _downloading == b.name;
    return ListTile(
      key: Key('backups-item-${b.name}'),
      title: Row(
        children: <Widget>[
          Flexible(child: Text(b.name)),
          if (b.encrypted)
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Text(
                '🔒 已加密',
                key: Key('backups-encrypted-${b.name}'),
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${timelineDateLabel(b.created)} · ${formatBackupSize(b.size)}'),
          Text(
            b.healthLabel,
            style: b.replica == 'pending'
                ? TextStyle(color: Theme.of(context).colorScheme.error)
                : null,
          ),
        ],
      ),
      trailing: TextButton(
        key: Key('backups-download-${b.name}'),
        onPressed: _downloading != null ? null : () => _download(b),
        child: Text(downloading ? '下载中…' : '下载'),
      ),
    );
  }
}
