/// 一起看「插件与片源」管理页：
/// · 手机本地 HGhub HPP 1.0 订阅同步与插件启停（直接使用手机系统代理 / VPN）；
/// · NAS 自建 Happy Capy 服务管理与片源开关。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/glass_dialog.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/liquid_glass_menu.dart';
import '../../core/watch/hpp_client_engine.dart';
import '../../core/chat/chat_media.dart' show chatBaseProvider, mediaCookieHeadersProvider;
import '../../core/watch/watch_controller.dart';
import '../../core/watch/watch_health.dart';
import '../../core/watch/watch_probe.dart';
import '../../core/watch/watch_api.dart';
import '../../core/watch/watch_models.dart';
import '../chat/chat_toast.dart';
import 'hpp_settings_dialog.dart';

class WatchPluginManagerPage extends ConsumerStatefulWidget {
  const WatchPluginManagerPage({super.key});

  @override
  ConsumerState<WatchPluginManagerPage> createState() => _WatchPluginManagerPageState();
}

class _WatchPluginManagerPageState extends ConsumerState<WatchPluginManagerPage> {
  final _filterCtrl = TextEditingController();

  WatchSourceCatalog? _catalog;
  bool _loading = true;
  bool _syncing = false;
  String? _loadError;
  String _pluginFilter = 'all'; // 'all' | 'enabled'

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  void _toast(String text, {ChatToastTone tone = ChatToastTone.info}) {
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(text, tone: tone);
  }

  Future<void> _load({bool refresh = false}) async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final cat = await ref.read(watchApiProvider).getSources(refresh: refresh);
      if (!mounted) return;
      setState(() {
        _catalog = cat;
        _loadError = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
      _toast(e.toString(), tone: ChatToastTone.error);
    }
  }

