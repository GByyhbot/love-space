import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/features/period/period_analysis.dart';
import 'package:love_space/features/period/period_charts.dart';

PaSvg _sampleTempSvg() => paLine(
      const [
        PaSeriesPoint('04/01', 36.2),
        PaSeriesPoint('04/05', 36.6),
        PaSeriesPoint('04/10', 37.0),
      ],
      color: '#2F9E88',
      fmt: (v) => '${v.toStringAsFixed(1)}°',
      aria: '体温记录折线',
    )!;

void main() {
  test('interpolateLineScrub interpolates value, y, label and unit suffix', () {
    final svg = _sampleTempSvg();
    expect(svg.linePoints.length, 3);

    final first = interpolateLineScrub(svg.linePoints, 0)!;
    expect(first.x, closeTo(svg.linePoints.first.x, 1e-6));
    expect(first.value, closeTo(36.2, 1e-6));
    expect(first.label, '04/01');
    expect(first.formatValue(first.value), '36.2°');

    final midX = (svg.linePoints[0].x + svg.linePoints[1].x) / 2;
    final mid = interpolateLineScrub(svg.linePoints, midX)!;
    expect(mid.value, closeTo(36.4, 1e-6));
    expect(mid.formatValue(mid.value), '36.4°');

    final last = interpolateLineScrub(svg.linePoints, 999)!;
    expect(last.x, closeTo(svg.linePoints.last.x, 1e-6));
    expect(last.value, closeTo(37.0, 1e-6));
    expect(last.label, '04/10');
  });

  testWidgets('PaChart draws line progressively and settles cleanly', (
    tester,
  ) async {
    final svg = _sampleTempSvg();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: PaChart(svg: svg),
          ),
        ),
      ),
    );

    CustomPaint paintWidget() => tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(PaChart),
            matching: find.byType(CustomPaint),
          ),
        );

    final p0 = (paintWidget().painter as PaChartPainter).lineProgress;
    expect(p0, lessThan(0.2));

    await tester.pump(const Duration(milliseconds: 600));
    final pMid = (paintWidget().painter as PaChartPainter).lineProgress;
    expect(pMid, greaterThan(0.5));
    expect(pMid, lessThan(1.0));

    // 有限脉冲周期结束后 pumpAndSettle 必须干净收敛。
    await tester.pumpAndSettle();
    final pEnd = (paintWidget().painter as PaChartPainter).lineProgress;
    expect(pEnd, closeTo(1.0, 1e-6));
  });

  testWidgets('PaChart scrub shows floating bubble and fades out on release', (
    tester,
  ) async {
    final svg = _sampleTempSvg();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(24),
            child: PaChart(svg: svg),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('pa_line_scrub_bubble')), findsNothing);

    final rect = tester.getRect(find.byType(PaChart));
    final gesture = await tester.startGesture(
      Offset(rect.left + rect.width * 0.25, rect.center.dy),
    );
    await gesture.moveBy(const Offset(24, 0));
    await tester.pump();

    expect(find.byKey(const Key('pa_line_scrub_bubble')), findsOneWidget);

    await gesture.moveTo(Offset(rect.left + rect.width * 0.85, rect.center.dy));
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const Key('pa_line_scrub_bubble')), findsOneWidget);
    expect(find.textContaining('04/10'), findsOneWidget);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('pa_line_scrub_bubble')), findsNothing);
  });

  testWidgets('PaChart honors disableAnimations (reduceMotion) and keeps scrub',
      (tester) async {
    final svg = _sampleTempSvg();
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(24),
              child: PaChart(svg: svg),
            ),
          ),
        ),
      ),
    );

    final paintWidget = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byType(PaChart),
        matching: find.byType(CustomPaint),
      ),
    );
    expect((paintWidget.painter as PaChartPainter).lineProgress, 1.0);

    // 降动效模式下擦洗功能仍可用。
    final rect = tester.getRect(find.byType(PaChart));
    final gesture = await tester.startGesture(rect.center);
    await gesture.moveBy(const Offset(24, 0));
    await tester.pump();
    expect(find.byKey(const Key('pa_line_scrub_bubble')), findsOneWidget);
    await gesture.up();
    await tester.pump();
    expect(find.byKey(const Key('pa_line_scrub_bubble')), findsNothing);
  });
}
