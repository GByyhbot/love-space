import 'package:flutter/material.dart';

import 'glass_dialog.dart';

/// 日历主体固定高度（按 6 行月份定死：表头 20 + 间距 8 + 6×40 + 5×4 = 288dp），
/// 5 行月与 6 行月、日/月/年三视图切换均保持零高度跳动。
const double kDirectCalendarBodyHeight = 288.0;
const int kDirectCalendarFixedRows = 6;
const int kDirectCalendarYearColumns = 4;
const int kDirectCalendarMonthColumns = 3;

Future<DateTime?> showDirectDatePicker({
  required BuildContext context,
  required DateTime initialDate,
  required DateTime firstDate,
  required DateTime lastDate,
  String? helpText,
  String? cancelText,
  String? confirmText,
}) {
  return showGlassDialog<DateTime>(
    context: context,
    builder: (_) => DirectDatePicker(
      initialDate: DateUtils.dateOnly(initialDate),
      firstDate: DateUtils.dateOnly(firstDate),
      lastDate: DateUtils.dateOnly(lastDate),
      helpText: helpText,
      cancelText: cancelText,
      confirmText: confirmText,
    ),
  );
}

enum _PickerMode { day, year, month }

/// Web 版日历（static/app.js miniCalHtml + static/style.css .mini-cal）对齐版日期选择器：
/// - 单一顶栏（‹ / YYYY 年 ▾ / M 月 ▾ / ›），不嵌套 Material CalendarDatePicker；
/// - 固定 6 行高度（[kDirectCalendarBodyHeight] = 288dp），翻月/切换年月网格零跳动；
/// - 年份（4 列可上下滚动）与月份（3 列×4 行）均在同高度容器内以行式网格展开；
/// - 周一起始、9px 圆角方格、今天 1.5px 主色描边环、选中日主色实心填充。
class DirectDatePicker extends StatefulWidget {
  const DirectDatePicker({
    super.key,
    required this.initialDate,
    required this.firstDate,
    required this.lastDate,
    this.helpText,
    this.cancelText,
    this.confirmText,
  });

  final DateTime initialDate;
  final DateTime firstDate;
  final DateTime lastDate;
  final String? helpText;
  final String? cancelText;
  final String? confirmText;

  @override
  State<DirectDatePicker> createState() => _DirectDatePickerState();
}

class _DirectDatePickerState extends State<DirectDatePicker> {
  static const List<String> _weekdays = <String>[
    '一',
    '二',
    '三',
    '四',
    '五',
    '六',
    '日',
  ];

  late DateTime _anchor = _bounded(widget.initialDate);
  late DateTime _month = DateTime(_anchor.year, _anchor.month);
  late DateTime? _selected = _anchor;
  _PickerMode _mode = _PickerMode.day;
  final ScrollController _yearCtrl = ScrollController();

  @override
  void dispose() {
    _yearCtrl.dispose();
    super.dispose();
  }

