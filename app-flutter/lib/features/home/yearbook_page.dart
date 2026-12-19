/// /yearbook 二级页（2.4.3 第 2 项）：今年的我们。
/// 首页年报卡 context.push 进入；内容逐块对齐 Web 年报（app.js:1064-1083
/// yearbookBody），口径全部来自 /api/yearbook 服务端聚合（App 不自算）：
/// ①四格统计（条记录/张照片/天心情 mood_days/个心愿 wishes_done）；
/// ②facts 花名册（>0 / streak>1 才显示）；
/// ③年度关键词 Top8（字号按出现次数比例）；
/// ④心情 Top3  ⑤亮点统计（>0 才显示）。
/// 年份=服务端响应 year 字段（无写死年份常量）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/json_number.dart';
import '../shell/glass_page_scaffold.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/together/together_data.dart' show kindLabel;
import '../../core/ui/apple_ui.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/progress.dart';
import '../shell/web_chrome.dart' show webSerifStyle;
import '../timeline/memories_page.dart' show openAnnualMemories;
import 'home_cards.dart';

/// Web WEEKDAY_LABEL（app.js 顶部）：0=周一 … 6=周日。
const _weekdayLabel = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

class YearbookPage extends ConsumerWidget {
  const YearbookPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final yb = ref.watch(yearbookProvider);

    Widget failed() => Padding(
          padding: EdgeInsets.only(top: glassPageTopInset(context)),
          child: SingleChildScrollView(
            child: AppErrorView(
              detail: '年报暂时打不开',
              onRetry: () => ref.invalidate(yearbookProvider),
            ),
          ),
        );

