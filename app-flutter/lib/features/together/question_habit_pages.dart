/// 「我们」工具页两件（条目 6 · 段 C）：情侣问答 / 共同打卡。
/// 走段 A 通用列表件（ToolScaffold/ToolTile）；子资源操作口径：
/// · 回答 = POST /records/{rid}/answer（每人一条、可覆盖改写；内容双方都答
///   了才互相可见——揭晓态以服务端 answer_count/answers 过滤为准，UI 不自算）；
/// · 打卡 = POST /records/{rid}/check（同日幂等 INSERT OR IGNORE；状态以后端
///   为准，点完 reload 不回弹）；
/// · 提问/习惯本身的编辑走记录 PUT 回填铁律；question 禁附件（无媒体入口）；
/// · 结果提示一律顶部通知；⋯ 菜单仅本人（段 A/B 同口径）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shell/glass_page_scaffold.dart';
import '../../core/together/together_data.dart';
import '../../core/ui/empty_view.dart';
import '../../core/ui/checkin_confetti.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/selection_sheet.dart';
import '../auth/auth_state.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart'
    show filledFieldDecoration, showFormSheet;
import 'together_controller.dart';
import 'tool_pages.dart' show ToolTile, toolFab;
import '../../core/theme/tokens.dart';
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/ui/apple_ui.dart' show ApplePageBackground;

// ── 情侣问答 ──────────────────────────────────────────────────────
class QuestionPage extends ConsumerStatefulWidget {
  const QuestionPage({super.key});
  @override
  ConsumerState<QuestionPage> createState() => _QuestionPageState();
}

