/// 数据看板（条目 6 · 可选段 E，只读）：
/// 契约 /api/dashboard（app/main.py:2082 实读）；呈现口径逐字对齐
/// Web dashboardPage（app.js:1303）：四联卡（在一起/共同记录/照片/互动）
/// → 最近一年柱状（12 月旧→新，峰高归一，≥4% 下限）+ 愿望进度
/// → 记录构成 / 心情分布（数量降序，条宽按占比）→ 互动小结。
/// 🔴 只读：数字与 Web 完全同源（服务端已按可见性过滤），无任何写路径。
library;

import '../shell/glass_page_scaffold.dart';
import '../../core/ui/apple_ui.dart' show ApplePageBackground;
import 'package:flutter/material.dart';

import '../../core/ui/growing_bar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/together/together_data.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/progress.dart';
import '../../core/ui/pressable_scale.dart';

class DashboardPage extends ConsumerStatefulWidget {
  const DashboardPage({super.key});
  @override
  ConsumerState<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends ConsumerState<DashboardPage> {
  DashboardData? _data;
  bool _loading = false;
  int _loadSeq = 0;
  String? _selectedMonth;
  String? _error;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  Future<void> _load() async {
    if (!mounted) return;
    final seq = ++_loadSeq;
    setState(() => _loading = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/dashboard');
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _data = parseDashboard(api.readPayload<Map>(r));
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _error = api.errorDetail(e);
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final d = _data;

    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '数据看板',
      body: RefreshIndicator(
        onRefresh: _load,
        edgeOffset: glassPageTopInset(context),
        child: ListView(
          padding: EdgeInsets.fromLTRB(
              16, glassPageTopInset(context) + 12, 16, Spacing.pageBottom),
          children: [
            Text('我们的点点滴滴，都在这里。',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 12),
            if (_loading && d == null)
              // G16 收编：统一 spinner 包装（原 Padding(32) 散形态）
              const AppProgress()
            else if (d != null) ...[
              _statGrid(theme, [
                ('在一起', d.daysTogether == null ? '—' : '${d.daysTogether}', '天'),
                ('共同记录', '${d.total}', '条'),
                ('照片', '${d.photos}', '张'),
                ('互动', '${(d.likes) + (d.comments)}', '次'),
              ]),
              const SizedBox(height: 12),
              _card(theme, '📖 最近一年', [
                if (d.months.isEmpty)
                  _meta(theme, '还没有记录，写下第一条就会出现在这里。')
                else
                  _monthBars(theme, d.months),
                const SizedBox(height: Spacing.gap),
                Text('每个月写下的记录条数',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: cs.onSurfaceVariant)),
              ]),
              const SizedBox(height: 12),
              _card(theme, '💗 愿望进度', [
                if (d.wishesTotal == 0)
                  _meta(theme, '还没有共同愿望，去许一个吧。')
                else ...[
                  _metaRich(theme, '已实现 ', '${d.wishesDone}',
                      ' / ${d.wishesTotal} 个共同愿望'),
                  const SizedBox(height: Spacing.gap),
                  _bar(theme, d.wishesDone / d.wishesTotal, tall: true),
                  const SizedBox(height: Spacing.gap),
                  // Web：wp = wn ? Math.round(wd/wn*100) : 0
                  Text(
                      '完成度 ${(d.wishesDone / d.wishesTotal * 100).round()}%',
                      style: theme.textTheme.labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant)),
                ],
              ]),
              const SizedBox(height: 12),
              _card(theme, '记录构成', [
                if (d.kindRows.isEmpty)
                  _meta(theme, '还没有记录。')
                else
                  for (final (k, n) in d.kindRows)
                    _statRow(theme,
                        kindLabel[k] ?? k, n / (d.total == 0 ? 1 : d.total), '$n'),
              ]),
              const SizedBox(height: 12),
              _card(theme, '心情分布', [
                if (d.moodRows.isEmpty)
                  _meta(theme, '还没有心情记录。')
                else
                  _moodRows(theme, d.moodRows),
              ]),
              const SizedBox(height: 12),
              _card(theme, '💬 互动小结', [
                _statGrid(theme, [
                  ('喜欢', '${d.likes}', '次'),
                  ('留言与评论', '${d.comments}', '条'),
                ], two: true),
                const SizedBox(height: Spacing.gap),
                Text(
                    '私密日记、草稿与定时惊喜只统计你自己的，另一半看不到；这里的数字只包含你能看到的内容。',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: cs.onSurfaceVariant)),
              ]),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              // 首拉失败 → 可重试错误态；已出数据后的局部刷新失败维持行内文本
              if (d == null)
                AppErrorView(detail: _error!, onRetry: _load)
              else
                AppErrorText(_error!, textAlign: TextAlign.center),
            ],
          ],
        ),
      ),
      ),
    );
  }

  // ── 通用小件 ──────────────────────────────────────────────

  Widget _statGrid(ThemeData theme, List<(String, String, String)> items,
      {bool two = false}) {
    return Row(children: [
      for (final (label, value, unit) in items)
        Expanded(
          child: Card(
            margin: EdgeInsetsDirectional.only(
                end: items.last == (label, value, unit) ? 0 : 8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
              child: Column(children: [
                Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                const SizedBox(height: 4),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      // 数字美化（2.4.7 乙组）：headlineSmall + 主题色 + 加粗，
                      // 文本内容/统计口径不变。
                      Text(value,
                          style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: theme.colorScheme.primary)),
                      const SizedBox(width: 2),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(unit,
                            style: theme.textTheme.labelSmall
                                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                      ),
                    ],
                  ),
                ),
              ]),
            ),
          ),
        ),
    ]);
  }

  Widget _card(ThemeData theme, String title, List<Widget> children) {
    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.large),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.cardPad),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: theme.textTheme.titleMedium),
          const SizedBox(height: 10),
          ...children,
        ]),
      ),
    );
  }

  Widget _meta(ThemeData theme, String text) => Text(text,
      style: theme.textTheme.bodySmall
          ?.copyWith(color: theme.colorScheme.onSurfaceVariant));

  Widget _metaRich(
      ThemeData theme, String a, String strong, String b) {
    return Text.rich(TextSpan(text: a, style: theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant), children: [
      TextSpan(text: strong,
          style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.bold,
              color: theme.colorScheme.onSurface)),
      TextSpan(text: b,
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
    ]));
  }

  /// 最近一年柱状（Web：height=max(4, round(count/peak*100))%）
  Widget _monthBars(ThemeData theme, List<MonthCount> months) {
    final cs = theme.colorScheme;
    final peak = months.fold<int>(1, (s, m) => m.count > s ? m.count : s);
    final selected = months.where((m) => m.month == _selectedMonth).firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (selected != null)
          Align(
            alignment: Alignment.centerRight,
            child: Chip(label: Text('${selected.month} · ${selected.count} 条记录')),
          ),
        SizedBox(
          height: 132,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            for (final (i, m) in months.indexed)
              Expanded(
                child: PressableScale(
                  onTap: () => setState(() => _selectedMonth = m.month),
                  child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: GrowingBarCount(m.count, style: theme.textTheme.labelSmall),
                    ),
                    GrowingBar(
                      index: i,
                      child: Container(
                        height: 76.0 * (m.count / peak).clamp(0.04, 1.0),
                        width: 14,
                        decoration: BoxDecoration(
                          color: m.count == peak ? cs.primary : cs.secondaryContainer,
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        '${int.tryParse(m.month.substring(5, 7)) ?? ''}月',
                        maxLines: 1,
                        style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ]),
                ),
              ),
          ]),
        ),
      ],
    );
  }

  Widget _bar(ThemeData theme, double ratio, {bool tall = false}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Stack(children: [
        Container(
          height: tall ? 12 : 8,
          color: theme.colorScheme.surfaceContainerHighest,
        ),
        FractionallySizedBox(
          widthFactor: ratio.clamp(0.0, 1.0),
          child: Container(
            height: tall ? 12 : 8,
            color: theme.colorScheme.primary,
          ),
        ),
      ]),
    );
  }

  Widget _statRow(ThemeData theme, String label, double ratio, String n) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(children: [
        SizedBox(width: 72, child: Text(label, style: theme.textTheme.bodySmall)),
        const SizedBox(width: 8),
        Expanded(child: _bar(theme, ratio)),
        const SizedBox(width: 8),
        Text(n, style: theme.textTheme.bodySmall
            ?.copyWith(fontWeight: FontWeight.bold)),
      ]),
    );
  }

  Widget _moodRows(ThemeData theme, List<(String, int)> rows) {
    final peak = rows.fold<int>(1, (s, r) => r.$2 > s ? r.$2 : s);
    final cs = theme.colorScheme;
    return Column(children: [
      for (final (emoji, n) in rows)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            // 心情表情浅底圆角方形底座 28（2.4.7 乙组，与甲组心情底座同语言）。
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                  color: cs.tertiary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8)),
              alignment: Alignment.center,
              child: Text(emoji, style: const TextStyle(fontSize: 14)),
            ),
            const SizedBox(width: 8),
            Expanded(child: _bar(theme, n / peak)),
            const SizedBox(width: 8),
            Text('$n', style: theme.textTheme.bodySmall
                ?.copyWith(fontWeight: FontWeight.bold)),
          ]),
        ),
    ]);
  }
}
