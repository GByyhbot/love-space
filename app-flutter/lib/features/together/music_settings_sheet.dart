/// 在线音乐设置底部弹窗：配置网易云/开源曲库来源、自建 API 地址、网易云 Cookie、音质、自动下载入库开关与连通性测试。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_media.dart'
    show clearAllSongCache, songCacheSizeBytes;
import '../../core/ui/apple_ui.dart';
import '../../core/ui/selection_sheet.dart';
import 'music_login_sheet.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart' show filledFieldDecoration;

const _validQualities = {'standard', 'higher', 'exhigh', 'lossless'};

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
  String? _loadError;
  bool _saving = false;
  bool _testing = false;
  String? _testResult;
  bool _testOk = false;
  int _cacheBytes = 0;
  bool _clearingCache = false;
  String _ncmStatusLabel = '';
  bool _ncmExpired = false;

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

  String _fmtCacheSize(int bytes) {
    if (bytes <= 0) return '0 MB';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _refreshCacheSize() async {
    final size = await songCacheSizeBytes();
    if (mounted) setState(() => _cacheBytes = size);
  }

  Future<void> _refreshNcmStatus() async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/music/login/status');
      if (!mounted || r.data is! Map) return;
      final ncm = (r.data as Map)['netease'];
      if (ncm is! Map) return;
      if (ncm['logged_in'] == true) {
        final nick = (ncm['nickname'] ?? '').toString().trim();
        final vip = (ncm['vip_label'] ?? '').toString().trim();
        setState(() {
          _ncmExpired = false;
          _ncmStatusLabel = nick.isNotEmpty
              ? '$nick${vip.isNotEmpty ? "（$vip）" : ""}'
              : (vip.isNotEmpty ? vip : '已登录');
        });
      } else if (ncm['expired'] == true) {
        setState(() {
          _ncmExpired = true;
          _ncmStatusLabel = '登录态已过期，请重新扫码';
        });
      }
    } catch (_) {}
  }

  Future<void> _clearCache() async {
    if (_clearingCache) return;
    setState(() => _clearingCache = true);
    await clearAllSongCache();
    final size = await songCacheSizeBytes();
    if (!mounted) return;
    setState(() {
      _clearingCache = false;
      _cacheBytes = size;
    });
    ref
        .read(chatToastProvider.notifier)
        .show('已清理本机音频缓存', tone: ChatToastTone.success);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    unawaited(_refreshCacheSize());
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/music/config');
      if (!mounted) return;
      if (r.data is Map) {
        final d = r.data as Map;
        final rawProv = (d['provider'] ?? 'netease').toString();
        final rawQuality = (d['quality'] ?? 'standard').toString();
        setState(() {
          _provider = musicSources.containsKey(rawProv) ? rawProv : 'netease';
          _script = (d['lx_script'] ?? '').toString();
          _scripts = Map<String, String>.from(d['lx_scripts'] ?? {});
          _methods = d['login_methods'] is Map ? d['login_methods'] as Map : {};
          _quality = _validQualities.contains(rawQuality) ? rawQuality : 'standard';
          _autoDownload = d['auto_download'] != false;
          _hasCookie = d['has_cookie'] == true;
          _serverManaged = d['server_managed'] == true;
          _goMusic = d['go_music_configured'] == true;
          _apiBaseCtrl.text = (d['api_base'] ?? '').toString();
          _loading = false;
          _loadError = null;
        });
        if (_hasCookie) unawaited(_refreshNcmStatus());
        return;
      }
      setState(() {
        _loading = false;
        _loadError = '音乐配置返回格式异常，请稍后重试';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = api.errorDetail(e);
        });
      }
    }
  }

  Future<bool> _save({bool showToast = true}) async {
    if (_saving || _loadError != null) return false;
    setState(() => _saving = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final newCookie = _cookieCtrl.text.trim();
      final r = await dio.put('/api/music/config', data: {
        'provider': _provider,
        if (_scripts.isNotEmpty) 'lx_script': _script,
        'api_base': _apiBaseCtrl.text.trim(),
        if (newCookie.isNotEmpty) 'netease_cookie': newCookie,
        'clear_cookie': newCookie.isEmpty && _clearCookie,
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
        _ncmExpired = false;
        _cookieCtrl.clear();
      }
      _testOk = true;
      _testResult = '${musicSources[platform]}已登录';
    });
    if (platform == 'netease') unawaited(_refreshNcmStatus());
    ref.read(chatToastProvider.notifier).show(_testResult!, tone: ChatToastTone.success);
  }

  Future<void> _test() async {
    if (_testing || _loadError != null) return;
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
            ? '连接成功（${musicSources[d['provider']] ?? d['provider']}）· 示例曲目：${d['sample_title']}'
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

  Widget _sectionLabel(ThemeData theme, String title) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(
          title,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return AppleSheetContainer(
      title: '在线音乐设置',
      subtitle: '配置默认曲库、洛雪脚本、音质与本机缓存；搜歌时仍可随时临时切换来源。',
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
                padding: EdgeInsets.symmetric(vertical: 32),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_loadError != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.cloud_off_rounded, size: 36, color: cs.error),
                    const SizedBox(height: 10),
                    Text('读取音乐配置失败', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(
                      _loadError!,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.tonalIcon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('重新加载'),
                    ),
                  ],
                ),
              )
            else ...[
              _sectionLabel(theme, '默认曲库来源'),
              Wrap(
                key: const Key('music-provider-switch'),
                spacing: 6,
                runSpacing: 2,
                children: [
                  for (final entry in musicSources.entries)
                    ChoiceChip(
                      label: Text(entry.value),
                      showCheckmark: false,
                      selected: _provider == entry.key,
                      onSelected: (_) => setState(() {
                        _provider = entry.key;
                        _testResult = null;
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              if (_script.isEmpty && const {'lx', 'kugou', 'kuwo'}.contains(_provider))
                Text(
                  (_provider == 'lx' ? '同时搜索酷狗和酷我。' : '') +
                      (_goMusic
                          ? '已配置自建 go-music-api，账号在该服务中管理。'
                          : '酷我/酷狗无版权限制曲目可直接搜索，完整音频建议配合下方「洛雪解析脚本」使用。'),
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              if (_provider == 'gdstudio' || _provider == 'meting')
                Text(
                  '该接口使用网易云曲库，搜索结果可能与网易云相同。',
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              if (_scripts.isNotEmpty) ...[
                const SizedBox(height: 10),
                Card(
                  margin: EdgeInsets.zero,
                  child: ListTile(
                    title: const Text('洛雪解析脚本'),
                    subtitle: Text(
                      _script.isNotEmpty
                          ? '${_scripts[_script] ?? _script} · 支持酷我/酷狗/网易云解析'
                          : '关闭 · 仅使用平台原线路',
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      final chosen = await showSelectionSheet<String>(
                        context: context,
                        title: '洛雪解析脚本',
                        selected: _script,
                        options: [
                          const SelectionOption(value: '', label: '关闭 · 使用平台原线路'),
                          for (final e in _scripts.entries)
                            SelectionOption(value: e.key, label: e.value),
                        ],
                      );
                      if (mounted && chosen != null) {
                        setState(() {
                          _script = chosen;
                          _testResult = null;
                        });
                      }
                    },
                  ),
                ),
                if (_script.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '仅对新搜索的酷狗、酷我、网易云歌曲生效；平台登录凭据不会传给第三方脚本。',
                      style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ),
              ],
              if (_methods.isNotEmpty) ...[
                const SizedBox(height: 14),
                _sectionLabel(theme, '平台账号授权'),
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final platform in ['netease', 'kugou'])
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  platform == 'netease' && _hasCookie && !_clearCookie
                                      ? (_ncmStatusLabel.isNotEmpty
                                          ? '${musicSources[platform]!} · $_ncmStatusLabel'
                                          : '${musicSources[platform]!}（已登录）')
                                      : musicSources[platform]!,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: platform == 'netease' && _ncmExpired ? cs.error : null,
                                  ),
                                ),
                              ),
                              if ((_methods[platform] as List? ?? []).isEmpty)
                                Text(
                                  '需先配置对应登录服务',
                                  style: theme.textTheme.bodySmall
                                      ?.copyWith(color: cs.onSurfaceVariant),
                                ),
                              for (final method in _methods[platform] as List? ?? [])
                                TextButton(
                                  onPressed: () => _login(platform, method == 'sms'),
                                  child: Text(method == 'sms' ? '短信登录' : '扫码登录'),
                                ),
                            ],
                          ),
                        Text(
                          '酷我曲库无需账号，若遇版权拦截请开启上方洛雪解析脚本。',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              _sectionLabel(theme, '下载与播放音质'),
              Card(
                margin: EdgeInsets.zero,
                child: SwitchListTile(
                  key: const Key('music-auto-download-switch'),
                  title: const Text('使用后自动下载到音乐库'),
                  subtitle: const Text('搜歌入单、聊天发歌、动态配乐时自动去重保存原曲，大文件后台生成 256k 快速播放版'),
                  value: _autoDownload,
                  onChanged: (v) => setState(() => _autoDownload = v),
                ),
              ),
              const SizedBox(height: 10),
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
              const SizedBox(height: 14),
              _sectionLabel(
                theme,
                _serverManaged
                    ? '自定义音乐 API 地址（已自动连接服务器内置代理）'
                    : '自建开源音乐 API 地址（可选）',
              ),
              TextField(
                key: const Key('music-api-base-input'),
                controller: _apiBaseCtrl,
                decoration: filledFieldDecoration(
                  hint: _serverManaged
                      ? '服务器已连接内网开源音乐服务，留空即可'
                      : '留空使用内置接口；如 http://netease-api:3000',
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: Text(
                    _clearCookie
                        ? '网易云 Cookie（保存后将清除）'
                        : (_hasCookie
                            ? '网易云 Cookie（已配置，留空保持不变）'
                            : '网易云 Cookie（可选，用于 VIP 完整版）'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: _clearCookie ? cs.error : cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_hasCookie && !_clearCookie)
                  TextButton(
                    onPressed: () => setState(() => _clearCookie = true),
                    child: const Text('清除'),
                  )
                else if (_clearCookie)
                  TextButton(
                    onPressed: () => setState(() => _clearCookie = false),
                    child: const Text('撤销'),
                  ),
              ]),
              const SizedBox(height: 4),
              TextField(
                controller: _cookieCtrl,
                obscureText: true,
                onChanged: (v) {
                  if (v.trim().isNotEmpty && _clearCookie) {
                    setState(() => _clearCookie = false);
                  }
                },
                decoration: filledFieldDecoration(
                  hint: 'MUSIC_U=...（可选）',
                ),
              ),
              const SizedBox(height: 14),
              Card(
                margin: EdgeInsets.zero,
                child: ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('本机音频缓存'),
                  subtitle: Text('已缓存 ${_fmtCacheSize(_cacheBytes)}（自动上限 300 MB，已缓存曲目 0ms 秒开）'),
                  trailing: TextButton(
                    onPressed: (_clearingCache || _cacheBytes == 0) ? null : _clearCache,
                    child: Text(_clearingCache ? '清理中…' : '清理'),
                  ),
                ),
              ),
              if (_testResult != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: (_testOk ? cs.primaryContainer : cs.errorContainer)
                        .withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _testResult!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: _testOk ? cs.onPrimaryContainer : cs.onErrorContainer,
                    ),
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