class _QuestionPageState extends ConsumerState<QuestionPage> {
  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(togetherControllerProvider.notifier).bootstrap());
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(togetherControllerProvider);
    final questions =
        ref.read(togetherControllerProvider.notifier).recordsOf('question');
    final me = ref.watch(authProvider.notifier).me;
    final theme = Theme.of(context);
    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '情侣问答',
      // 主题色实心胶囊悬浮钮（2.4.7 甲组，与 ToolScaffold 同源）。
      floatingActionButton: toolFab(
        context,
        tooltip: '提个问题',
        onPressed: () => _showAskForm(context, ref, null),
      ),
      body: RefreshIndicator(
        onRefresh: () => ref.read(togetherControllerProvider.notifier).load(),
        edgeOffset: glassPageTopInset(context),
        child: ListView(
          padding: EdgeInsets.fromLTRB(
              16, glassPageTopInset(context) + 8, 16, Spacing.pageBottom),
          children: [
            Text('可以写下自己的问题，也可以从内置题目里挑一个。双方回答后才揭晓彼此的答案。',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            const SizedBox(height: Spacing.gap),
            if (questions.isEmpty)
              // 空态共享语言（2.4.7 甲组）：AppEmptyView，文案逐字保留。
              AppEmptyView(
                icon: Icons.help_outline_rounded,
                title: '给我们，多一点小小的仪式感',
                hint: '每天再多了解彼此一点。',
              )
            else
              for (final r in questions)
                ToolTile(
                  record: r,
                  onEdit: () => _showAskForm(context, ref, r),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text((r.body['title'] ?? '').toString(),
                            style: theme.textTheme.titleMedium),
                        if ((r.body['content'] ?? '').toString().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text((r.body['content'] ?? '').toString(),
                                style: theme.textTheme.bodySmall),
                          ),
                        const SizedBox(height: Spacing.gap),
                        Text(
                          r.answerCount == 2
                              ? '两个人的答案都到齐啦'
                              : '双方回答后，才会揭晓彼此的答案',
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                        ),
                        ..._answerBoxes(context, r, me),
                      ]),
                ),
            if (st.error != null) ...[
              const SizedBox(height: 10),
              AppErrorText(st.error!),
            ],
          ],
        ),
      ),
      ),
    );
  }

  List<Widget> _answerBoxes(
      BuildContext context, TogetherRecord r, MeData? me) {
    final theme = Theme.of(context);
    final myId = me?.user.id ?? '';
    final mine = r.answers.where((a) => a['author'] == myId).toList();
    final partner =
        r.answers.where((a) => a['author'] != myId).toList();
    final widgets = <Widget>[];
    // 自己的答案（存了就能看到，可改）
    if (mine.isNotEmpty) {
      widgets.add(_answerBox(theme, '我的答案', mine.first['content'] ?? ''));
    }
    // 对方的答案：answerCount==2（双方都答）服务端才会下发
    if (partner.isNotEmpty) {
      for (final a in partner) {
        final name = me?.byId(a['author'] ?? '')?.name ?? 'TA';
        widgets.add(_answerBox(theme, '$name 的答案', a['content'] ?? ''));
      }
    }
    if (r.answerCount < 2) {
      widgets.add(Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text('对方的答案要等 TA 也回答后才会揭晓。',
            style: theme.textTheme.labelSmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      ));
    }
    // 写下/修改我的答案：双方都可答、可改（服务端 ON CONFLICT UPDATE）
    widgets.add(Padding(
      padding: const EdgeInsets.only(top: 8),
      child: TextButton.icon(
        onPressed: () => _showAnswerForm(context, ref, r),
        icon: const Icon(Icons.edit_note_rounded, size: 18),
        label: Text(mine.isEmpty ? '写下我的答案' : '修改我的答案'),
      ),
    ));
    return widgets;
  }

  Widget _answerBox(ThemeData theme, String label, String content) {
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label,
            style: theme.textTheme.labelSmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        const SizedBox(height: 2),
        Text(content, style: theme.textTheme.bodyMedium),
      ]),
    );
  }

  /// 提问/编辑表单：title 必填 + 内置题库挑选（对齐 Web QUESTION_BANK
  /// optgroup）+ content 可选；🔴 question 禁附件——无任何媒体入口。
  Future<void> _showAskForm(
      BuildContext context, WidgetRef ref, TogetherRecord? record) async {
    final editing = record != null;
    final b = record?.body ?? const {};
    final titleCtrl = TextEditingController(text: (b['title'] ?? '').toString());
    final contentCtrl = TextEditingController(text: (b['content'] ?? '').toString());
    final formKey = GlobalKey<FormState>();
    // 2.4.1 通则 A：底部表单 sheet；通则 B：题库下拉改底部选择单
    // （行 = 「分组 · 题目」，点选即关并回填标题，与原下拉行为等价）。
    await showFormSheet(
      context,
      title: editing ? '编辑问题' : '提个问题',
      saveLabel: editing ? '保存' : '提问',
      cancelLabel: '取消',
      disposables: [titleCtrl, contentCtrl],
      builder: (setSheetState) => Form(
        key: formKey,
        child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('想问 TA 的问题', style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: titleCtrl,
              autofocus: !editing,
              maxLength: 200,
              decoration: filledFieldDecoration(counterText: ''),
              validator: (v) => (v ?? '').trim().isEmpty ? '请填写标题' : null,
            ),
          ]),
          const SizedBox(height: 10),
          // 或从题库挑一个：整行选择框 + 底部选择单（回填标题）。
          InkWell(
            key: const Key('ask-bank-field'),
            borderRadius: BorderRadius.circular(12),
            onTap: () async {
              final picked = await showSelectionSheet<String>(
                context: context,
                title: '或从题库挑一个',
                selected: '',
                options: [
                  for (final entry in questionBank.entries)
                    for (final q in entry.value)
                      SelectionOption(value: q, label: '${entry.key} · $q'),
                ],
              );
              if (picked != null) setSheetState(() => titleCtrl.text = picked);
            },
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: Theme.of(context)
                    .colorScheme
                    .surfaceContainerHighest
                    .withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(children: [
                Text('或从题库挑一个',
                    style: Theme.of(context).textTheme.labelSmall),
                const Spacer(),
                Icon(Icons.chevron_right_rounded,
                    size: 18, color: Theme.of(context).colorScheme.outline),
              ]),
            ),
          ),
          const SizedBox(height: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('补充一些小细节（可选）',
                style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: contentCtrl,
              maxLines: 2,
              maxLength: 20000,
              decoration: filledFieldDecoration(counterText: ''),
            ),
          ]),
        ]),
      ),
      onSave: (closeOk, _) {},
      // 2.4.10：保存走三连变。
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final changes = <String, dynamic>{
          'title': titleCtrl.text.trim(),
          'content': contentCtrl.text.trim(),
        };
        final err = editing
            ? await ref
                .read(togetherControllerProvider.notifier)
                .edit(record.id, 'question', record.body, changes)
            : await ref
                .read(togetherControllerProvider.notifier)
                .add('question', changes);
        if (!context.mounted) return false;
        ref.read(chatToastProvider.notifier).show(
            err == null ? (editing ? '已保存' : '问题已提出，等 TA 一起回答') : '保存失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
  }

  /// 回答表单（子资源 POST，非记录 PUT）：预填自己已存答案（可改，服务端
  /// ON CONFLICT UPDATE 覆盖）；content 1..5000。
  Future<void> _showAnswerForm(
      BuildContext context, WidgetRef ref, TogetherRecord r) async {
    final me = ref.read(authProvider.notifier).me;
    final myId = me?.user.id ?? '';
    final mine = r.answers.where((a) => a['author'] == myId).toList();
    final contentCtrl = TextEditingController(
        text: mine.isNotEmpty ? (mine.first['content'] ?? '') : '');
    final formKey = GlobalKey<FormState>();
    // 2.4.1 通则 A：底部表单 sheet。
    await showFormSheet(
      context,
      title: (r.body['title'] ?? '问答').toString(),
      saveLabel: mine.isEmpty ? '提交答案' : '更新答案',
      cancelLabel: '取消',
      disposables: [contentCtrl],
      builder: (_) => Form(
        key: formKey,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('我的答案', style: Theme.of(context).textTheme.labelSmall),
          const SizedBox(height: 6),
          TextFormField(
            controller: contentCtrl,
            maxLines: 5,
            maxLength: 5000,
            autofocus: true,
            decoration: filledFieldDecoration(counterText: ''),
            validator: (v) =>
                (v ?? '').trim().isEmpty ? '写下你的答案再提交吧' : null,
          ),
        ]),
      ),
      onSave: (closeOk, _) {},
      // 2.4.10：保存走三连变。
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final err = await ref
            .read(togetherControllerProvider.notifier)
            .answer(r.id, contentCtrl.text.trim());
        if (!context.mounted) return false;
        ref.read(chatToastProvider.notifier).show(
            err == null ? (mine.isEmpty ? '已提交答案' : '答案已更新') : '提交失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
  }
}

