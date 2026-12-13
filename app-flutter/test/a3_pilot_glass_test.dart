import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_button.dart';
import 'package:love_space/core/ui/glass_dialog.dart';
import 'package:love_space/core/ui/glass_search_bar.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/features/home/home_cards.dart';
import 'package:love_space/features/settings/settings_home_page.dart';
import 'package:love_space/features/shell/web_chrome.dart';
import 'package:love_space/main.dart' show buildAppTheme;

void main() {
  test('Liquid 与 Material 口径及五档光学参数清晰拉开差异', () {
    final clearSpec = GlassTierSpec.of(GlassTier.clear);
    final thinSpec = GlassTierSpec.of(GlassTier.thin);
    final regularSpec = GlassTierSpec.of(GlassTier.regular);
    final thickSpec = GlassTierSpec.of(GlassTier.thick);

    // 液态透明玻璃口径：Clear < Regular < Thick，σ=3、增饱和 1.38
    expect(clearSpec.lightFillAlpha, lessThan(regularSpec.lightFillAlpha));
    expect(regularSpec.lightFillAlpha, lessThan(thickSpec.lightFillAlpha));
    expect(clearSpec.saturation, closeTo(1.38, 0.01));
    expect(regularSpec.liquidSigma, 3.0);

    // Material 静态档位在透明度、染色度与顶缘高光上肉眼可分档
    expect(thinSpec.materialLightAlpha, lessThan(regularSpec.materialLightAlpha));
    expect(regularSpec.materialLightAlpha, lessThan(thickSpec.materialLightAlpha));
    expect(thinSpec.materialTintStrength, lessThan(thickSpec.materialTintStrength));

    final ext = GlassThemeExtension.fromBrightness(Brightness.light);
    final cs = buildAppTheme(Colors.pink, Brightness.light).colorScheme;
    final thinColor = ext.materialFillColor(cs, GlassTier.thin);
    final regularColor = ext.materialFillColor(cs, GlassTier.regular);
    final thickColor = ext.materialFillColor(cs, GlassTier.thick);
    expect(thinColor, isNot(regularColor));
    expect(regularColor, isNot(thickColor));
  });

  testWidgets('浮动面真玻璃 vs 内容面静态 Material：AppleSheetContainer / GlassDialog / AppleGroupedSection / homeCardShell',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: Builder(
          builder: (context) => Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: <Widget>[
                  homeCardShell(
                    context,
                    tapKey: const Key('pilot-home-card'),
                    onTap: () {},
                    child: const Text('今年的我们'),
                  ),
                  const SizedBox(height: 12),
                  const AppleGroupedSection(
                    key: Key('pilot-regular-section'),
                    title: '外观（Regular Material）',
                    tier: GlassTier.regular,
                    children: <Widget>[
                      ListTile(title: Text('空间信息')),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const AppleGroupedSection(
                    key: Key('pilot-thick-section'),
                    title: '位置共享（Thick Material）',
                    tier: GlassTier.thick,
                    children: <Widget>[
                      ListTile(title: Text('自检面板')),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const AppleSheetContainer(
                    key: Key('pilot-sheet'),
                    title: '底部弹层（Regular Liquid）',
                    child: SizedBox(height: 40, child: Text('sheet-body')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    // 内容面（homeCardShell / AppleGroupedSection）与底弹层（AppleSheetContainer）严格零 BackdropFilter
    expect(
      find.descendant(
        of: find.byKey(const Key('pilot-regular-section')),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('pilot-thick-section')),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
    );
    // 弹层 / 弹窗已改真液态玻璃（2026-12-13 主人二次拍板）：AppleSheetContainer
    // 与 GlassDialog 走 GlassRole.sheet 的实时背景滤镜；内容面（分组面板 /
    // homeCardShell）仍严格零模糊——护栏收窄到内容面，不放宽。
    expect(
      find.descendant(
        of: find.byKey(const Key('pilot-sheet')),
        matching: find.byType(BackdropFilter),
      ),
      findsOneWidget,
    );

    // Regular Material 与 Thick Material 背景色显式不同
    final regContainer = tester.widget<Container>(
      find.descendant(
        of: find.byKey(const Key('pilot-regular-section')),
        matching: find.byWidgetPredicate((w) =>
            w is Container && w.decoration is BoxDecoration && w.foregroundDecoration is BoxDecoration),
      ).first,
    );
    final thickContainer = tester.widget<Container>(
      find.descendant(
        of: find.byKey(const Key('pilot-thick-section')),
        matching: find.byWidgetPredicate((w) =>
            w is Container && w.decoration is BoxDecoration && w.foregroundDecoration is BoxDecoration),
      ).first,
    );
    expect(
      (regContainer.decoration! as BoxDecoration).color,
      isNot((thickContainer.decoration! as BoxDecoration).color),
    );
  });

  testWidgets('染色 Liquid Glass 按钮与 Clear Liquid Glass 搜索栏渲染真实模糊并支持高对比降级',
      (tester) async {
    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.dark),
        home: Scaffold(
          body: Column(
            children: <Widget>[
              GlassButton(
                key: const Key('tinted-liquid-btn'),
                label: '染色主操作',
                variant: GlassButtonVariant.primary,
                enableBlur: true,
                tier: GlassTier.regular,
                onPressed: () {},
              ),
              GlassSearchBar(
                capsuleKey: const Key('clear-liquid-search'),
                controller: ctrl,
                enableBlur: true,
                tier: GlassTier.clear,
              ),
              const GlassDialog(
                title: Text('玻璃弹窗'),
                content: Text('Regular Liquid Glass'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    // 染色按钮 + Clear 搜索栏（显式 enableBlur: true）+ GlassDialog（真液态玻璃）
    // 共 3 处。
    expect(find.byType(BackdropFilter), findsNWidgets(3));
    // 根因修复回归检查：BackdropFilter 不得被 RepaintBoundary 直接包裹
    for (final el in find.byType(BackdropFilter).evaluate()) {
      var parentIsRepaint = false;
      el.visitAncestorElements((anc) {
        if (anc.widget is RepaintBoundary) parentIsRepaint = true;
        return false; // 仅检查直接父级
      });
      expect(parentIsRepaint, isFalse);
    }

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(highContrast: true),
        child: MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.dark),
          home: Scaffold(
            body: Column(
              children: <Widget>[
                GlassButton(
                  label: '染色主操作',
                  variant: GlassButtonVariant.primary,
                  enableBlur: true,
                  tier: GlassTier.regular,
                  onPressed: () {},
                ),
                GlassSearchBar(
                  controller: ctrl,
                  enableBlur: true,
                  tier: GlassTier.clear,
                ),
                const GlassDialog(
                  title: Text('玻璃弹窗'),
                  content: Text('Regular Liquid Glass'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('SettingsHomePage: 顶栏统一为首页液态玻璃（AppleGlassAppBar），分组面板仍零实时模糊且可降级',
      (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.light),
          home: const SettingsHomePage(),
        ),
      ),
    );
    await tester.pump();

    // 顶栏统一化（2026-12-13）：设置主页顶栏已换成首页同款液态玻璃
    // （AppleGlassAppBar，非 Material AppBar），自带 BackdropFilter；
    // 护栏收窄为「内容区零实时模糊」——分组面板仍须是静态表面。
    expect(find.byType(AppleGlassAppBar), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);

    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-copy-apk')),
      220,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const Key('settings-copy-apk')), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is GlassButton && w.key == const Key('settings-copy-apk')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('settings-copy-apk')),
        matching: find.byType(BackdropFilter),
      ),
      findsNothing,
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MediaQuery(
          data: const MediaQueryData(highContrast: true),
          child: MaterialApp(
            theme: buildAppTheme(Colors.pink, Brightness.dark),
            home: const SettingsHomePage(),
          ),
        ),
      ),
    );
    await tester.pump();
    // 高对比降透明后，玻璃顶栏退回实色，整页零 BackdropFilter。
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('长列表滚动帧耗时基准（50 项 LiquidGlassCard 在 AppleGlassAppBar + WebDock 下滚动 60 帧）',
      (tester) async {
    Future<(double avgMs, double p95Ms)> measureScroll(bool reduceTransparency) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.light).copyWith(
            extensions: <ThemeExtension<dynamic>>[
              GlassThemeExtension.fromBrightness(
                Brightness.light,
                reduceTransparency: reduceTransparency,
              ),
            ],
          ),
          home: Scaffold(
            extendBodyBehindAppBar: true,
            appBar: const AppleGlassAppBar(
              collapsedTitle: '基准测试',
              collapseProgress: 1.0,
            ),
            body: Stack(
              children: <Widget>[
                ApplePageBackground(
                  child: ListView.builder(
                    controller: controller,
                    padding: const EdgeInsets.fromLTRB(16, 100, 16, 100),
                    itemCount: 50,
                    itemBuilder: (_, i) => Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: LiquidGlassCard(
                        tier: i.isEven ? GlassTier.regular : GlassTier.thin,
                        child: Text('长列表玻璃材质条目 #$i'),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 10,
                  right: 10,
                  bottom: 10,
                  child: WebDock(
                    currentIndex: 0,
                    onTab: (_) {},
                    onOpenDrawer: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final samplesMs = <double>[];
      final sw = Stopwatch();
      for (var f = 1; f <= 60; f++) {
        sw
          ..reset()
          ..start();
        controller.jumpTo((f * 28.0).clamp(0, controller.position.maxScrollExtent));
        await tester.pump(const Duration(milliseconds: 16));
        sw.stop();
        samplesMs.add(sw.elapsedMicroseconds / 1000.0);
      }
      samplesMs.sort();
      final avg = samplesMs.reduce((a, b) => a + b) / samplesMs.length;
      final p95Index = math.min(samplesMs.length - 1, (samplesMs.length * 0.95).ceil() - 1);
      return (avg, samplesMs[p95Index]);
    }

    final (liquidAvg, liquidP95) = await measureScroll(false);
    final (reducedAvg, reducedP95) = await measureScroll(true);
    // ignore: avoid_print
    print('[A3-BENCH] liquid_glass_scroll_60f avg=${liquidAvg.toStringAsFixed(2)}ms p95=${liquidP95.toStringAsFixed(2)}ms | reduced_transparency avg=${reducedAvg.toStringAsFixed(2)}ms p95=${reducedP95.toStringAsFixed(2)}ms');
    expect(liquidP95, lessThan(200));
    expect(reducedP95, lessThan(200));
  });

  testWidgets('补令三同心圆角守卫：GlassDialog 覆写 Dialog.shape 零月牙边、WebDock 胶囊与外壳严格同心',
      (tester) async {
    expect(
      ChromeMetrics.dockRadius,
      ChromeMetrics.navItemRadius +
          ChromeMetrics.dockPadding +
          GlassStrokeTokens.liquidBorderWidth,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: const Scaffold(
          body: GlassDialog(
            title: Text('空间信息'),
            content: Text('同心圆角核查'),
          ),
        ),
      ),
    );
    await tester.pump();

    final dialog = tester.widget<Dialog>(find.byType(Dialog));
    final shape = dialog.shape as RoundedRectangleBorder?;
    expect(shape, isNotNull);
    expect(shape!.borderRadius, BorderRadius.circular(AppRadius.xl));
    expect(shape.side, BorderSide.none);
  });
}
