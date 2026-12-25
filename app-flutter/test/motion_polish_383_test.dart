import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/ui/glass_transition.dart';
import 'package:love_space/core/ui/motion_indexed_stack.dart';
import 'package:love_space/core/ui/skeleton_sweep.dart';

void main() {
  testWidgets('SkeletonSweep 连续扫光多轮不僵死，并在达到上限后自动停表收敛', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SkeletonSweep(
            maxCycles: 3,
            cycleDuration: Duration(milliseconds: 200),
            child: SizedBox(width: 200, height: 40),
          ),
        ),
      ),
    );
    // 超过第 1 轮（200ms）后仍处于第 2 轮扫光中（CustomPaint 仍在位）
    await tester.pump(const Duration(milliseconds: 250));
    expect(
      find.descendant(
        of: find.byType(SkeletonSweep),
        matching: find.byType(CustomPaint),
      ),
      findsOneWidget,
    );

    // 跑完 3 轮后自动收敛，pumpAndSettle 不会超时，且卸载扫光绘制器
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(SkeletonSweep),
        matching: find.byType(CustomPaint),
      ),
      findsNothing,
    );
  });

  testWidgets('SkeletonSweep 减弱动效时零扫光直接透传子组件', (tester) async {
    await tester.pumpWidget(
      const MediaQuery(
        data: MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          home: Scaffold(
            body: SkeletonSweep(
              child: Text('static-skeleton'),
            ),
          ),
        ),
      ),
    );
    expect(find.text('static-skeleton'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SkeletonSweep),
        matching: find.byType(CustomPaint),
      ),
      findsNothing,
    );
  });

  test('buildGlassTransitionPage 使用 Motion.medium 进场与 Motion.reverse 退场', () {
    final page = buildGlassTransitionPage<void>(
      key: const ValueKey('motion-383'),
      child: const SizedBox.shrink(),
    );
    expect(page.transitionDuration, Motion.medium);
    expect(page.reverseTransitionDuration, Motion.reverse);
  });

  testWidgets('MotionIndexedStack 不以 RepaintBoundary 包裹子页（BackdropFilter 红线）且保留 TickerMode 门控', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: MotionIndexedStack(
            index: 0,
            children: [Text('tab-0'), Text('tab-1')],
          ),
        ),
      ),
    );
    expect(
      find.descendant(
        of: find.byType(MotionIndexedStack),
        matching: find.byType(RepaintBoundary, skipOffstage: false),
        skipOffstage: false,
      ),
      findsNothing,
    );
    final tickers = tester
        .widgetList<TickerMode>(
          find.descendant(
            of: find.byType(MotionIndexedStack),
            matching: find.byType(TickerMode, skipOffstage: false),
            skipOffstage: false,
          ),
        )
        .toList();
    expect(tickers, hasLength(2));
    expect(tickers[0].enabled, isTrue);
    expect(tickers[1].enabled, isFalse);
  });
}