// ── 共同打卡 ──────────────────────────────────────────────────────
class HabitPage extends ConsumerStatefulWidget {
  const HabitPage({super.key});
  @override
  ConsumerState<HabitPage> createState() => _HabitPageState();
}

class _HabitPageState extends ConsumerState<HabitPage> {
  final _checking = <String>{};
  OverlayEntry? _celebration;

  @override
  void dispose() {
    _celebration?.remove();
    super.dispose();
  }

  void _celebrate(Offset origin) {
    _celebration?.remove();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => CheckinConfetti(
        origin: origin,
        onFinished: () {
          if (!identical(_celebration, entry)) return;
          _celebration = null;
          entry.remove();
        },
      ),
    );
    _celebration = entry;
    Overlay.of(context).insert(entry);
  }

  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(togetherControllerProvider.notifier).bootstrap());
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(togetherControllerProvider);
    final habits =
        ref.read(togetherControllerProvider.notifier).recordsOf('habit');
    final me = ref.watch(authProvider.notifier).me;
    final myId = me?.user.id ?? '';
    final today = todayDateStr();
    final theme = Theme.of(context);
    final topInset = glassPageTopInset(context);

    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '共同打卡',
      // 主题色实心胶囊悬浮钮（2.4.7 甲组，与 ToolScaffold 同源）。
      floatingActionButton: toolFab(
        context,
        tooltip: '立个目标',
        onPressed: () => _showHabitForm(context, ref, null),
      ),
      body: RefreshIndicator(
        onRefresh: () => ref.read(togetherControllerProvider.notifier).load(),
        edgeOffset: topInset,
        child: ListView(
          padding: EdgeInsets.fromLTRB(16, topInset + 8, 16, Spacing.pageBottom),
          children: [
            Text('和你一起，成为更好的我们。',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            const SizedBox(height: Spacing.gap),
            if (habits.isEmpty)
              // 空态共享语言（2.4.7 甲组）：AppEmptyView，文案逐字保留。
              AppEmptyView(
                icon: Icons.eco_rounded,
                title: '给我们，多一点小小的仪式感',
                hint: '立一个一起坚持的小目标。',
              )
            else
              for (final r in habits)
                ToolTile(
                  record: r,
                  onEdit: () => _showHabitForm(context, ref, r),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text((r.body['title'] ?? '').toString(),
                            style: theme.textTheme.titleMedium),
                        if ((r.body['content'] ?? '').toString().isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text((r.body['content'] ?? '').toString(),
                                style: theme.textTheme.bodySmall),
                          ),
                        const SizedBox(height: Spacing.gap),
                        // 对齐 Web recordCard habit meta（app.js:857）：
                        // 总次数 + 今天 X/2 人完成（按 author 去重）
                        Text(
                          '${r.checks.length} 次用心坚持 · 今天 '
                          '${r.checks.where((c) => c['day'] == today).map((c) => c['author']).toSet().length}/2 人完成',
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                        ),
                        // 对方状态（今天是否已打卡）——双方可见口径
                        if (me != null)
                          for (final u in me.users)
                            if (u.id != myId)
                              Padding(
                                padding: const EdgeInsets.only(top: 2),
                                child: Text(
                                  '${u.name}今天${_checkedToday(r, u.id, today) ? '已打卡 ✓' : '还没打卡'}',
                                  style: theme.textTheme.labelSmall
                                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                                ),
                              ),
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Builder(
                          builder: (buttonContext) {
                            final checked = _checkedToday(r, myId, today);
                            return FilledButton.icon(
                              onPressed: _checking.contains(r.id)
                                  ? null
                                  : () async {
                                      final box = buttonContext
                                          .findRenderObject();
                                      final origin =
                                          box is RenderBox && box.attached
                                          ? box.localToGlobal(
                                              box.size.topCenter(Offset.zero),
                                            )
                                          : null;
                                      setState(() => _checking.add(r.id));
                                      String? err;
                                      try {
                                        err = await ref
                                            .read(
                                              togetherControllerProvider
                                                  .notifier,
                                            )
                                            .checkHabit(
                                              r.id,
                                              onAccepted: () {
                                                if (!mounted || checked ||
                                                    origin == null ||
                                                    !this.context.motionOn) {
                                                  return;
                                                }
                                                _celebrate(origin);
                                              },
                                            );
                                      } finally {
                                        if (mounted) {
                                          setState(
                                            () => _checking.remove(r.id),
                                          );
                                        }
                                      }
                                      if (!mounted) return;
                                      ref
                                          .read(chatToastProvider.notifier)
                                          .show(
                                            err == null
                                                ? '今天也一起向前了一小步'
                                                : '打卡失败：$err',
                                            tone: err == null
                                                ? ChatToastTone.success
                                                : ChatToastTone.error,
                                          );
                                    },
                              icon: Icon(
                                checked
                                    ? Icons.check_circle_rounded
                                    : Icons.circle_outlined,
                                size: 18,
                              ),
                              label: Text(checked ? '今天已打卡' : '今天也一起坚持'),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
            if (st.error != null) ...[
              const SizedBox(height: 10),
              AppErrorText(st.error!),
            ],
          ],
        ),
      ),
      ),
    );
  }

  bool _checkedToday(TogetherRecord r, String author, String today) =>
      r.checks.any((c) => c['author'] == author && c['day'] == today);

  /// 立目标/编辑表单（对齐 Web recordForm habit：title 必填 + content 可选）
  Future<void> _showHabitForm(
      BuildContext context, WidgetRef ref, TogetherRecord? record) async {
    final editing = record != null;
    final b = record?.body ?? const {};
    final titleCtrl = TextEditingController(text: (b['title'] ?? '').toString());
    final contentCtrl = TextEditingController(text: (b['content'] ?? '').toString());
    final formKey = GlobalKey<FormState>();
    // 2.4.1 通则 A：底部表单 sheet。
    await showFormSheet(
      context,
      title: editing ? '编辑目标' : '立个目标',
      saveLabel: editing ? '保存' : '开始坚持',
      cancelLabel: '取消',
      disposables: [titleCtrl, contentCtrl],
      builder: (_) => Form(
        key: formKey,
        child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('目标名称', style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: titleCtrl,
              autofocus: !editing,
              maxLength: 200,
              decoration: filledFieldDecoration(counterText: ''),
              validator: (v) => (v ?? '').trim().isEmpty ? '请填写标题' : null,
            ),
          ]),
          const SizedBox(height: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('补充一些小细节（可选）',
                style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: contentCtrl,
              maxLines: 2,
              maxLength: 20000,
              decoration: filledFieldDecoration(counterText: ''),
            ),
          ]),
        ]),
      ),
      onSave: (closeOk, _) {},
      // 2.4.10：保存走三连变。
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final changes = <String, dynamic>{
          'title': titleCtrl.text.trim(),
          'content': contentCtrl.text.trim(),
        };
        final err = editing
            ? await ref
                .read(togetherControllerProvider.notifier)
                .edit(record.id, 'habit', record.body, changes)
            : await ref
                .read(togetherControllerProvider.notifier)
                .add('habit', changes);
        if (!context.mounted) return false;
        ref.read(chatToastProvider.notifier).show(
            err == null ? (editing ? '已保存' : '目标已立，今天就开始') : '保存失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
  }
}
