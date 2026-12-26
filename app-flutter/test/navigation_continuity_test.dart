import 'package:love_space/core/theme/glass_luminance.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_transition.dart';
import 'package:love_space/core/ui/motion_indexed_stack.dart';

void main() {
  testWidgets('窄屏大字号下分组行保留标题和点击区域', (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
            child: SizedBox(
              width: 300,
              child: AppleGroupedRow(
                title: '空间管理',
                trailingText: '很长的同步状态描述需要省略',
                onTap: () => tapped = true,
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('空间管理'));
    expect(tapped, isTrue);
  });

  testWidgets('连续换页后仅最终目标可交互', (tester) async {
    Widget app(int index) => MaterialApp(
      home: MotionIndexedStack(
        lazy: true,
        index: index,
        children: const [Text('首页'), Text('时光'), Text('相册')],
      ),
    );
    for (final index in [0, 1, 2, 0, 2]) {
      await tester.pumpWidget(app(index));
      await tester.pump(const Duration(milliseconds: 28));
    }
    await tester.pumpAndSettle();
    expect(find.text('相册'), findsOneWidget);
    expect(find.text('首页'), findsNothing);
    expect(find.text('时光'), findsNothing);
    expect(tester.getTopLeft(find.text('相册')), Offset.zero);
  });

  testWidgets('中途返回保持位置连续且不缩放整页', (tester) async {
    final controller = AnimationController(
      vsync: tester,
      duration: const Duration(milliseconds: 240),
    );
    addTearDown(controller.dispose);
    Widget app() => MaterialApp(
      home: GlassTransition(
        animation: controller,
        beginScale: 1,
        enableOpacity: false,
        beginOffset: const Offset(0.075, 0),
        child: const Text('详情'),
      ),
    );
    await tester.pumpWidget(app());
    controller.forward();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    final before = tester.getTopLeft(find.text('详情'));
    expect(before.dx, greaterThan(0));
    controller.reverse();
    await tester.pumpWidget(app());
    expect(tester.getTopLeft(find.text('详情')), before);
    expect(
      find.descendant(
        of: find.byType(GlassTransition),
        matching: find.byType(ScaleTransition),
      ),
      findsNothing,
    );
    await tester.pumpAndSettle();
  });

  testWidgets('进出页面时暂停折射并在停稳后恢复', (tester) async {
    final nav = GlobalKey<NavigatorState>();
    const detail = GlassBackdropHost(
      child: LiquidGlassBackdrop(
        role: GlassRole.chromeTop,
        radius: 16,
        child: Text('详情标题'),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: const Scaffold(body: Text('首页')),
      ),
    );
    nav.currentState!.push(
      PageRouteBuilder<void>(pageBuilder: (_, _, _) => detail),
    );
    bool enabled() =>
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    expect(enabled(), isFalse);
    await tester.pumpAndSettle();
    expect(enabled(), isTrue);
    nav.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    expect(enabled(), isFalse);
    await tester.pumpAndSettle();
    expect(find.text('首页'), findsOneWidget);
  });
}
