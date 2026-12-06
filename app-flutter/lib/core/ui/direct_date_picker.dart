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
  late DateTime _anchor = _bounded(widget.initialDate);
  late DateTime _month = DateTime(_anchor.year, _anchor.month);
  late DateTime? _selected = _anchor;
  int _jump = 0;

  DateTime _bounded(DateTime date) {
    if (date.isBefore(widget.firstDate)) return widget.firstDate;
    if (date.isAfter(widget.lastDate)) return widget.lastDate;
    return date;
  }

  void _goTo(int year, int month) {
    final target = _bounded(DateTime(year, month));
    if (target.year == _month.year && target.month == _month.month) return;
    setState(() {
      _anchor = target;
      _month = DateTime(target.year, target.month);
      _selected = null;
      _jump++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    final first = widget.firstDate;
    final last = widget.lastDate;
    final firstMonth = _month.year == first.year ? first.month : 1;
    final lastMonth = _month.year == last.year ? last.month : 12;
    return AlertDialog(
      title: Text(widget.helpText ?? localizations.datePickerHelpText),
      scrollable: true,
      contentPadding: const EdgeInsets.fromLTRB(8, 10, 8, 0),
      content: SizedBox(
        width: 336,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                TextButton.icon(
                  key: const ValueKey('date-picker-year'),
                  label: Text(localizations.formatYear(DateTime(_month.year))),
                  icon: const Icon(Icons.expand_more_rounded, size: 18),
                  onPressed: () async {
                    final year = await showSelectionSheet<int>(
                      context: context,
                      title: '选择年份',
                      selected: _month.year,
                      options: [
                        for (var year = last.year; year >= first.year; year--)
                          SelectionOption(
                            value: year,
                            label: localizations.formatYear(DateTime(year)),
                          ),
                      ],
                    );
                    if (mounted && year != null) _goTo(year, _month.month);
                  },
                ),
                TextButton.icon(
                  key: const ValueKey('date-picker-month'),
                  label: Text('${_month.month} 月'),
                  icon: const Icon(Icons.expand_more_rounded, size: 18),
                  onPressed: () async {
                    final month = await showSelectionSheet<int>(
                      context: context,
                      title: '选择月份',
                      selected: _month.month,
                      options: [
                        for (
                          var month = firstMonth;
                          month <= lastMonth;
                          month++
                        )
                          SelectionOption(value: month, label: '$month 月'),
                      ],
                    );
                    if (mounted && month != null) _goTo(_month.year, month);
                  },
                ),
              ],
            ),
            CalendarDatePicker(
              key: ValueKey(_jump),
              initialDate: _anchor,
              firstDate: first,
              lastDate: last,
              onDisplayedMonthChanged: (date) => setState(() => _month = date),
              onDateChanged: (date) => setState(() => _selected = date),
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
