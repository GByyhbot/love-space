/// 在线音乐设置底部弹窗：配置网易云/开源曲库来源、自建 API 地址、网易云 Cookie、音质、自动下载入库开关与连通性测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/ui/apple_ui.dart';
import '../../core/ui/selection_sheet.dart';
import 'music_login_sheet.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart' show filledFieldDecoration;

const musicSources = {
  'kugou': '酷狗',
  'kuwo': '酷我',
  'lx': '酷狗＋酷我',
  'netease': '网易云',
  'gdstudio': 'GDStudio',
  'meting': 'Meting',
  'itunes': 'Apple',
};

Future<void> showMusicSettingsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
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
  String _script = '';
  Map<String, String> _scripts = {};
  Map _methods = {};
  String _quality = 'standard';
  bool _autoDownload = true;
  bool _hasCookie = false;
  bool _clearCookie = false;
  bool _serverManaged = false;
  bool _goMusic = false;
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
          _script = d['lx_script'] ?? '';
          _scripts = Map<String, String>.from(d['lx_scripts'] ?? {});
          _methods = d['login_methods'] ?? {};
          _quality = (d['quality'] ?? 'standard').toString();
          _autoDownload = d['auto_download'] != false;
          _hasCookie = d['has_cookie'] == true;
          _serverManaged = d['server_managed'] == true;
          _goMusic = d['go_music_configured'] == true;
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
        if (_scripts.isNotEmpty) 'lx_script': _script,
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

  Future<void> _login(String platform, bool sms) async {
    final success = await showModalBottomSheet<bool>(
      context: context, isScrollControlled: true, backgroundColor: Colors.transparent,
      builder: (_) => MusicLoginSheet(platform: platform, sms: sms),
    );
    if (!mounted || success != true) return;
    setState(() {
      if (platform == 'netease') {
        _hasCookie = true;
        _clearCookie = false;
        _cookieCtrl.clear();
      }
      _testOk = true;
      _testResult = '${musicSources[platform]}已登录';
    });
    ref.read(chatToastProvider.notifier).show(_testResult!, tone: ChatToastTone.success);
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

    return AppleSheetContainer(
      title: '在线音乐设置',
      subtitle: '保存后应用于音乐、聊天和动态配乐。搜歌时可临时切换曲库。',
      onClose: () => Navigator.of(context).pop(),
      maxHeightFactor: 0.9,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator()),
              )
            else ...[
              Text('曲库来源', style: theme.textTheme.labelSmall),
              const SizedBox(height: 6),
              Wrap(
                key: const Key('music-provider-switch'),
                spacing: 6,
                children: [
                  for (final entry in musicSources.entries)
                    ChoiceChip(
                      label: Text(entry.value),
                      selected: _provider == entry.key,
                      onSelected: (_) => setState(() {
                        _provider = entry.key;
                        _testResult = null;
                      }),
                    ),
                ],
              ),
              if (_scripts.isNotEmpty)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('洛雪解析脚本'),
                  subtitle: Text(_scripts[_script] ?? '关闭 · 使用平台原线路'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    final chosen = await showSelectionSheet<String>(
                      context: context, title: '洛雪解析脚本', selected: _script,
                      options: [
                        const SelectionOption(value: '', label: '关闭 · 使用平台原线路'),
                        for (final e in _scripts.entries)
                          SelectionOption(value: e.key, label: e.value),
                      ],
                    );
                    if (mounted && chosen != null) setState(() => _script = chosen);
                  },
                ),
              if (_script.isNotEmpty)
                const Text('仅对新搜索的酷狗、酷我、网易云歌曲生效。第三方脚本会收到曲目信息，平台登录凭据不会传给脚本。'),
              if (_methods.isNotEmpty) ...[
                const SizedBox(height: 8),
                const Text('平台账号'),
                for (final platform in ['netease', 'kugou'])
                  Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 6, children: [
                    Text(musicSources[platform]!),
                    if ((_methods[platform] as List? ?? []).isEmpty)
                      const Text('需先配置对应登录服务'),
                    for (final method in _methods[platform] as List? ?? [])
                      TextButton(
                        onPressed: () => _login(platform, method == 'sms'),
                        child: Text(method == 'sms' ? '短信登录' : '扫码登录'),
                      ),
                  ]),
                const Text('酷我当前仅支持直接使用曲库。'),
              ],
              if (_script.isEmpty && const {'lx', 'kugou', 'kuwo'}.contains(_provider))
                Text(
                  (_provider == 'lx' ? '同时搜索酷狗和酷我。' : '') +
                      (_goMusic ? '已配置自建 go-music-api，账号在该服务中管理。' : '当前直连平台，部分版本可能需要账号授权。'),
                  style: theme.textTheme.bodySmall,
                ),
              if (_provider == 'gdstudio' || _provider == 'meting')
                Text('该接口使用网易云曲库，搜索结果可能与网易云相同。',
                    style: theme.textTheme.bodySmall),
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
