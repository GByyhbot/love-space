import 'package:flutter/material.dart';

import 'selection_sheet.dart';

Future<DateTime?> showDirectDatePicker({
  required BuildContext context,
  required DateTime initialDate,
  required DateTime firstDate,
  required DateTime lastDate,
  String? helpText,
  String? cancelText,
  String? confirmText,
}) {
  return showDialog<DateTime>(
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

/// Web 版日历（static/app.js miniCalHtml + static/style.css .mini-cal）对齐版日期选择器：
/// 单一顶栏（‹ / 年份直选 / 月份直选 / ›），不再嵌套 Material CalendarDatePicker，
/// 彻底消除两套重叠选年路径；周一至周日七列圆角方格（9px 圆角），今天 1.5px 描边环，
/// 选中日主色实心填充，严格遵守 firstDate..lastDate 可选范围。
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
    if (target.year == _month.year && target.month == _month.month) return;
    setState(() {
      _anchor = target;
      _month = DateTime(target.year, target.month);
      if (clearSelection) _selected = null;
    });
  }

  void _stepMonth(int delta) {
    final next = DateTime(_month.year, _month.month + delta, 1);
    final clamped = _bounded(next);
    setState(() {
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
    final first = widget.firstDate;
    final last = widget.lastDate;
    final today = DateUtils.dateOnly(DateTime.now());
    final firstMonth = _month.year == first.year ? first.month : 1;
    final lastMonth = _month.year == last.year ? last.month : 12;

    final daysInMonth = DateUtils.getDaysInMonth(_month.year, _month.month);
    // 周一为首列（DateTime.monday == 1 -> offset 0），对齐 Web miniCalHtml
    final leadingBlanks = DateTime(_month.year, _month.month, 1).weekday - 1;
    final totalCells = ((leadingBlanks + daysInMonth + 6) ~/ 7) * 7;

    return AlertDialog(
      title: Text(widget.helpText ?? localizations.datePickerHelpText),
      scrollable: true,
      contentPadding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 单一顶栏：‹  [YYYY 年 ▾] [M 月 ▾]  ›（唯一选年/选月入口，无重叠路径）
            Row(
              children: [
                IconButton(
                  key: const ValueKey('date-picker-prev-month'),
                  tooltip: '上个月',
                  visualDensity: VisualDensity.compact,
                  onPressed: _canPrevMonth ? () => _stepMonth(-1) : null,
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
                        ),
                        label: Text(
                          '${_month.year} 年',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        icon: const Icon(Icons.expand_more_rounded, size: 18),
                        iconAlignment: IconAlignment.end,
                        onPressed: () async {
                          final year = await showSelectionSheet<int>(
                            context: context,
                            title: '选择年份',
                            selected: _month.year,
                            options: [
                              for (var y = last.year; y >= first.year; y--)
                                SelectionOption(
                                  value: y,
                                  label: '$y 年',
                                ),
                            ],
                          );
                          if (mounted && year != null) {
                            _goTo(year, _month.month);
                          }
                        },
                      ),
                      TextButton.icon(
                        key: const ValueKey('date-picker-month'),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          visualDensity: VisualDensity.compact,
                        ),
                        label: Text(
                          '${_month.month} 月',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        icon: const Icon(Icons.expand_more_rounded, size: 18),
                        iconAlignment: IconAlignment.end,
                        onPressed: () async {
                          final month = await showSelectionSheet<int>(
                            context: context,
                            title: '选择月份',
                            selected: _month.month,
                            options: [
                              for (var m = firstMonth; m <= lastMonth; m++)
                                SelectionOption(value: m, label: '$m 月'),
                            ],
                          );
                          if (mounted && month != null) {
                            _goTo(_month.year, month);
                          }
                        },
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('date-picker-next-month'),
                  tooltip: '下个月',
                  visualDensity: VisualDensity.compact,
                  onPressed: _canNextMonth ? () => _stepMonth(1) : null,
                  icon: const Icon(Icons.chevron_right_rounded, size: 22),
                ),
              ],
            ),
            const SizedBox(height: 6),
            // 周一至周日表头（对齐 Web .mc-week）
            Row(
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
            const SizedBox(height: 6),
            // 七列圆角方格日历（对齐 Web .mc-grid / .mc-day：9px 圆角、今天 1.5px 环）
            Column(
              key: const ValueKey('date-picker-grid'),
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var row = 0; row < totalCells ~/ 7; row++)
                  Padding(
                    padding: EdgeInsets.only(top: row == 0 ? 0 : 4),
                    child: Row(
                      children: [
                        for (var col = 0; col < 7; col++)
                          Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(left: col == 0 ? 0 : 4),
                              child: AspectRatio(
                                aspectRatio: 1,
                                child: () {
                                  final dayNum =
                                      row * 7 + col - leadingBlanks + 1;
                                  if (dayNum < 1 || dayNum > daysInMonth) {
                                    return const SizedBox.shrink();
                                  }
                                  final day = DateTime(
                                    _month.year,
                                    _month.month,
                                    dayNum,
                                  );
                                  final allowed = _isAllowed(day);
                                  final isToday = DateUtils.isSameDay(
                                    day,
                                    today,
                                  );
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
                                        duration:
                                            const Duration(milliseconds: 140),
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: isSelected
                                              ? cs.primary
                                              : Colors.transparent,
                                          borderRadius:
                                              BorderRadius.circular(9),
                                          border: isToday && !isSelected
                                              ? Border.all(
                                                  color: cs.primary,
                                                  width: 1.5,
                                                )
                                              : null,
                                        ),
                                        child: Text(
                                          '$dayNum',
                                          style: theme.textTheme.bodyMedium
                                              ?.copyWith(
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
                          ),
                      ],
                    ),
                  ),
              ],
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
}