  void _scrollYearIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_yearCtrl.hasClients) return;
      final idx = widget.lastDate.year - _month.year;
      if (idx < 0) return;
      final row = idx ~/ kDirectCalendarYearColumns;
      const rowExtent = 52.0; // 44 tile + 8 gap
      final maxExtent = _yearCtrl.position.maxScrollExtent;
      final target = (row * rowExtent - 88.0).clamp(0.0, maxExtent);
      _yearCtrl.jumpTo(target);
    });
  }

  DateTime _bounded(DateTime date) {
    if (date.isBefore(widget.firstDate)) return widget.firstDate;
    if (date.isAfter(widget.lastDate)) return widget.lastDate;
    return date;
  }

  bool _isAllowed(DateTime day) {
    return !day.isBefore(widget.firstDate) && !day.isAfter(widget.lastDate);
  }

  bool get _canPrevMonth {
    final prevEnd = DateTime(_month.year, _month.month, 0);
    return !prevEnd.isBefore(widget.firstDate);
  }

  bool get _canNextMonth {
    final nextStart = DateTime(_month.year, _month.month + 1, 1);
    return !nextStart.isAfter(widget.lastDate);
  }

  void _goTo(int year, int month, {bool clearSelection = true}) {
    final target = _bounded(DateTime(year, month));
    setState(() {
      _mode = _PickerMode.day;
      if (target.year != _month.year || target.month != _month.month) {
        _anchor = target;
        _month = DateTime(target.year, target.month);
        if (clearSelection) _selected = null;
      }
    });
  }

  void _stepMonth(int delta) {
    final next = DateTime(_month.year, _month.month + delta, 1);
    final clamped = _bounded(next);
    setState(() {
      _mode = _PickerMode.day;
      _month = DateTime(clamped.year, clamped.month);
      if (_selected != null &&
          (_selected!.year != _month.year ||
              _selected!.month != _month.month)) {
        _selected = null;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final localizations = MaterialLocalizations.of(context);

    return GlassDialog(
      title: Text(widget.helpText ?? localizations.datePickerHelpText),
      padding: const EdgeInsets.fromLTRB(14, 16, 14, 10),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 单一顶栏：‹  [YYYY 年 ▾] [M 月 ▾]  ›
            Row(
              children: [
                IconButton(
                  key: const ValueKey('date-picker-prev-month'),
                  tooltip: '上个月',
                  visualDensity: VisualDensity.compact,
                  onPressed: _mode == _PickerMode.day && _canPrevMonth
                      ? () => _stepMonth(-1)
                      : null,
                  icon: const Icon(Icons.chevron_left_rounded, size: 22),
                ),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      TextButton.icon(
                        key: const ValueKey('date-picker-year'),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                          backgroundColor: _mode == _PickerMode.year
                              ? cs.primaryContainer.withValues(alpha: 0.65)
                              : null,
                        ),
                        label: Text(
                          '${_month.year} 年',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        icon: Icon(
                          _mode == _PickerMode.year
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                        ),
                        iconAlignment: IconAlignment.end,
                        onPressed: () {
                          final enteringYear = _mode != _PickerMode.year;
                          setState(() {
                            _mode = enteringYear
                                ? _PickerMode.year
                                : _PickerMode.day;
                          });
                          if (enteringYear) _scrollYearIntoView();
                        },
                      ),
                      const SizedBox(width: 2),
                      TextButton.icon(
                        key: const ValueKey('date-picker-month'),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                          backgroundColor: _mode == _PickerMode.month
                              ? cs.primaryContainer.withValues(alpha: 0.65)
                              : null,
                        ),
                        label: Text(
                          '${_month.month} 月',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        icon: Icon(
                          _mode == _PickerMode.month
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                        ),
                        iconAlignment: IconAlignment.end,
                        onPressed: () => setState(() {
                          _mode = _mode == _PickerMode.month
                              ? _PickerMode.day
                              : _PickerMode.month;
                        }),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('date-picker-next-month'),
                  tooltip: '下个月',
                  visualDensity: VisualDensity.compact,
                  onPressed: _mode == _PickerMode.day && _canNextMonth
                      ? () => _stepMonth(1)
                      : null,
                  icon: const Icon(Icons.chevron_right_rounded, size: 22),
                ),
              ],
            ),
            const SizedBox(height: 6),
            // 固定 6 行高度的主体槽位：外包柔和晶面托底（阻隔底层照片数字穿帮），
            // 内层 date-picker-body 严格维持 kDirectCalendarBodyHeight 零跳动。
            DecoratedBox(
              decoration: BoxDecoration(
                color: (theme.brightness == Brightness.dark
                        ? cs.surfaceContainerHigh
                        : Colors.white)
                    .withValues(alpha: theme.brightness == Brightness.dark ? 0.68 : 0.72),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: (theme.brightness == Brightness.dark
                          ? Colors.white
                          : Colors.white)
                      .withValues(alpha: theme.brightness == Brightness.dark ? 0.14 : 0.85),
                  width: 1.0,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: SizedBox(
                  key: const ValueKey('date-picker-body'),
                  height: kDirectCalendarBodyHeight,
                  child: switch (_mode) {
                    _PickerMode.day => _buildDayGrid(theme, cs),
                    _PickerMode.year => _buildYearGrid(theme, cs),
                    _PickerMode.month => _buildMonthGrid(theme, cs),
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(widget.cancelText ?? localizations.cancelButtonLabel),
        ),
        TextButton(
          onPressed: _selected == null
              ? null
              : () => Navigator.pop(context, _selected),
          child: Text(widget.confirmText ?? localizations.okButtonLabel),
        ),
      ],
    );
  }

  Widget _buildDayGrid(ThemeData theme, ColorScheme cs) {
    final today = DateUtils.dateOnly(DateTime.now());
    final daysInMonth = DateUtils.getDaysInMonth(_month.year, _month.month);
    // 周一为首列（DateTime.monday == 1 -> offset 0），对齐 Web miniCalHtml
    final leadingBlanks = DateTime(_month.year, _month.month, 1).weekday - 1;

    return Column(
      key: const ValueKey('date-picker-grid'),
      children: [
        SizedBox(
          height: 20,
          child: Row(
            children: [
              for (final w in _weekdays)
                Expanded(
                  child: Center(
                    child: Text(
                      w,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        // 固定渲染 6 行（5 行月第 6 行留空不缩高），彻底消除翻月高度跳动
        for (var row = 0; row < kDirectCalendarFixedRows; row++)
          Padding(
            padding: EdgeInsets.only(top: row == 0 ? 0 : 4),
            child: SizedBox(
              height: 40,
              child: Row(
                children: [
                  for (var col = 0; col < 7; col++)
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(left: col == 0 ? 0 : 4),
                        child: () {
                          final dayNum = row * 7 + col - leadingBlanks + 1;
                          if (dayNum < 1 || dayNum > daysInMonth) {
                            return const SizedBox.shrink();
                          }
                          final day = DateTime(
                            _month.year,
                            _month.month,
                            dayNum,
                          );
                          final allowed = _isAllowed(day);
                          final isToday = DateUtils.isSameDay(day, today);
                          final isSelected = _selected != null &&
                              DateUtils.isSameDay(day, _selected);
                          return Material(
                            color: Colors.transparent,
                            child: InkWell(
                              key: ValueKey('date-picker-day-$dayNum'),
                              borderRadius: BorderRadius.circular(9),
                              onTap: allowed
                                  ? () => setState(() => _selected = day)
                                  : null,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 140),
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? cs.primary
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(9),
                                  border: isToday && !isSelected
                                      ? Border.all(
                                          color: cs.primary,
                                          width: 1.5,
                                        )
                                      : null,
                                ),
                                child: Text(
                                  '$dayNum',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: isSelected || isToday
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: isSelected
                                        ? cs.onPrimary
                                        : allowed
                                            ? (isToday
                                                  ? cs.primary
                                                  : cs.onSurface)
                                            : cs.onSurface.withValues(
                                                alpha: 0.28,
                                              ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        }(),
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// 年份 4 列行式网格（可上下滚动），与日历圆角方格风格统一。
  Widget _buildYearGrid(ThemeData theme, ColorScheme cs) {
    final years = <int>[
      for (var y = widget.lastDate.year; y >= widget.firstDate.year; y--) y,
    ];
    final rowCount =
        (years.length + kDirectCalendarYearColumns - 1) ~/
        kDirectCalendarYearColumns;
    final dark = theme.brightness == Brightness.dark;
    return SingleChildScrollView(
      key: const ValueKey('date-picker-year-grid'),
      controller: _yearCtrl,
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        children: [
          for (var r = 0; r < rowCount; r++)
            Padding(
              padding: EdgeInsets.only(top: r == 0 ? 0 : 8),
              child: Row(
                children: [
                  for (var c = 0; c < kDirectCalendarYearColumns; c++)
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(left: c == 0 ? 0 : 8),
                        child: () {
                          final idx = r * kDirectCalendarYearColumns + c;
                          if (idx >= years.length) {
                            return const SizedBox(height: 44);
                          }
                          final y = years[idx];
                          final selected = y == _month.year;
                          return Material(
                            color: Colors.transparent,
                            child: InkWell(
                              key: Key('selection-$y'),
                              borderRadius: BorderRadius.circular(9),
                              onTap: () => _goTo(y, _month.month),
                              child: Container(
                                height: 44,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: selected
                                      ? cs.primary
                                      : (dark
                                          ? Colors.white.withValues(alpha: 0.08)
                                          : cs.surfaceContainerHighest
                                              .withValues(alpha: 0.52)),
                                  borderRadius: BorderRadius.circular(9),
                                  border: selected
                                      ? null
                                      : Border.all(
                                          color: dark
                                              ? Colors.white.withValues(
                                                  alpha: 0.14,
                                                )
                                              : cs.outlineVariant.withValues(
                                                  alpha: 0.36,
                                                ),
                                          width: 0.9,
                                        ),
                                ),
                                child: Text(
                                  '$y',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: selected
                                        ? cs.onPrimary
                                        : cs.onSurface,
                                  ),
                                ),
                              ),
                            ),
                          );
                        }(),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 月份 3 列 × 4 行式网格，严格按当前年份的 firstDate..lastDate 禁用越界月。
  Widget _buildMonthGrid(ThemeData theme, ColorScheme cs) {
    final dark = theme.brightness == Brightness.dark;
    final firstMonth =
        _month.year == widget.firstDate.year ? widget.firstDate.month : 1;
    final lastMonth =
        _month.year == widget.lastDate.year ? widget.lastDate.month : 12;
    return Column(
      key: const ValueKey('date-picker-month-grid'),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var r = 0; r < 4; r++)
          Padding(
            padding: EdgeInsets.only(top: r == 0 ? 0 : 10),
            child: Row(
              children: [
                for (var c = 0; c < kDirectCalendarMonthColumns; c++)
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(left: c == 0 ? 0 : 10),
                      child: () {
                        final m = r * kDirectCalendarMonthColumns + c + 1;
                        final allowed = m >= firstMonth && m <= lastMonth;
                        final selected = m == _month.month;
                        return Material(
                          color: Colors.transparent,
                          child: InkWell(
                            key: Key('selection-$m'),
                            borderRadius: BorderRadius.circular(9),
                            onTap: allowed ? () => _goTo(_month.year, m) : null,
                            child: Container(
                              height: 52,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: selected
                                    ? cs.primary
                                    : (dark
                                        ? Colors.white.withValues(
                                            alpha: allowed ? 0.08 : 0.03,
                                          )
                                        : cs.surfaceContainerHighest.withValues(
                                            alpha: allowed ? 0.52 : 0.22,
                                          )),
                                borderRadius: BorderRadius.circular(9),
                                border: selected
                                    ? null
                                    : Border.all(
                                        color: dark
                                            ? Colors.white.withValues(
                                                alpha: allowed ? 0.14 : 0.06,
                                              )
                                            : cs.outlineVariant.withValues(
                                                alpha: allowed ? 0.36 : 0.16,
                                              ),
                                        width: 0.9,
                                      ),
                              ),
                              child: Text(
                                '$m 月',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: selected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: selected
                                      ? cs.onPrimary
                                      : allowed
                                          ? cs.onSurface
                                          : cs.onSurface.withValues(alpha: 0.28),
                                ),
                              ),
                            ),
                          ),
                        );
                      }(),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
