import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/ui/direct_date_picker.dart';

void main() {
  testWidgets('jump directly to year and month, then select a permitted day', (
    tester,
  ) async {
    DateTime? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            return TextButton(
              onPressed: () async {
                picked = await showDirectDatePicker(
                  context: context,
                  firstDate: DateTime(2024, 2, 12),
                  lastDate: DateTime(2026, 7, 18),
                  initialDate: DateTime(2025, 6, 10),
                );
              },
              child: const Text('Choose'),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('Choose'));
    await tester.pumpAndSettle();
    // 对齐 Web 正本：不再嵌套 Material CalendarDatePicker，杜绝两套选年路径并存
    expect(find.byType(CalendarDatePicker), findsNothing);
    expect(find.byKey(const ValueKey('date-picker-grid')), findsOneWidget);
    expect(find.byKey(const ValueKey('date-picker-prev-month')), findsOneWidget);
    expect(find.byKey(const ValueKey('date-picker-next-month')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('date-picker-year')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('selection-2024')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('date-picker-month')));
    await tester.pumpAndSettle();
    final february = find.byKey(const Key('selection-2'));
    await tester.ensureVisible(february);
    await tester.pumpAndSettle();
    await tester.tap(february);
    await tester.pumpAndSettle();
    final confirm = find.widgetWithText(TextButton, 'OK');
    expect(tester.widget<TextButton>(confirm).onPressed, isNull);
    // 超出范围的日期（2024-02-11 < firstDate 2024-02-12）不可选
    await tester.tap(find.byKey(const ValueKey('date-picker-day-11')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextButton>(confirm).onPressed, isNull);
    await tester.tap(find.text('18'));
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(picked, DateTime(2024, 2, 18));
  });
}
