/// 一起看「插件与代理」管理页：VPN 代理设置与测速、HGhub HPP 1.0 订阅与 30+ 插件开关、Happy Capy 服务管理。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ui/apple_ui.dart';
import '../../core/ui/glass_button.dart';
import '../../core/ui/glass_dialog.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/watch/watch_api.dart';
import '../../core/watch/watch_models.dart';
import '../chat/chat_toast.dart';

class WatchPluginManagerPage extends ConsumerStatefulWidget {
  const WatchPluginManagerPage({super.key});

  @override
  ConsumerState<WatchPluginManagerPage> createState() => _WatchPluginManagerPageState();
}

class _WatchPluginManagerPageState extends ConsumerState<WatchPluginManagerPage> {
  final _proxyCtrl = TextEditingController();
  final _filterCtrl = TextEditingController();

  WatchSourceCatalog? _catalog;
  bool _loading = true;
  bool _savingProxy = false;
  bool _testingProxy = false;
  bool _syncing = false;
  String? _loadError;
  String? _proxyTestMsg;
  String _defaultMode = 'direct';
  bool _manifestUseProxy = true;
  String _pluginFilter = 'all'; // 'all' | 'enabled' | 'vpn'

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  @override
  void dispose() {
    _proxyCtrl.dispose();
    _filterCtrl.dispose();
    super.dispose();
  }

  void _toast(String text, {ChatToastTone tone = ChatToastTone.info}) {
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(text, tone: tone);
  }

