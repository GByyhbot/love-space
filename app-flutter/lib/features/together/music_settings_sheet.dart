/// 在线音乐设置底部弹窗：配置网易云/开源曲库来源、自建 API 地址、网易云 Cookie、音质、自动下载入库开关与连通性测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart' show filledFieldDecoration;

Future<void> showMusicSettingsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
    ),
    builder: (_) => const _MusicSettingsSheet(),
  );
}

class _MusicSettingsSheet extends ConsumerStatefulWidget {
  const _MusicSettingsSheet();

  @override
  ConsumerState<_MusicSettingsSheet> createState() =>
      _MusicSettingsSheetState();
}

class _MusicSettingsSheetState extends ConsumerState<_MusicSettingsSheet> {
  String _provider = 'netease';
  String _quality = 'standard';
  bool _autoDownload = true;
  bool _hasCookie = false;
  bool _clearCookie = false;
  bool _serverManaged = false;
  bool _loading = true;
  bool _saving = false;
  bool _testing = false;
  String? _testResult;
  bool _testOk = false;

  final _apiBaseCtrl = TextEditingController();
  final _cookieCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  @override
  void dispose() {
    _apiBaseCtrl.dispose();
    _cookieCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/music/config');
      if (!mounted) return;
      if (r.data is Map) {
        final d = r.data as Map;
        setState(() {
          _provider = (d['provider'] ?? 'netease').toString();
          _quality = (d['quality'] ?? 'standard').toString();
          _autoDownload = d['auto_download'] != false;
          _hasCookie = d['has_cookie'] == true;
          _serverManaged = d['server_managed'] == true;
          _apiBaseCtrl.text = (d['api_base'] ?? '').toString();
          _loading = false;
        });
        return;
      }
    } catch (_) {}
    if (mounted) setState(() => _loading = false);
  }

  Future<bool> _save({bool showToast = true}) async {
    if (_saving) return false;
    setState(() => _saving = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.put('/api/music/config', data: {
        'provider': _provider,
        'api_base': _apiBaseCtrl.text.trim(),
        if (_cookieCtrl.text.trim().isNotEmpty)
          'netease_cookie': _cookieCtrl.text.trim(),
        'clear_cookie': _clearCookie,
        'quality': _quality,
        'auto_download': _autoDownload,
      });
      final err = api.writeResponseError(r);
      if (!mounted) return false;
      setState(() => _saving = false);
      if (err != null) {
        ref
            .read(chatToastProvider.notifier)
            .show('保存失败：$err', tone: ChatToastTone.error);
        return false;
      }
      if (r.data is Map) {
        setState(() {
          _hasCookie = (r.data as Map)['has_cookie'] == true;
          _clearCookie = false;
          _cookieCtrl.clear();
        });
      }
      if (showToast) {
        ref
            .read(chatToastProvider.notifier)
            .show('音乐设置已保存', tone: ChatToastTone.success);
      }
      return true;
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ref
            .read(chatToastProvider.notifier)
            .show('保存失败：${api.errorDetail(e)}', tone: ChatToastTone.error);
      }
      return false;
    }
  }

  Future<void> _test() async {
    if (_testing) return;
    final saved = await _save(showToast: false);
    if (!saved || !mounted) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.post('/api/music/test');
      if (!mounted) return;
      final d = r.data is Map ? (r.data as Map) : const {};
      final ok = d['ok'] == true;
      setState(() {
        _testing = false;
        _testOk = ok;
        _testResult = ok
            ? '连接成功（${d['provider']}）· 示例曲目：${d['sample_title']}'
            : '连接失败：${d['error'] ?? '请检查网络或自建接口地址'}';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _testing = false;
          _testOk = false;
          _testResult = '测试失败：${api.errorDetail(e)}';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 12,
        bottom: MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 38,
                height: 4.5,
                margin: const EdgeInsets.only(bottom: 10),
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.22),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
            Row(children: [
              Expanded(
                child: Text(
                  '在线音乐设置',
                  style: theme.textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              AppleSheetCloseButton(
                onPressed: () => Navigator.of(context).pop(),
              ),
            ]),
            const SizedBox(height: 6),
            Text(
              '默认直连网易云与开源曲库，无需额外配置即可使用；也可接入自建 NeteaseCloudMusicApi / Meting-API 并填写 Cookie 解锁完整高音质。',
              style: theme.textTheme.bodySmall?.copyWith(color: cs.outline),
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator()),
              )
            else ...[
              Text('曲库来源', style: theme.textTheme.labelSmall),
              const SizedBox(height: 6),
              SegmentedButton<String>(
                key: const Key('music-provider-switch'),
                segments: const [
                  ButtonSegment(value: 'netease', label: Text('网易云')),
                  ButtonSegment(value: 'gdstudio', label: Text('开源聚合')),
                  ButtonSegment(value: 'meting', label: Text('Meting')),
                  ButtonSegment(value: 'itunes', label: Text('Apple')),
                ],
                selected: {_provider},
                onSelectionChanged: (s) => setState(() => _provider = s.first),
              ),
              const SizedBox(height: 12),
              Card(
                margin: EdgeInsets.zero,
                child: SwitchListTile(
                  key: const Key('music-auto-download-switch'),
                  title: const Text('使用后自动下载到音乐库'),
                  subtitle: const Text('搜歌入单、聊天发歌、动态配乐时自动去重下载保存本地音频'),
                  value: _autoDownload,
                  onChanged: (v) => setState(() => _autoDownload = v),
                ),
              ),
              const SizedBox(height: 12),
              Text('音质档位', style: theme.textTheme.labelSmall),
              const SizedBox(height: 6),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'standard', label: Text('标准')),
                  ButtonSegment(value: 'higher', label: Text('较高')),
                  ButtonSegment(value: 'exhigh', label: Text('极高')),
                  ButtonSegment(value: 'lossless', label: Text('无损')),
                ],
                selected: {_quality},
                onSelectionChanged: (s) => setState(() => _quality = s.first),
              ),
              const SizedBox(height: 12),
              Text(
                _serverManaged
                    ? '自定义音乐 API 地址（已自动使用服务器内置代理）'
                    : '自建开源音乐 API 地址（可选）',
                style: theme.textTheme.labelSmall,
              ),
              const SizedBox(height: 6),
              TextField(
                key: const Key('music-api-base-input'),
                controller: _apiBaseCtrl,
                decoration: filledFieldDecoration(
                  hint: _serverManaged
                      ? '服务器已连接内网开源音乐服务，留空即可外网直连'
                      : '留空使用内置接口；如 http://netease-api:3000',
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: Text(
                    _hasCookie && !_clearCookie
                        ? '网易云 Cookie（已配置，留空保持不变）'
                        : '网易云 Cookie（可选，用于 VIP 完整版）',
                    style: theme.textTheme.labelSmall,
                  ),
                ),
                if (_hasCookie && !_clearCookie)
                  TextButton(
                    onPressed: () => setState(() => _clearCookie = true),
                    child: const Text('清除'),
                  ),
              ]),
              const SizedBox(height: 4),
              TextField(
                controller: _cookieCtrl,
                obscureText: true,
                decoration: filledFieldDecoration(
                  hint: 'MUSIC_U=...（可选）',
                ),
              ),
              if (_testResult != null) ...[
                const SizedBox(height: 10),
                Text(
                  _testResult!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _testOk ? cs.primary : cs.error,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(children: [
                OutlinedButton(
                  onPressed: (_saving || _testing) ? null : _test,
                  child: Text(_testing ? '测试中…' : '测试连接'),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    key: const Key('music-settings-save-btn'),
                    onPressed: (_saving || _testing)
                        ? null
                        : () async {
                            final ok = await _save();
                            if (ok && context.mounted) {
                              Navigator.of(context).pop();
                            }
                          },
                    child: Text(_saving ? '保存中…' : '保存设置'),
                  ),
                ),
              ]),
            ],
          ],
        ),
      ),
    );
  }
}
