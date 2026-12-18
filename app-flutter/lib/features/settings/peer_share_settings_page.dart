library;

import '../shell/glass_page_scaffold.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/peer/peer_locator.dart';
import '../../core/peer/peer_permissions.dart';
import '../../core/peer/peer_policy.dart';
import '../../core/peer/peer_report_api.dart';
import '../../core/peer/peer_state_collector.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/glass_dialog.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/progress.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import 'peer_permission_sheet.dart';

class PeerShareSettingsPage extends ConsumerStatefulWidget {
  const PeerShareSettingsPage({super.key, this.embedded = false});

  final bool embedded;

  @override
  ConsumerState<PeerShareSettingsPage> createState() =>
      _PeerShareSettingsPageState();
}

class _PeerShareSettingsPageState extends ConsumerState<PeerShareSettingsPage>
    with WidgetsBindingObserver {
  PeerShareSettings? _settings;
  List<PeerPolicyAuditItem> _audit = const [];
  String? _error;
  bool _saving = false;
  bool _running = false;
  PeerPermissionSnapshot _perms = PeerPermissionSnapshot.unavailable;
  bool _consented = false;
  bool? _home;
  bool _savingHome = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Future.microtask(_load);
    Future.microtask(() => _refreshStatus());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshStatus());
    }
  }

  Future<void> _refreshStatus({bool pullUsage = false}) async {
    if (pullUsage && _consented) await pullUsageSamples();
    final status = await peerVerifyStatus();
    final perms = await peerPermissionStatus();
    final consent = await hasPeerConsent();
    if (!mounted) return;
    setState(() {
      _running = status['running'] == true;
      _perms = perms;
      _consented = consent;
    });
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final s = await fetchPeerSettings(dio);
      unawaited(_loadHome());
      List<PeerPolicyAuditItem> audit = const [];
      try {
        audit = await fetchPolicyAudit(dio);
      } catch (_) {
        // 审计拉不到只影响那一节，不让整页失败
      }
      final status = await peerVerifyStatus();
      if (!mounted) return;
      setState(() {
        _settings = s;
        _audit = audit;
        // 通道没注册/旧包时 status 可能为空表——按「未运行」展示，不让整页失败
        _running = status['running'] == true;
      });
      if (!fullPeerSharing(s) && await hasPeerConsent()) {
        await revokePeerConsent();
        await _refreshStatus();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _settings = null;
        _error = api.errorDetail(e);
      });
    }
  }

  Future<void> _loadHome() async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/peer/home');
      if (mounted && r.data is Map && r.data['enabled'] is bool) {
        setState(() => _home = r.data['enabled'] as bool);
      }
    } catch (_) {
      // 旧服务端无此接口，报备授权仍可独立使用。
    }
  }

  Future<void> _changeHome(bool enable) async {
    if (_savingHome || _saving) return;
    if (enable) {
      final ok = await showGlassDialog<bool>(
        context: context,
        builder: (ctx) => GlassDialog(
          title: const Text('将当前位置设为家？'),
          content: const Text('请在家中操作。服务器将保存本机最近的准确位置，确认离开并返回后通知伴侣。关闭提醒会删除家的位置。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('设为家')),
          ],
        ),
      );
      if (!mounted || ok != true) return;
      final authorized = await hasPeerConsent();
      if (!mounted || !authorized || _saving) return;
    }
    setState(() => _savingHome = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.put('/api/peer/home', data: {'enabled': enable});
      if (r.data is! Map || r.data['enabled'] != enable) {
        throw StateError('未确认');
      }
      if (mounted) setState(() => _home = enable);
    } catch (_) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show(
          enable ? '未设置成功，请在家中等待定位更新并检查网络' : '未能删除家的位置，请联网重试',
          tone: ChatToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => _savingHome = false);
    }
  }

  Future<void> _stopLocally() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await revokePeerConsent();
      if (!mounted) return;
      await _refreshStatus();
      if (!mounted) return;
      ref.read(chatToastProvider.notifier).show(
        '已撤回本机授权，请联网后再确认服务端停止共享',
        tone: ChatToastTone.warning,
      );
    } catch (_) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show(
          '本机停用未能确认，请检查系统权限',
          tone: ChatToastTone.error,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _confirm(bool enable) async {
    final current = _settings;
    if (current == null || _saving) return;
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: Text(enable ? '开启完整报备？' : '停止共享？'),
        content: Text(enable
            ? '向伴侣共享精确位置和轨迹、使用时长、应用时间线、Wi-Fi 名称、电量及设备事件。'
              '允许后台采集和重启恢复，轨迹保留 15 天。可随时在这里停止共享。'
            : '停止本机采集并关闭对伴侣的报备。重启后也不会自动开启。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('peer-consent-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(enable ? '同意并开启' : '确认停止'),
          ),
        ],
      ),
    );
    if (!mounted || ok != true || _saving) return;
    setState(() => _saving = true);
    final toast = ref.read(chatToastProvider.notifier);
    var savedOnServer = false;
    try {
      final client = ref.read(api.dioProvider.future);
      if (!enable) await revokePeerConsent();
      final session = enable ? await peerSessionDigest() : null;
      if (enable && session == null) throw StateError('会话失效');
      final dio = await client;
      final next = enable
          ? PeerShareSettings(policy: PeerPolicy(
              sensitivePkgs: current.policy.sensitivePkgs,
              foldShort: current.policy.foldShort,
            ))
          : current.copyWith(
              events: false,
              policy: current.policy.copyWith(globalOff: true, pausedUntil: null),
            );
      final saved = await updatePeerSettings(dio, next);
      savedOnServer = true;
      if (mounted && saved.policy.globalOff) setState(() => _home = false);
      if (mounted) setState(() => _settings = saved);
      final success = enable
          ? await activatePeerSharing(saved, session!)
          : saved.policy.globalOff;
      toast.show(
        success
            ? (enable ? '已开启完整报备' : '已停止共享')
            : (enable ? '完整报备未能启动，请检查权限后重试' : '服务端未确认停止，请重试'),
        tone: success ? ChatToastTone.success : ChatToastTone.error,
      );
      if (!mounted) return;
      try {
        final audit = await fetchPolicyAudit(dio);
        if (mounted) setState(() => _audit = audit);
      } catch (_) {}
    } catch (_) {
      toast.show(
        savedOnServer ? '报备状态同步失败，请重试' :
            (enable ? '报备设置未保存，请检查网络或重新登录' : '停止共享未完全成功，请联网重试'),
        tone: ChatToastTone.error,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
      if (mounted) await _refreshStatus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final s = _settings;
    final topInset = widget.embedded ? glassPageTopInset(context) : 0.0;
    final body = SafeArea(
        top: !widget.embedded,
        child: s == null
            ? (_error != null
                ? Column(children: [
                    Expanded(child: AppErrorView(detail: _error!, onRetry: _load)),
                    if (_consented || _running)
                      TextButton(
                        onPressed: _saving ? null : _stopLocally,
                        child: const Text('停止本机采集'),
                      ),
                  ])
                : const AppProgress())
            : ListView(
                key: const Key('peer-share-scroll'),
                padding: EdgeInsets.fromLTRB(
                  16,
                  topInset + 12,
                  16,
                  widget.embedded ? Spacing.pageBottom + 64 : Spacing.pageBottom,
                ),
                children: [
                  _statusStrip(theme, cs, s),
                  const SizedBox(height: Spacing.sm),
                  _sharingActions(s),
                  if (_home != null && (_home! || (_consented && fullPeerSharing(s))))
                    LiquidGlassCard(
                      child: SwitchListTile(
                        key: const Key('peer-home-alert'),
                        title: const Text('到家提醒'),
                        subtitle: Text(_home! ? '返回家中时自动通知伴侣' : '在家中开启，用当前位置设定'),
                        value: _home!,
                        onChanged: _savingHome || _saving ? null : _changeHome,
                      ),
                    ),
                  const SizedBox(height: Spacing.md),
                  _permissionCenter(theme, cs),
                  const SizedBox(height: Spacing.md),
                  _entries(theme, cs),
                  const SizedBox(height: Spacing.md),
                  _auditSection(theme, cs),
                  const SizedBox(height: Spacing.md),
                  if (_saving)
                    Padding(
                      padding: const EdgeInsets.only(top: Spacing.gap),
                      child: Text('保存中…',
                          key: const Key('peer-share-saving'),
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: cs.outline)),
                    ),
                ],
              ),
      );
    if (widget.embedded) return body;
    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '报备设置',
        body: body,
      ),
    );
  }

  Widget _statusStrip(ThemeData theme, ColorScheme cs, PeerShareSettings s) {
    final p = s.policy;
    final String line;
    if (p.globalOff) {
      line = '已停止共享';
    } else if (p.isPaused) {
      line = '已暂停至 ${_fmt(p.pausedUntil)}';
    } else if (!_consented || !fullPeerSharing(s)) {
      line = '本机未授权完整报备';
    } else if (!_running) {
      line = '采集未运行 · 重新打开 App 或检查定位权限';
    } else {
      line = '采集中 · 对方能看到你共享的内容';
    }
    return Container(
      key: const Key('peer-share-status'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: (p.isHalted ? cs.errorContainer : cs.primaryContainer)
            .withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(kGlassInnerRadius),
        border: Border.all(
          color: (p.isHalted ? cs.error : cs.primary).withValues(alpha: 0.35),
        ),
      ),
      child: Row(children: [
        Icon(
          p.isHalted
              ? Icons.pause_circle_outline
              : (_running ? Icons.check_circle_outline : Icons.info_outline),
          size: 16,
          color: p.isHalted ? cs.error : cs.primary,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            line,
            style: tabularStyle(
              theme.textTheme.bodySmall?.copyWith(
                color: p.isHalted ? cs.error : cs.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _sharingActions(PeerShareSettings s) {
    final active = _consented && fullPeerSharing(s) && _running;
    return LiquidGlassCard(
      key: const Key('peer-consent'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('完整报备', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        const Text('精确位置与轨迹、使用时长、应用时间线、网络名称、电量和设备事件。实际共享范围受系统权限限制。'),
        if (!active)
          FilledButton(
            key: const Key('peer-consent-enable'),
            onPressed: _saving || _savingHome ? null : () => _confirm(true),
            child: const Text('开启完整报备'),
          ),
        if (!s.policy.globalOff || _consented || _running)
          TextButton(
            key: const Key('peer-consent-stop'),
            onPressed: _saving || _savingHome ? null : () => _confirm(false),
            child: const Text('停止共享'),
          ),
      ]),
    );
  }

  Widget _entries(ThemeData theme, ColorScheme cs) => LiquidGlassCard(
        padding: EdgeInsets.zero,
        child: Column(children: [
          ListTile(
            key: const Key('peer-share-sensitive'),
            leading: const Icon(Icons.visibility_off_outlined),
            title: const Text('敏感软件过滤'),
            subtitle: Text(
              '已勾选 ${_settings?.policy.sensitivePkgs.length ?? 0} 个 · '
              '在对方那边只显示「其他应用」',
              style: tabularStyle(
                theme.textTheme.bodySmall?.copyWith(color: cs.outline),
              ),
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _saving ? null : () async {
              await context.push('/settings/peer-share/sensitive');
              if (mounted) await _load();
            },
          ),
          Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.45)),
          ListTile(
            key: const Key('peer-share-preview'),
            leading: const Icon(Icons.remove_red_eye_outlined),
            title: const Text('对方视角预览'),
            subtitle: const Text('看看对方现在看到的你的样子'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => context.push('/settings/peer-share/preview'),
          ),
        ]),
      );

  Widget _auditSection(ThemeData theme, ColorScheme cs) => LiquidGlassCard(
        key: const Key('peer-share-audit'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('变更记录（双方可见，不可删除）',
              style: theme.textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          if (_audit.isEmpty)
            Text('还没有调整记录',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.outline))
          else
            for (final a in _audit.take(20))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 90,
                      child: Text(
                        _fmt(a.ts),
                        style: tabularStyle(
                          theme.textTheme.bodySmall
                              ?.copyWith(color: cs.outline),
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text('${a.mine ? '我' : 'TA'} ${a.detail}',
                          style: theme.textTheme.bodySmall),
                    ),
                  ],
                ),
              ),
        ]),
      );

  String _fmt(double? ts) {
    if (ts == null || ts <= 0) return '—';
    final d = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  Widget _permissionCenter(ThemeData theme, ColorScheme cs) =>
      PeerPermissionChecklist(
        perms: _perms,
        onRefresh: _refreshStatus,
      );

}