  Future<void> _load({bool refresh = false}) async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final cat = await ref.read(watchApiProvider).getSources(refresh: refresh);
      if (!mounted) return;
      setState(() {
        _catalog = cat;
        _proxyCtrl.text = cat.proxy.proxyUrl;
        _defaultMode = cat.proxy.defaultMode;
        _manifestUseProxy = cat.proxy.manifestUseProxy;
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

  Future<void> _saveProxy() async {
    setState(() => _savingProxy = true);
    try {
      await ref.read(watchApiProvider).saveProxy(
            proxyUrl: _proxyCtrl.text.trim(),
            defaultMode: _defaultMode,
            manifestUseProxy: _manifestUseProxy,
          );
      _toast('代理设置已保存', tone: ChatToastTone.success);
      await _load();
    } catch (e) {
      _toast(e.toString(), tone: ChatToastTone.error);
    } finally {
      if (mounted) setState(() => _savingProxy = false);
    }
  }

  Future<void> _testProxy() async {
    final url = _proxyCtrl.text.trim().isNotEmpty
        ? _proxyCtrl.text.trim()
        : (_catalog?.proxy.effectiveProxyUrl ?? '');
    if (url.isEmpty) {
      _toast('请先填写代理地址', tone: ChatToastTone.error);
      return;
    }
    setState(() {
      _testingProxy = true;
      _proxyTestMsg = null;
    });
    try {
      final res = await ref.read(watchApiProvider).testProxy(url);
      final ok = res['ok'] == true;
      final ms = res['ms'] ?? 0;
      setState(() {
        _proxyTestMsg = ok ? '代理可用 · 延迟 ${ms}ms' : '连接失败：${res['error'] ?? res['status']}';
      });
    } catch (e) {
      setState(() => _proxyTestMsg = e.toString());
    } finally {
      if (mounted) setState(() => _testingProxy = false);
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

  String _nextProxyMode(String cur) => switch (cur) {
        'inherit' => 'proxy',
        'proxy' => 'direct',
        _ => 'inherit',
      };

  String _proxyBadgeText(String mode, bool resolved, bool vpnRec) => switch (mode) {
        'proxy' => '强制代理',
        'direct' => '强制直连',
        _ => resolved ? '自动·代理' : (vpnRec ? '自动·建议配代理' : '自动·直连'),
      };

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
    final q = _filterCtrl.text.trim().toLowerCase();
    final filteredPlugins = (cat?.plugins ?? const <HppPlugin>[]).where((p) {
      if (_pluginFilter == 'enabled' && !p.enabled) return false;
      if (_pluginFilter == 'vpn' && !p.vpnRecommended && p.proxyMode != 'proxy') return false;
      if (q.isNotEmpty &&
          !p.name.toLowerCase().contains(q) &&
          !p.id.toLowerCase().contains(q) &&
          !p.description.toLowerCase().contains(q)) {
        return false;
      }
      return true;
    }).toList();

    return ApplePageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          title: const Text('插件与代理'),
          actions: [
            IconButton(
              tooltip: '刷新状态',
              icon: const Icon(Icons.refresh_rounded),
              onPressed: () => _load(refresh: true),
            ),
          ],
        ),
        body: _loading && cat == null
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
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
                                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                                const SizedBox(height: 2),
                                Text(
                                  _loadError!.toLowerCase().contains('not found')
                                      ? '$_loadError（请确认 NAS 服务端已更新至最新版）'
                                      : _loadError!,
                                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
                                ),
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
                  // ── VPN / 代理设置 ────────────────────────────────────
                  LiquidGlassCard(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.vpn_lock_rounded, color: theme.colorScheme.primary),
                            const SizedBox(width: 8),
                            Text('VPN / 代理配置',
                                style: theme.textTheme.titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w700)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: _proxyCtrl,
                          decoration: const InputDecoration(
                            labelText: '代理地址（HTTP / HTTPS / SOCKS5）',
                            hintText: 'http://192.168.31.x:7890 或 socks5://...',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '容器部署勿填 127.0.0.1，请填局域网代理 IP（如 http://192.168.31.x:7890 或 socks5://...）或 host.docker.internal:端口',
                          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
                        ),
                        if (cat?.proxy.envProxy.isNotEmpty == true && _proxyCtrl.text.trim().isEmpty) ...[
                          const SizedBox(height: 4),
                          Text('当前使用环境变量 WATCH_PROXY：${cat!.proxy.envProxy}',
                              style: theme.textTheme.bodySmall),
                        ],
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            const Text('未指定插件默认策略：', style: TextStyle(fontSize: 13)),
                            const Spacer(),
                            SegmentedButton<String>(
                              segments: const [
                                ButtonSegment(value: 'direct', label: Text('直连')),
                                ButtonSegment(value: 'proxy', label: Text('代理')),
                              ],
                              selected: {_defaultMode},
                              onSelectionChanged: (s) => setState(() => _defaultMode = s.first),
                            ),
                          ],
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('拉取 GitHub 订阅走代理', style: TextStyle(fontSize: 14)),
                          value: _manifestUseProxy,
                          onChanged: (v) => setState(() => _manifestUseProxy = v),
                        ),
                        if (_proxyTestMsg != null) ...[
                          Text(_proxyTestMsg!,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: _proxyTestMsg!.contains('可用')
                                    ? Colors.green
                                    : theme.colorScheme.error,
                              )),
                          const SizedBox(height: 6),
                        ],
                        Row(
                          children: [
                            GlassButton(
                              label: _testingProxy ? '测速中…' : '测试代理',
                              onPressed: _testingProxy ? null : _testProxy,
                            ),
                            const SizedBox(width: 10),
                            GlassButton(
                              label: _savingProxy ? '保存中…' : '保存代理',
                              variant: GlassButtonVariant.primary,
                              onPressed: _savingProxy ? null : _saveProxy,
                            ),
                          ],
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
                      TextButton.icon(
                        onPressed: _syncing ? null : () => _syncAll(),
                        icon: _syncing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.sync_rounded, size: 18),
                        label: const Text('同步全部'),
                      ),
                      IconButton(
                        tooltip: '添加订阅',
                        icon: const Icon(Icons.add_circle_outline_rounded),
                        onPressed: _showAddSubscriptionDialog,
                      ),
                    ],
                  ),
                  if (cat != null)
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
                            trailing: IconButton(
                              tooltip: '同步此订阅',
                              icon: const Icon(Icons.cloud_download_outlined),
                              onPressed: _syncing ? null : () => _syncAll(sub.id),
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
                      ChoiceChip(
                        label: const Text('需代理'),
                        selected: _pluginFilter == 'vpn',
                        onSelected: (_) => setState(() => _pluginFilter = 'vpn'),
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
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Center(child: Text('暂无插件，点击右上角「同步全部」拉取')),
                    )
                  else
                    AppleGroupedSection(
                      children: [
                        for (final p in filteredPlugins)
                          ListTile(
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
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('${p.id} · v${p.version}',
                                    style: theme.textTheme.bodySmall),
                                const SizedBox(height: 4),
                                InkWell(
                                  onTap: () async {
                                    final nextMode = _nextProxyMode(p.proxyMode);
                                    await ref
                                        .read(watchApiProvider)
                                        .patchHppPlugin(p.id, proxyMode: nextMode);
                                    await _load();
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: (p.resolvedProxy
                                              ? Colors.orange
                                              : theme.colorScheme.primary)
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      _proxyBadgeText(p.proxyMode, p.resolvedProxy, p.vpnRecommended),
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            trailing: Switch(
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
                              title: Text(prov.name),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(prov.builtin ? prov.reason : prov.id,
                                      style: theme.textTheme.bodySmall),
                                  if (prov.usable) ...[
                                    const SizedBox(height: 4),
                                    InkWell(
                                      onTap: () async {
                                        final nextMode = _nextProxyMode(prov.proxyMode);
                                        await ref
                                            .read(watchApiProvider)
                                            .setCapyProxy(prov.key, nextMode);
                                        await _load();
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: (prov.resolvedProxy
                                                  ? Colors.orange
                                                  : theme.colorScheme.primary)
                                              .withValues(alpha: 0.12),
                                          borderRadius: BorderRadius.circular(8),
                                        ),
                                        child: Text(
                                          _proxyBadgeText(
                                            prov.proxyMode,
                                            prov.resolvedProxy,
                                            prov.vpnRecommended,
                                          ),
                                          style: const TextStyle(fontSize: 11),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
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
