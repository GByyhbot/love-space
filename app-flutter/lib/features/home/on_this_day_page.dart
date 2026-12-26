/// /on-this-day 二级页（2.4.3 第 1 项）：历史上的今天。
/// 首页历史卡 context.push 进入；按年份分组倒序全量列出往年今日记录
/// （is_today 组不列——显隐与内容都只认「往年今日」口径）；条目为展示
/// 精简版（作者头像/日期行/正文摘要/首图缩略），点击弹「记录故事」弹层
/// （复用详情呈现与互动逻辑层，不新造详情页）；空态统一空状态组件，
/// 直达路由（卡隐藏后理论不可达）不崩。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart' show WebTopIconButton;
import '../../core/api/api_client.dart' show Record;
import '../../core/chat/chat_models.dart' show ChatMedia;
import '../../core/theme/tokens.dart';
import '../../core/timeline/timeline_data.dart';
import '../../core/ui/avatar_media.dart';
import '../../core/ui/empty_view.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/progress.dart';
import '../auth/auth_state.dart';
import '../chat/media_bubble_widgets.dart' show MediaImageView;
import '../timeline/record_story_sheet.dart';
import 'home_cards.dart';

class OnThisDayPage extends ConsumerStatefulWidget {
  const OnThisDayPage({super.key});

  @override
  ConsumerState<OnThisDayPage> createState() => _OnThisDayPageState();
}

class _OnThisDayPageState extends ConsumerState<OnThisDayPage> {
  DateTime? _selectedDate;

  String? get _selectedMd {
    final d = _selectedDate;
    if (d == null) return null;
    final mm = d.month.toString().padLeft(2, '0');
    final dd = d.day.toString().padLeft(2, '0');
    return '$mm-$dd';
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDate ?? now,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(now.year + 1, 12, 31),
      helpText: '选择要回看的日期',
    );
    if (picked == null || !mounted) return;
    setState(() => _selectedDate = picked);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final me = ref.watch(authProvider.notifier).me;
    final selected = _selectedDate;
    final md = _selectedMd;
    final groups = md == null
        ? ref.watch(onThisDayProvider)
        : ref.watch(onThisDayForProvider(md));
    final topInset = glassPageTopInset(context);
    final title = selected == null
        ? '历史上的今天'
        : '历史上的 ${selected.month} 月 ${selected.day} 日';

    Widget emptyState(String hint) => Padding(
          padding: EdgeInsets.only(top: topInset),
          child: Align(
            alignment: Alignment.topCenter,
            child: SingleChildScrollView(
              child: AppEmptyView(
                icon: Icons.history_rounded,
                title: selected == null
                    ? '往年的今天还没有记录'
                    : '这一天还没有回忆',
                hint: hint,
              ),
            ),
          ),
        );

    Widget failed() => Padding(
          padding: EdgeInsets.only(top: topInset),
          child: SingleChildScrollView(
            child: AppErrorView(
              detail: '回忆加载失败，请稍后重试。',
              onRetry: () {
                if (md == null) {
                  ref.invalidate(onThisDayProvider);
                } else {
                  ref.invalidate(onThisDayForProvider(md));
                }
              },
            ),
          ),
        );

    return GlassPageScaffold(
      // automaticallyImplyLeading 不关：AppBar 返回按钮 + 系统手势双路径。
      title: title,
      actions: [
        if (selected != null)
          WebTopIconButton(
            icon: Icons.today_rounded,
            tooltip: '回到今天',
            onPressed: () => setState(() => _selectedDate = null),
          ),
        WebTopIconButton(
          icon: Icons.calendar_month_rounded,
          tooltip: '选择其他日期',
          onPressed: _pickDate,
        ),
      ],
      body: groups.when(
        loading: () => Padding(
          padding: EdgeInsets.only(top: topInset),
          child: const AppProgress(),
        ),
        error: (_, _) => failed(),
        data: (list) {
          if (list == null) return failed();
          final entries = selected == null
              ? pastTodayItems(list)
              : [
                  for (final g in list)
                    for (final r in g.items) (g, r),
                ];
          if (entries.isEmpty) {
            return emptyState('这一天的回忆，正在被我们一起写下。');
          }
          // 响应已按年份倒序；同一年内保持服务端顺序（created 升序）。
          final byYear = <int, List<Record>>{};
          for (final (g, r) in entries) {
            byYear.putIfAbsent(g.year, () => []).add(r);
          }
          final suffix = selected == null
              ? '的今天'
              : '的 ${selected.month} 月 ${selected.day} 日';
          return ListView(
            padding: EdgeInsets.fromLTRB(
                16, topInset + 12, 16, Spacing.pageBottom),
            children: [
              for (final year in byYear.keys) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text('$year 年$suffix',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      )),
                ),
                for (final r in byYear[year]!)
                  MemoryRecordTile(
                    record: r,
                    me: me,
                    onTap: me == null
                        ? null
                        : () => showRecordStorySheet(context,
                            record: r, me: me),
                  ),
                const SizedBox(height: 14),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// 条目精简卡：作者头像 + 日期行 + 正文摘要（title||content 单行）+ 首图缩略。
class MemoryRecordTile extends StatelessWidget {
  const MemoryRecordTile({
    super.key, required this.record, required this.me, this.onTap, this.prefix,
  });

  final String? prefix;

  final Record record;
  final MeData? me;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final author = me?.byId(record.author) ??
        const SpaceUser(id: '', name: '?', username: '');
    final images = record.media
        .whereType<Map>()
        .map((m) => ChatMedia.fromJson(m.cast<String, dynamic>()))
        .where((m) => m.mime.startsWith('image/'))
        .toList();
    final text = ((record.body['title'] ?? record.body['content'] ?? '')
            .toString())
        .replaceAll(RegExp(r'\s+'), ' ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.card),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest
                .withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(AppRadius.card),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: Row(children: [
            AvatarMedia(
                avatarId: author.avatar, name: author.name, radius: 15),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min, children: [
                Row(children: [
                  Flexible(
                    child: Text(author.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge),
                  ),
                  const SizedBox(width: 8),
                  Text(
                      postHeaderDate(
                          bodyDate: record.body['date']?.toString() ?? '',
                          created: record.created),
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                ]),
                const SizedBox(height: 2),
                Text(
                    [if (prefix != null) prefix, if (text.isNotEmpty) text
                    else if (prefix == null) '一份回忆'].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall),
              ]),
            ),
            if (images.isNotEmpty) ...[
              const SizedBox(width: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  width: 48,
                  height: 48,
                  child: MediaImageView(mid: images.first.id),
                ),
              ),
            ] else if (record.body['song'] is Map) ...[
              // 2.4.12 条目二：OTD 精简卡只给音符角标；点开故事弹层看完整歌曲卡
              const SizedBox(width: 10),
              Icon(Icons.music_note_rounded, size: 32,
                  color: theme.colorScheme.primary),
            ],
          ]),
        ),
      ),
    );
  }
}
