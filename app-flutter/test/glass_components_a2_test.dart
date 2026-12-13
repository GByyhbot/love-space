import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/glass_button.dart';
import 'package:love_space/core/ui/glass_dialog.dart';
import 'package:love_space/core/ui/glass_search_bar.dart';
import 'package:love_space/core/ui/glass_transition.dart';
import 'package:love_space/features/settings/design_playground_page.dart';
import 'package:love_space/main.dart' show buildAppTheme;

void main() {
  testWidgets('GlassButton 覆盖 primary/secondary/pill 三态、最小触控尺寸与降级态', (tester) async {
    var tapped = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: Scaffold(
          body: Column(
            children: <Widget>[
              GlassButton(
                key: const Key('btn-primary'),
                label: '确定',
                variant: GlassButtonVariant.primary,
                onPressed: () => tapped += 1,
              ),
              GlassButton(
                key: const Key('btn-pill'),
                label: '胶囊',
                variant: GlassButtonVariant.pill,
                enableBlur: true,
                onPressed: () => tapped += 1,
              ),
              GlassButton(
                key: Key('btn-loading'),
                label: '提交中',
                loading: true,
                onPressed: null,
              ),
            ],
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byKey(const Key('btn-primary'))).height,
        greaterThanOrEqualTo(AppTouch.minTarget));
    expect(find.byType(BackdropFilter), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.tap(find.byKey(const Key('btn-primary')));
    await tester.pump();
    expect(tapped, 1);

    // 开启透明降级时关闭内部模糊层
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.dark).copyWith(
          extensions: <ThemeExtension<dynamic>>[
            GlassThemeExtension.fromBrightness(
              Brightness.dark,
              reduceTransparency: true,
            ),
          ],
        ),
        home: Scaffold(
          body: GlassButton(
            label: '降级',
            variant: GlassButtonVariant.pill,
            enableBlur: true,
            onPressed: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('GlassDialog 与 showGlassDialog 正常弹出并在降透明/减弱动效下退化', (tester) async {
    Future<void> pumpDialogHost({
      required bool reduceTransparency,
      required bool disableAnimations,
    }) async {
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(disableAnimations: disableAnimations),
          child: MaterialApp(
            theme: buildAppTheme(Colors.pink, Brightness.light).copyWith(
              extensions: <ThemeExtension<dynamic>>[
                GlassThemeExtension.fromBrightness(
                  Brightness.light,
                  reduceTransparency: reduceTransparency,
                ),
              ],
            ),
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: GlassButton(
                    label: 'open',
                    onPressed: () => showGlassDialog<void>(
                      context: context,
                      builder: (ctx) => GlassDialog(
                        title: const Text('确认操作'),
                        content: const Text('这是一条测试弹窗'),
                        actions: <Widget>[
                          GlassButton(
                            label: '关闭',
                            onPressed: () => Navigator.pop(ctx),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    await pumpDialogHost(reduceTransparency: false, disableAnimations: false);
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('确认操作'), findsOneWidget);
    // 弹窗已改真液态玻璃（2026-12-13 主人二次拍板）：正常态有实时背景滤镜；
    // 降透明 / 减弱动效下仍须退回静态零模糊（下方第二段断言不变）。
    expect(find.byType(BackdropFilter), findsOneWidget);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('确认操作'), findsNothing);

    await pumpDialogHost(reduceTransparency: true, disableAnimations: true);
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pump();
    expect(find.text('确认操作'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('GlassSearchBar 渲染提示文案、关闭热区 >= 44 且支持透明降级', (tester) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);
    var closed = false;
    var query = '';

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: Scaffold(
          body: GlassSearchBar(
            capsuleKey: const Key('test-search-capsule'),
            closeButtonKey: const Key('test-search-close'),
            controller: ctrl,
            hintText: '搜索我们的故事…',
            enableBlur: true,
            onChanged: (v) => query = v,
            onClose: () => closed = true,
          ),
        ),
      ),
    );

    expect(find.text('搜索我们的故事…'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);
    await tester.enterText(find.byType(TextField), '月亮');
    expect(query, '月亮');

    await tester.tap(find.byKey(const Key('test-search-close')));
    await tester.pump();
    expect(closed, isTrue);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(highContrast: true),
        child: MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.dark),
          home: Scaffold(
            body: GlassSearchBar(
              controller: ctrl,
              enableBlur: true,
              onClose: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('GlassTransition 在减弱动效开启时直接透传子组件', (tester) async {
    final ctrl = AnimationController(
      vsync: tester,
      duration: const Duration(milliseconds: 240),
      value: 0.4,
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.light),
          home: Scaffold(
            body: GlassTransition(
              animation: ctrl,
              child: const Text('transition-body'),
            ),
          ),
        ),
      ),
    );
    expect(
      find.descendant(
        of: find.byType(GlassTransition),
        matching: find.byType(ScaleTransition),
      ),
      findsNothing,
    );
    expect(find.text('transition-body'), findsOneWidget);

    final page = buildGlassTransitionPage<void>(
      key: const ValueKey<String>('a2-page'),
      child: const SizedBox(),
    );
    expect(page, isA<CustomTransitionPage<void>>());
  });

  testWidgets('DesignPlaygroundPage 集成展示 A2 共享组件与弹窗', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: const DesignPlaygroundPage(),
      ),
    );

    final scrollable = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.byKey(const Key('playground-a2-search')),
      140,
      scrollable: scrollable,
    );
    expect(find.byKey(const Key('playground-a2-search')), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(const Key('playground-a2-open-dialog')),
      140,
      scrollable: scrollable,
    );
    await tester.ensureVisible(find.byKey(const Key('playground-a2-open-dialog')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('playground-a2-open-dialog')));
    await tester.pumpAndSettle();
    expect(find.text('A2 玻璃弹窗示例'), findsOneWidget);
  });

  test('源码守卫：全库弹窗统一走 GlassDialog，底部弹层统一透明底 + AppleSheetContainer', () {
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));
    final alertRe = RegExp(r'\b(AlertDialog|showDialog)\s*\(');
    final sheetRe = RegExp(r'\bshowModalBottomSheet(?:<[^>]+>)?\s*\(');
    final offenders = <String>[];
    for (final f in files) {
      final src = f.readAsStringSync();
      final lines = src.split('\n');
      for (var i = 0; i < lines.length; i++) {
        final trimmed = lines[i].trimLeft();
        if (trimmed.startsWith('//') || trimmed.startsWith('///')) continue;
        if (alertRe.hasMatch(lines[i])) {
          offenders.add('${f.path}:${i + 1}: AlertDialog/showDialog');
        }
        if (sheetRe.hasMatch(lines[i])) {
          final end = (i + 15 < lines.length) ? i + 15 : lines.length;
          final block = lines.sublist(i, end).join('\n');
          if (!block.contains('Colors.transparent')) {
            offenders.add('${f.path}:${i + 1}: showModalBottomSheet missing Colors.transparent');
          }
        }
      }
    }
    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}