    return GlassPageScaffold(
      title: '今年的我们',
      actions: [
        IconButton(
          tooltip: '双人年度回忆',
          icon: const Icon(Icons.auto_stories_outlined),
          onPressed: () => openAnnualMemories(context),
        ),
      ],
      body: yb.when(
          loading: () => Padding(
            padding: EdgeInsets.only(top: glassPageTopInset(context)),
            child: const AppProgress(),
          ),
          error: (_, _) => failed(),
          data: (data) {
            if (data == null) return failed();
            final k = data.byKind;
            // ⑤亮点统计（Web highlights：>0 才显示）
            final highlights = <(IconData, AppleIconTone, String, num)>[
              if ((k['post'] ?? 0) > 0)
                (
                  Icons.auto_stories_rounded,
                  AppleIconTone.rose,
                  '时光动态',
                  k['post'] ?? 0
                ),
              if (data.photos > 0)
                (Icons.photo_library_rounded, AppleIconTone.sky, '收藏照片',
                    data.photos),
              if (data.moods > 0)
                (Icons.wb_sunny_rounded, AppleIconTone.amber, '心情记录',
                    data.moods),
              if (data.wishesDone > 0)
                (Icons.auto_awesome_rounded, AppleIconTone.purple, '完成心愿',
                    data.wishesDone),
              if (data.anniversaries > 0)
                (Icons.event_available_rounded, AppleIconTone.coral, '纪念日',
                    data.anniversaries),
            ];
            // ②facts 花名册（Web facts：逐项>0 / streak>1 才显示）
            final facts = <(IconData, AppleIconTone, String, String)>[
              if (data.activeDays > 0)
                (
                  Icons.calendar_today_rounded,
                  AppleIconTone.blue,
                  '记录下来的日子',
                  '${data.activeDays} 天'
                ),
              if (data.streak > 1)
                (
                  Icons.local_fire_department_rounded,
                  AppleIconTone.coral,
                  '最长连续记录',
                  '${data.streak} 天'
                ),
              if (data.bestMonth != null)
                (
                  Icons.date_range_rounded,
                  AppleIconTone.purple,
                  '最勤快的一个月',
                  '${data.bestMonth!['month']} 月 · ${data.bestMonth!['count']} 条',
                ),
              if (jsonNumber(data.bestWeekday?['weekday']) != null)
                (
                  Icons.event_note_rounded,
                  AppleIconTone.teal,
                  '最活跃的一天',
                  '${_weekdayLabel[jsonNumber(data.bestWeekday!['weekday'])!.toInt() % 7]} · ${data.bestWeekday!['count']} 条',
                ),
              if (data.topKind != null &&
                  kindLabel[data.topKind!['kind']] != null)
                (
                  Icons.push_pin_rounded,
                  AppleIconTone.amber,
                  '记得最多',
                  '${kindLabel[data.topKind!['kind']]} ${data.topKind!['count']} 条',
                ),
              if (data.interactions > 0)
                (
                  Icons.favorite_rounded,
                  AppleIconTone.rose,
                  '收到的回应',
                  '${data.interactions} 次赞与评论'
                ),
            ];
            final words = data.words.take(8).toList();
            final maxWord = words
                .map((w) => jsonNumber(w['n'])?.toInt() ?? 0)
                .fold(1, (a, b) => a > b ? a : b);
            final moods = data.moodTop
                .where((m) => (jsonNumber(m['n'])?.toInt() ?? 0) > 0)
                .toList();

            return ListView(
              padding: EdgeInsets.fromLTRB(
                  16,
                  glassPageTopInset(context) + 12,
                  16,
                  Spacing.pageBottom),
              children: [
                // ① 顶部年度四格玻璃卡
                _heroSummaryCard(context, theme, cs, dark, data),
                if (data.total == 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 14),
                    child: LiquidGlassCard(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 28),
                      child: Column(
                        children: [
                          const AppleIconBadge(
                            icon: Icons.auto_stories_rounded,
                            tone: AppleIconTone.rose,
                            size: 46,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '这一年，还在慢慢写下我们的故事…',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else ...[
                  if (facts.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    _sectionCard(
                      context,
                      theme,
                      cs,
                      dark,
                      title: '时光足迹',
                      child: Column(
                        children: [
                          for (var i = 0; i < facts.length; i++) ...[
                            if (i > 0)
                              Divider(
                                height: 18,
                                thickness: 0.6,
                                color:
                                    cs.outlineVariant.withValues(alpha: 0.45),
                              ),
                            _metricRow(
                              theme,
                              cs,
                              icon: facts[i].$1,
                              tone: facts[i].$2,
                              label: facts[i].$3,
                              value: facts[i].$4,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                  if (words.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    _sectionCard(
                      context,
                      theme,
                      cs,
                      dark,
                      title: '这一年常写的字',
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < words.length; i++)
                            _wordPill(theme, cs, dark, words[i], maxWord,
                                highlight: i < 2),
                        ],
                      ),
                    ),
                  ],
                  if (moods.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    _sectionCard(
                      context,
                      theme,
                      cs,
                      dark,
                      title: '最常出现的心情',
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (final m in moods)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: dark
                                    ? cs.surfaceContainerHighest
                                        .withValues(alpha: 0.55)
                                    : cs.primaryContainer
                                        .withValues(alpha: 0.35),
                                borderRadius:
                                    BorderRadius.circular(AppRadius.pill),
                                border: Border.all(
                                  color: cs.primary
                                      .withValues(alpha: dark ? 0.25 : 0.16),
                                  width: 0.8,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text('${m['emoji']}',
                                      style: const TextStyle(fontSize: 18)),
                                  const SizedBox(width: 6),
                                  Text(
                                    '${jsonNumber(m['n'])?.toInt() ?? 0} 次',
                                    style: tabularStyle(
                                      theme.textTheme.labelMedium?.copyWith(
                                        color: cs.onSurfaceVariant,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  if (highlights.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    _sectionCard(
                      context,
                      theme,
                      cs,
                      dark,
                      title: '这一年的点滴',
                      child: Column(
                        children: [
                          for (var i = 0; i < highlights.length; i++) ...[
                            if (i > 0)
                              Divider(
                                height: 18,
                                thickness: 0.6,
                                color:
                                    cs.outlineVariant.withValues(alpha: 0.45),
                              ),
                            _metricRow(
                              theme,
                              cs,
                              icon: highlights[i].$1,
                              tone: highlights[i].$2,
                              label: highlights[i].$3,
                              value: '${highlights[i].$4}',
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],
              ],
            );
          },
        ),
    );
  }

  Widget _heroSummaryCard(
    BuildContext context,
    ThemeData theme,
    ColorScheme cs,
    bool dark,
    Yearbook data,
  ) {
    final rimColor = Color.alphaBlend(
      dark
          ? Colors.white.withValues(alpha: 0.12)
          : cs.primary.withValues(alpha: 0.25),
      cs.outlineVariant.withValues(alpha: dark ? 0.45 : 0.60),
    );
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.large),
        border: Border.all(color: rimColor, width: 1),
        color: dark
            ? cs.surfaceContainerHigh.withValues(alpha: 0.82)
            : cs.surface.withValues(alpha: 0.94),
        boxShadow: appleCardShadows(dark),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.large),
        child: Stack(
          children: [
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: <Color>[
                      cs.primary.withValues(alpha: dark ? 0.20 : 0.12),
                      cs.secondary.withValues(alpha: dark ? 0.08 : 0.05),
                      Colors.transparent,
                    ],
                    stops: const [0.0, 0.55, 1.0],
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: cs.primary
                              .withValues(alpha: dark ? 0.24 : 0.12),
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.auto_stories_rounded,
                                size: 14, color: cs.primary),
                            const SizedBox(width: 5),
                            Text(
                              '${data.year} 年度回忆',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: cs.primary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _stat(theme, cs, '${data.total}', '条记录'),
                        _statDivider(cs),
                        _stat(theme, cs, '${data.photos}', '张照片'),
                        _statDivider(cs),
                        _stat(theme, cs, '${data.moodDays}', '天心情'),
                        _statDivider(cs),
                        _stat(theme, cs, '${data.wishesDone}', '个心愿（已完成）'),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _statDivider(ColorScheme cs) => VerticalDivider(
        width: 12,
        thickness: 0.6,
        indent: 4,
        endIndent: 4,
        color: cs.outlineVariant.withValues(alpha: 0.45),
      );

  Widget _sectionCard(
    BuildContext context,
    ThemeData theme,
    ColorScheme cs,
    bool dark, {
    required String title,
    required Widget child,
  }) {
    return LiquidGlassCard(
      padding: const EdgeInsets.all(Spacing.cardPad),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }

  Widget _metricRow(
    ThemeData theme,
    ColorScheme cs, {
    required IconData icon,
    required AppleIconTone tone,
    required String label,
    required String value,
  }) {
    return Row(
      children: [
        AppleIconBadge(icon: icon, tone: tone, size: 32),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          value,
          style: tabularStyle(
            theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
            ),
          ),
        ),
      ],
    );
  }

  Widget _wordPill(
    ThemeData theme,
    ColorScheme cs,
    bool dark,
    Map<String, dynamic> w,
    int maxWord, {
    required bool highlight,
  }) {
    final count = jsonNumber(w['n'])?.toInt() ?? 0;
    final ratio = maxWord > 0 ? count / maxWord : 0.0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: highlight
            ? cs.primary.withValues(alpha: dark ? 0.24 : 0.12)
            : cs.surfaceContainerHighest.withValues(alpha: dark ? 0.55 : 0.72),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(
          color: highlight
              ? cs.primary.withValues(alpha: dark ? 0.36 : 0.24)
              : cs.outlineVariant.withValues(alpha: 0.45),
          width: 0.8,
        ),
      ),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '${w['w']}',
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 12 + (ratio * 7).round().toDouble(),
                fontWeight: FontWeight.w600,
                color: highlight ? cs.primary : cs.onSurface,
              ),
            ),
            TextSpan(
              text: ' $count',
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _stat(ThemeData theme, ColorScheme cs, String num, String label) =>
      Expanded(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                num,
                maxLines: 1,
                style: webSerifStyle(
                  26,
                  color: cs.primary,
                  fontWeight: FontWeight.w700,
                  height: 1.1,
                ).copyWith(fontFeatures: AppType.tabularFeatures),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              label,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
}