  Future<void> _syncAll([String subId = '']) async {
    setState(() => _syncing = true);
    try {
      final res = await ref.read(watchApiProvider).syncHpp(subId: subId);
      final synced = res['synced'] ?? 0;
      _toast('同步完成：已更新 $synced 个插件', tone: ChatToastTone.success);
      await _load();
    } catch (e) {
      _toast(e.toString(), tone: ChatToastTone.error);
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _clearCookies(HppPlugin plugin) async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: Text('清除 ${plugin.name} 的 Cookie？'),
        content: const Text('该插件可能需要重新登录。已保存的参数和其他插件不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('清除')),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await ref.read(hppClientEngineProvider).clearPluginCookies(plugin.id);
      if (mounted) _toast('已清除该插件的 Cookie');
    } catch (_) {
      if (mounted) _toast('暂时无法清除，请在插件停止运行后重试', tone: ChatToastTone.error);
    }
  }

  Future<void> _configure(HppPlugin plugin) async {
    final engine = ref.read(hppClientEngineProvider);
    try {
      final config = await engine.pluginSettings(plugin.id);
      if (!mounted) return;
      if (config.fields.isEmpty && config.endpoints.length < 2) {
        _toast('此插件没有可编辑的参数');
        return;
      }
      final saved = await showGlassDialog<bool>(
        context: context,
        builder: (_) => HppSettingsDialog(plugin: plugin, engine: engine, config: config),
      );
      if (mounted && saved == true) _toast('设置已保存，下次加载时生效');
    } catch (_) {
      if (mounted) _toast('无法读取插件设置，请检查安全存储', tone: ChatToastTone.error);
    }
  }

  Future<void> _checkSource({HppPlugin? plugin, CapyProvider? capy}) async {
    final api = ref.read(watchApiProvider);
    final health = ref.read(watchHealthProvider);
    final key = plugin != null ? 'hpp:${plugin.id}' : 'capy:${capy!.key}';
    var open = true;
    bool active() => mounted && open;
    final previous = health.summary(key);
    Future<Map<String,String>> check() async {
      if (plugin != null) {
        return probeHpp(api: api, plugin: plugin, health: health,
          factory: ref.read(watchVideoFactoryProvider), active: active,
          proxySession: () async {
            final base = ref.read(chatBaseProvider.future);
            final headers = ref.read(mediaCookieHeadersProvider.future);
            return (base: await base, headers: await headers);
          });
      }
      final clock = Stopwatch()..start();
      try {
        final stages = capySummary(await api.checkCapy(capy!));
        final pass = stages['播放探测'] == '直连媒体流' || stages.containsValue('首片有数据');
        if (active()) {
          health.record(key, '服务端探测', pass ? '通过' : '未通过',
              clock.elapsedMilliseconds, ok: pass);
        }
        return {...stages, '总耗时': '${clock.elapsedMilliseconds} ms'};
      } on CapyCheckUnavailable {
        return {'后端': '诊断接口不可用，请核对服务版本和片源配置。旧版仍可尝试播放。'};
      } catch (e) {
        return {'服务连接': sourceIssue(e).message};
      }
    }
    final result = check();
    try {
      await showGlassDialog<void>(
        context: context,
        builder: (ctx) => GlassDialog(
          title: Text('片源诊断 · ${plugin?.name ?? capy!.name}'),
          content: FutureBuilder<Map<String,String>>(
            future: result,
            builder: (context, snapshot) => SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('本次使用记录', style: TextStyle(fontWeight: FontWeight.bold)),
                for (final entry in previous.entries) Text('${entry.key} · ${entry.value}'),
                const Divider(),
                if (snapshot.hasError) const Text('未能完成诊断，请稍后重试')
                else if (!snapshot.hasData) ...[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 12),
                  const Text('正在检查首条内容的第一集…'),
                ] else ...[
                  for (final entry in snapshot.data!.entries)
                    Padding(padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text('${entry.key} · ${entry.value}')),
                  const SizedBox(height: 8),
                  Text(plugin == null ? '仅检查服务端结果，不代表手机能正常解码。' : '仅检查播放器初始化，不播放、不改变房间进度。'),
                ],
              ]),
            ),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
        ),
      );
    } finally {
      open = false;
    }
  }

  Future<void> _showAddSubscriptionDialog() async {
    final urlCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: const Text('添加 HPP 订阅或插件'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: urlCtrl,
              decoration: const InputDecoration(
                labelText: 'manifest.json 或 .js 地址',
                hintText: 'https://.../manifest.json',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: nameCtrl,
              decoration: const InputDecoration(labelText: '名称（可选）'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('添加并同步')),
        ],
      ),
    );
    final url = urlCtrl.text.trim();
    final name = nameCtrl.text.trim();
    urlCtrl.dispose();
    nameCtrl.dispose();
    if (ok == true && url.isNotEmpty) {
      try {
        await ref.read(watchApiProvider).addHppSubscription(
              url,
              name: name,
            );
        if (!mounted) return;
        _toast('订阅源已添加', tone: ChatToastTone.success);
        await _load();
      } catch (e) {
        if (mounted) _toast(e.toString(), tone: ChatToastTone.error);
      }
    }
  }

  Future<void> _showAddCapyDialog() async {
    final nameCtrl = TextEditingController(text: 'Capy');
    final baseCtrl = TextEditingController(text: 'http://192.168.31.95:8788');
    final tokenCtrl = TextEditingController();
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: const Text('添加 Happy Capy 服务'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '名称')),
            const SizedBox(height: 8),
            TextField(
              controller: baseCtrl,
              decoration: const InputDecoration(labelText: '服务地址', hintText: 'http://192.168.31.95:8788'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: tokenCtrl,
              decoration: const InputDecoration(labelText: '访问令牌（可选 TOKEN）'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存')),
        ],
      ),
    );
    final name = nameCtrl.text.trim();
    final base = baseCtrl.text.trim();
    final token = tokenCtrl.text.trim();
    nameCtrl.dispose();
    baseCtrl.dispose();
    tokenCtrl.dispose();
    if (ok == true && base.isNotEmpty) {
      try {
        await ref.read(watchApiProvider).addCapyServer(
              name,
              base,
              token: token,
            );
        if (!mounted) return;
        _toast('服务已添加', tone: ChatToastTone.success);
        await _load(refresh: true);
      } catch (e) {
        if (mounted) _toast(e.toString(), tone: ChatToastTone.error);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cat = _catalog;
    final server = ref.watch(serverHppProvider);
    final q = _filterCtrl.text.trim().toLowerCase();
    final filteredPlugins = (cat?.plugins ?? const <HppPlugin>[]).where((p) {
      if (_pluginFilter == 'enabled' && !p.enabled) return false;
      if (q.isNotEmpty &&
          !p.name.toLowerCase().contains(q) &&
          !p.id.toLowerCase().contains(q) &&
          !p.description.toLowerCase().contains(q)) {
        return false;
      }
      return true;
    }).toList();

    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '插件与片源',
        actions: [
          WebTopIconButton(
            tooltip: '刷新状态',
            icon: Icons.refresh_rounded,
            onPressed: () => _load(refresh: true),
          ),
        ],
        body: _loading && cat == null
            ? Padding(
                padding:
                    EdgeInsets.only(top: glassPageTopInset(context)),
                child: const Center(child: CircularProgressIndicator()),
              )
            : ListView(
                padding: EdgeInsets.fromLTRB(
                    16, glassPageTopInset(context) + 8, 16, 32),
                children: [
                  if (_loadError != null) ...[
                    LiquidGlassCard(
                      padding: const EdgeInsets.all(14),
                      child: Row(
                        children: [
                          Icon(Icons.error_outline_rounded, color: theme.colorScheme.error),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('读取片源与插件失败',
                                    style: theme.textTheme.titleSmall
                                        ?.copyWith(fontWeight: FontWeight.w700)),
                                const SizedBox(height: 2),
                                Text(_loadError!,
                                    style: theme.textTheme.bodySmall
                                        ?.copyWith(color: theme.colorScheme.outline)),
                              ],
                            ),
                          ),
                          TextButton(
                            onPressed: () => _load(refresh: true),
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],

                  // ── 代理说明（HGhub 自动走手机 VPN / 系统代理）──────────
                  LiquidGlassCard(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.vpn_lock_rounded, color: theme.colorScheme.primary),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('代理说明',
                                  style: theme.textTheme.titleSmall
                                      ?.copyWith(fontWeight: FontWeight.w700)),
                              const SizedBox(height: 4),
                              Text(
                                server
                                    ? 'iOS 使用服务器上已启用的插件。搜索和播放请求由服务器处理，插件及订阅由服务器管理。'
                                    : 'HGhub 插件在手机运行，外部地址需要 HTTPS。Happy Capy 使用服务器配置的线路。',
                                style: theme.textTheme.bodySmall
                                    ?.copyWith(color: theme.colorScheme.outline),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 18),

                  // ── HPP 订阅与插件 ────────────────────────────────────
                  Row(
                    children: [
                      Expanded(
                        child: Text('HGhub 插件订阅 (${cat?.plugins.length ?? 0})',
                            style: theme.textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700)),
                      ),
                      if (!server) TextButton.icon(
                        onPressed: _syncing ? null : () => _syncAll(),
                        icon: _syncing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.sync_rounded, size: 18),
                        label: const Text('同步全部'),
                      ),
                      if (!server) IconButton(
                        tooltip: '添加订阅',
                        icon: const Icon(Icons.add_circle_outline_rounded),
                        onPressed: _showAddSubscriptionDialog,
                      ),
                    ],
                  ),
                  if (cat != null && !server)
                    AppleGroupedSection(
                      children: [
                        for (final sub in cat.subscriptions)
                          ListTile(
                            title: Text(sub.name.isNotEmpty ? sub.name : sub.url),
                            subtitle: Text(
                              sub.error.isNotEmpty ? '同步错误：${sub.error}' : sub.url,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: '同步此订阅',
                                  icon: const Icon(Icons.cloud_download_outlined),
                                  onPressed: _syncing ? null : () => _syncAll(sub.id),
                                ),
                                if (sub.id != kDefaultHppSubId)
                                  IconButton(
                                    tooltip: '删除订阅',
                                    icon: const Icon(Icons.delete_outline_rounded),
                                    onPressed: _syncing
                                        ? null
                                        : () async {
                                            await ref
                                                .read(watchApiProvider)
                                                .removeHppSubscription(sub.id);
                                            await _load();
                                          },
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('全部'),
                        selected: _pluginFilter == 'all',
                        onSelected: (_) => setState(() => _pluginFilter = 'all'),
                      ),
                      ChoiceChip(
                        label: const Text('已启用'),
                        selected: _pluginFilter == 'enabled',
                        onSelected: (_) => setState(() => _pluginFilter = 'enabled'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _filterCtrl,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search_rounded),
                      hintText: '筛选插件名称或 ID…',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (filteredPlugins.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Center(child: Text(server ? '服务端没有可用插件，请检查服务状态和版本' : '暂无插件，点击右上角「同步全部」拉取')),
                    )
                  else
                    AppleGroupedSection(
                      children: [
                        for (final p in filteredPlugins)
                          ListTile(
                            onTap: p.enabled ? () => _checkSource(plugin: p) : null,
                            leading: server ? null : LiquidGlassPopupMenuButton<String>(
                              icon: const Icon(Icons.tune_rounded),
                              tooltip: '插件选项',
                              onSelected: (value) {
                                if (value == 'settings') {
                                  _configure(p);
                                } else {
                                  _clearCookies(p);
                                }
                              },
                              itemBuilder: (_) => [
                                if (p.configurable)
                                  const LiquidGlassMenuItem(
                                    value: 'settings',
                                    label: '插件设置',
                                    icon: Icons.settings_outlined,
                                  ),
                                const LiquidGlassMenuItem(
                                  value: 'cookies',
                                  label: '清除 Cookie',
                                  icon: Icons.delete_sweep_outlined,
                                  destructive: true,
                                ),
                              ],
                            ),
                            title: Row(
                              children: [
                                Expanded(child: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                                if (p.mature)
                                  Container(
                                    margin: const EdgeInsets.only(left: 6),
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: Colors.pink.withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text('完整', style: TextStyle(fontSize: 10)),
                                  ),
                              ],
                            ),
                            subtitle: Text('${p.id} · v${p.version}${p.enabled ? ' · 点按诊断' : ''}',
                                style: theme.textTheme.bodySmall),
                            trailing: server ? null : Switch(
                              value: p.enabled,
                              onChanged: (v) async {
                                await ref
                                    .read(watchApiProvider)
                                    .patchHppPlugin(p.id, enabled: v);
                                await _load();
                              },
                            ),
                          ),
                      ],
                    ),
                  const SizedBox(height: 20),

                  // ── Happy Capy 自建服务 ──────────────────────────────
                  Row(
                    children: [
                      Expanded(
                        child: Text('Happy Capy 自建片源',
                            style: theme.textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700)),
                      ),
                      IconButton(
                        tooltip: '添加 Happy Capy 服务',
                        icon: const Icon(Icons.add_circle_outline_rounded),
                        onPressed: _showAddCapyDialog,
                      ),
                    ],
                  ),
                  if (cat != null)
                    for (final svc in cat.capyServers) ...[
                      AppleGroupedSection(
                        title: '${svc.name} · ${svc.base} (${svc.online ? "在线" : "离线"})',
                        children: [
                          if (!svc.online)
                            ListTile(
                              title: Text(svc.error.isNotEmpty ? svc.error : '连接失败'),
                              subtitle: const Text('请确认与 NAS 处于同一局域网，或检查服务地址/令牌'),
                            ),
                          for (final prov in svc.providers)
                            ListTile(
                              leading: IconButton(
                                tooltip: '片源诊断',
                                onPressed: prov.enabled && prov.usable ? () => _checkSource(capy: prov) : null,
                                icon: const Icon(Icons.monitor_heart_outlined),
                              ),
                              title: Text(prov.name),
                              subtitle: Text(prov.builtin ? prov.reason : prov.id,
                                  style: theme.textTheme.bodySmall),
                              trailing: Switch(
                                value: prov.enabled,
                                onChanged: !prov.usable
                                    ? null
                                    : (v) async {
                                        final cur = [
                                          for (final s in cat.capyServers)
                                            for (final p in s.providers)
                                              if (p.usable && (p.key == prov.key ? v : p.enabled))
                                                p.key,
                                        ];
                                        await ref.read(watchApiProvider).setCapyEnabled(cur);
                                        await _load();
                                      },
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                ],
              ),
      ),
    );
  }
}
