/// 自动记账配置与智能粘贴识别底部弹窗（支持无障碍屏幕订单号/商品识别、通知监听、美团/淘宝/抖音代付）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/tokens.dart';
import '../../core/together/auto_ledger_service.dart';
import '../../core/together/together_data.dart';
import '../../core/ui/apple_ui.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart' show filledFieldDecoration;

Future<void> showAutoLedgerSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
    ),
    builder: (_) => const _AutoLedgerSheet(),
  );
}

class _AutoLedgerSheet extends ConsumerStatefulWidget {
  const _AutoLedgerSheet();

  @override
  ConsumerState<_AutoLedgerSheet> createState() => _AutoLedgerSheetState();
}

class _AutoLedgerSheetState extends ConsumerState<_AutoLedgerSheet> {
  final _textCtrl = TextEditingController();
  AutoLedgerItem? _parsed;
  bool _parsing = false;
  bool _committing = false;
  String? _parseError;

  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(autoLedgerControllerProvider.notifier).refresh());
  }

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  Future<void> _pasteAndParse() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = (clip?.text ?? '').trim();
    if (raw.isEmpty) {
      if (mounted) {
        ref
            .read(chatToastProvider.notifier)
            .show('剪贴板为空', tone: ChatToastTone.info);
      }
      return;
    }
    _textCtrl.text = raw;
    await _runParse();
  }

  Future<void> _runParse() async {
    final text = _textCtrl.text.trim();
    if (text.isEmpty) return;
    setState(() {
      _parsing = true;
      _parseError = null;
      _parsed = null;
    });
    final res = await ref
        .read(autoLedgerControllerProvider.notifier)
        .parseBillText(text);
    if (!mounted) return;
    setState(() {
      _parsing = false;
      _parsed = res;
      _parseError = res == null ? '未识别到有效金额，请粘贴完整的消费或代付信息' : null;
    });
  }

  Future<void> _commitParsed(String scope) async {
    final item = _parsed;
    if (item == null || _committing) return;
    setState(() => _committing = true);
    final res = await ref
        .read(autoLedgerControllerProvider.notifier)
        .commitItem(item, scope: scope);
    if (!mounted) return;
    setState(() => _committing = false);
    final toast = ref.read(chatToastProvider.notifier);
    if (!res.ok) {
      toast.show('入账失败：${res.error ?? "未知错误"}', tone: ChatToastTone.error);
      return;
    }
    if (res.duplicate) {
      toast.show(
        res.enriched ? '已命中重复订单，自动补全了订单号/商品信息' : '该订单已记过，已自动防重跳过',
        tone: ChatToastTone.info,
      );
    } else {
      toast.show(
        scope == 'shared' ? '已自动记入共同账单' : '已自动记入我的账单',
        tone: ChatToastTone.success,
      );
    }
    setState(() {
      _parsed = null;
      _textCtrl.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(autoLedgerControllerProvider);
    final ctrl = ref.read(autoLedgerControllerProvider.notifier);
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
                  '自动记账',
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
              '支持微信/支付宝/银行消费，以及美团代付、淘宝帮付、抖音帮付；自动识别屏幕订单号与购买内容，跨端防重不重复记账。',
              style: theme.textTheme.bodySmall?.copyWith(color: cs.outline),
            ),
            const SizedBox(height: 12),
            if (st.status.supported) ...[
              Card(
                margin: EdgeInsets.zero,
                child: Column(children: [
                  SwitchListTile(
                    title: const Text('开启自动记账'),
                    subtitle: const Text('捕获支付与代付订单后自动识别分类与商品'),
                    value: st.status.enabled,
                    onChanged: (v) => ctrl.setConfig(enabled: v),
                  ),
                  const Divider(height: 1),
                  SwitchListTile(
                    title: const Text('捕获后直接入账'),
                    subtitle: Text(st.status.autoCommit
                        ? '已开启：识别后自动去重写入默认账单'
                        : '未开启：先进入「待确认」列表，再选记入个人或共同账单'),
                    value: st.status.autoCommit,
                    onChanged: st.status.enabled
                        ? (v) => ctrl.setConfig(autoCommit: v)
                        : null,
                  ),
                  const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    child: Row(children: [
                      const Expanded(
                        child: Text('默认记入账单'),
                      ),
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(value: 'personal', label: Text('我的')),
                          ButtonSegment(value: 'shared', label: Text('共同')),
                        ],
                        selected: {st.status.defaultScope},
                        onSelectionChanged: (s) =>
                            ctrl.setConfig(defaultScope: s.first),
                      ),
                    ]),
                  ),
                ]),
              ),
              if (st.status.lastEventPkg.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  '无障碍运行正常 · 最近扫描：${sourceAppLabel(st.status.lastEventPkg)}'
                  '${st.status.lastDiag.isNotEmpty ? '（${st.status.lastDiag}）' : ''}',
                  style: theme.textTheme.labelSmall?.copyWith(color: cs.primary),
                ),
              ],
              const SizedBox(height: 10),
              Card(
                margin: EdgeInsets.zero,
                child: Column(children: [
                  ListTile(
                    leading: Icon(
                      Icons.screen_search_desktop_rounded,
                      color: st.status.accessibilityEnabled
                          ? cs.primary
                          : cs.outline,
                    ),
                    title: const Text('无障碍屏幕识别'),
                    subtitle: const Text('抓取屏幕订单号、购买内容及美团/淘宝/抖音代付页'),
                    trailing: FilledButton.tonal(
                      onPressed: ctrl.openAccessibilitySettings,
                      child: Text(st.status.accessibilityEnabled ? '已开启' : '去开启'),
                    ),
                  ),
                  const Divider(height: 1),
                  ListTile(
                    leading: Icon(
                      Icons.notifications_active_rounded,
                      color: st.status.notificationEnabled
                          ? cs.primary
                          : cs.outline,
                    ),
                    title: const Text('通知栏监听'),
                    subtitle: const Text('识别微信/支付宝/银行消费及代付通知（同单号自动去重）'),
                    trailing: FilledButton.tonal(
                      onPressed: ctrl.openNotificationListenerSettings,
                      child:
                          Text(st.status.notificationEnabled ? '已开启' : '去开启'),
                    ),
                  ),
                ]),
              ),
              const SizedBox(height: 14),
            ],
            // 智能粘贴识别（Android / Web / 任意平台均可用）
            Text('粘贴账单 / 代付消息一键识别',
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            TextField(
              key: const Key('auto-ledger-paste-input'),
              controller: _textCtrl,
              maxLines: 3,
              decoration: filledFieldDecoration(
                hint: '粘贴美团代付 / 淘宝帮付 / 抖音帮付 / 微信支付宝账单文本…',
              ),
            ),
            const SizedBox(height: 8),
            Row(children: [
              OutlinedButton.icon(
                onPressed: _parsing ? null : _pasteAndParse,
                icon: const Icon(Icons.content_paste_rounded, size: 18),
                label: const Text('粘贴并识别'),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton(
                  key: const Key('auto-ledger-parse-btn'),
                  onPressed: _parsing ? null : _runParse,
                  child: Text(_parsing ? '识别中…' : '智能识别'),
                ),
              ),
            ]),
            if (_parseError != null) ...[
              const SizedBox(height: 8),
              Text(_parseError!,
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.error)),
            ],
            if (_parsed != null) ...[
              const SizedBox(height: 10),
              Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        Text(
                          ledgerMoney(_parsed!.amount),
                          style: theme.textTheme.titleLarge?.copyWith(
                            color: cs.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Chip(
                          label: Text(_parsed!.category),
                          visualDensity: VisualDensity.compact,
                        ),
                        if (_parsed!.isDaifu) ...[
                          const SizedBox(width: 6),
                          Chip(
                            label: Text(payModeLabel(
                                _parsed!.payMode, _parsed!.daifuRole)),
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ]),
                      if (_parsed!.content.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(_parsed!.content,
                              style: theme.textTheme.bodyMedium),
                        ),
                      if (_parsed!.orderNo.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            '订单号：${_parsed!.orderNo}',
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: cs.outline),
                          ),
                        ),
                      const SizedBox(height: 8),
                      Row(children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: _committing
                                ? null
                                : () => _commitParsed('personal'),
                            child: Text(_committing ? '入账中…' : '记入我的账单'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton.icon(
                            key: const Key('auto-ledger-commit-parsed-btn'),
                            onPressed: _committing
                                ? null
                                : () => _commitParsed('shared'),
                            icon: const Icon(Icons.check_rounded, size: 18),
                            label: Text(_committing ? '入账中…' : '记入共同账单'),
                          ),
                        ),
                      ]),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
