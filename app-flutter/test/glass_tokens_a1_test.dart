import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/core/ui/pressable_scale.dart';
import 'package:love_space/features/settings/design_playground_page.dart';
import 'package:love_space/features/settings/settings_widgets.dart';
import 'package:love_space/features/shell/web_chrome.dart';
import 'package:love_space/main.dart' show buildAppTheme;

void main() {
  test('GlassTierSpec 与 GlassStrokeTokens 定义完整 5 档材质与 0.8px 描边规范', () {
    expect(GlassTier.values.length, 5);
    expect(GlassStrokeTokens.borderWidth, 0.8);
    expect(GlassTierSpec.of(GlassTier.ultraThin).sigma, 8);
    expect(GlassTierSpec.of(GlassTier.thin).sigma, 14);
    expect(GlassTierSpec.of(GlassTier.regular).sigma, 18);
    expect(GlassTierSpec.of(GlassTier.thick).sigma, 26);
    expect(GlassTierSpec.of(GlassTier.clear).sigma, 10);
    expect(
      GlassTierSpec.of(GlassTier.regular).fallbackAlpha,
      GlassStrokeTokens.toastFallbackAlpha,
    );
  });

  test('buildGlassImageFilter 在降透明或零模糊时返回 null', () {
    expect(
      buildGlassImageFilter(
        sigma: 18,
        saturation: 1.28,
        reduceTransparency: true,
      ),
      isNull,
    );
    expect(
      buildGlassImageFilter(
        sigma: 0,
        saturation: 1.28,
        reduceTransparency: false,
      ),
      isNull,
    );
    expect(
      buildGlassImageFilter(
        sigma: 14,
        saturation: 1.0,
        reduceTransparency: false,
      ),
      isNotNull,
    );
    expect(
      buildGlassImageFilter(
        sigma: 18,
        saturation: 1.28,
        reduceTransparency: false,
      ),
      isNotNull,
    );
  });

  test('buildAppTheme 在明暗双色模式下均注入 GlassThemeExtension 且支持 lerp/copyWith', () {
    const seed = Colors.pink;
    final light =
        buildAppTheme(seed, Brightness.light).extension<GlassThemeExtension>();
    final dark =
        buildAppTheme(seed, Brightness.dark).extension<GlassThemeExtension>();
    expect(light, isNotNull);
    expect(dark, isNotNull);
    expect(light!.isDark, isFalse);
    expect(dark!.isDark, isTrue);

    final lightReduced =
        buildAppTheme(seed, Brightness.light, motion: false)
            .extension<GlassThemeExtension>();
    expect(lightReduced!.reduceMotion, isTrue);

    final copied = light.copyWith(reduceTransparency: true, reduceMotion: true);
    expect(copied.reduceTransparency, isTrue);
    expect(copied.reduceMotion, isTrue);
    expect(light.lerp(dark, 0.8).isDark, isTrue);
  });

  testWidgets('LiquidGlassSurface 遵循透明降级开关，开启时省略 BackdropFilter', (tester) async {
    Future<void> pumpSurface({required bool reduceTransparency}) async {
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
          home: const Scaffold(
            body: Center(
              child: LiquidGlassSurface(
                tier: GlassTier.regular,
                child: Text('glass-sample'),
              ),
            ),
          ),
        ),
      );
    }

    await pumpSurface(reduceTransparency: false);
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsOneWidget);

    await pumpSurface(reduceTransparency: true);
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('高对比度系统设置与核心壳层组件自动响应透明降级', (tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(highContrast: true),
        child: MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.dark),
          home: Scaffold(
            appBar: const AppleGlassAppBar(collapsedTitle: '设置'),
            body: Column(
              children: <Widget>[
                GlassActionBar(saveLabel: '保存', onSave: () {}),
                WebDock(
                  currentIndex: 0,
                  onTab: (_) {},
                  onOpenDrawer: () {},
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('PressableScale 在 disableAnimations 开启时退化缩放至 1.0', (tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp(
          theme: buildAppTheme(Colors.pink, Brightness.light),
          home: Scaffold(
            body: Center(
              child: PressableScale(
                onTap: () {},
                child: const SizedBox(width: 80, height: 48, child: Text('tap')),
              ),
            ),
          ),
        ),
      ),
    );

    final gesture = await tester.startGesture(tester.getCenter(find.text('tap')));
    await tester.pump();
    final animatedScale =
        tester.widget<AnimatedScale>(find.byType(AnimatedScale));
    expect(animatedScale.scale, 1.0);
    expect(animatedScale.duration, Duration.zero);
    await gesture.up();
    await tester.pump();
  });

  testWidgets('DesignPlaygroundPage 渲染 5 档材质样本与控制开关', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: const DesignPlaygroundPage(),
      ),
    );

    expect(find.byKey(const Key('playground-frame-stats')), findsOneWidget);
    expect(find.text('降透明模式'), findsOneWidget);
    expect(find.text('减弱动效'), findsOneWidget);

    await tester.tap(find.text('降透明模式'));
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);

    for (final tier in GlassTier.values) {
      await tester.scrollUntilVisible(
        find.text(tier.name),
        140,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text(tier.name), findsOneWidget);
    }
  });

  test('GlassRoleSpec 与 ChromeMetrics 严格对齐液态透明玻璃参数（顶栏与底栏分档，内容卡 0.18 / rim0.32）',
      () {
    expect(GlassRoleSpec.chromeTop.lightAlpha, 0.28);
    expect(GlassRoleSpec.chromeTop.darkAlpha, 0.33);
    expect(GlassRoleSpec.chromeTop.scrolledLightAlpha, 0.34);
    expect(GlassRoleSpec.chromeTop.scrolledDarkAlpha, 0.38);
    expect(GlassRoleSpec.chromeTop.sigma, 3.5);
    expect(GlassRoleSpec.chromeTop.saturation, 1.16);
    expect(GlassRoleSpec.chromeTop.rimLightAlpha, 0.32);

    expect(GlassRoleSpec.dock.lightAlpha, 0.06);
    expect(GlassRoleSpec.dock.sigma, 3.0);
    expect(GlassRoleSpec.dock.saturation, 1.38);
    expect(GlassRoleSpec.dock.rimLightAlpha, 0.32);
    expect(ChromeMetrics.dockBlurSigma, GlassRoleSpec.dock.sigma);
    expect(ChromeMetrics.dockSaturation, GlassRoleSpec.dock.saturation);

    expect(GlassRoleSpec.content.usesBackdrop, isFalse);
    expect(GlassRoleSpec.content.lightAlpha, 0.18);
    expect(GlassRoleSpec.content.rimLightAlpha, 0.32);
  });

  testWidgets('父级已取样时子级 LiquidGlassSurface 不重复叠加 BackdropFilter，显式 tint 在降透明时退化',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: const Scaffold(
          body: LiquidGlassSurface(
            role: GlassRole.dock,
            child: LiquidGlassSurface(
              role: GlassRole.floatingGroup,
              child: Text('nested-glass'),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(BackdropFilter), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light).copyWith(
          extensions: <ThemeExtension<dynamic>>[
            GlassThemeExtension.fromBrightness(
              Brightness.light,
              reduceTransparency: true,
            ),
          ],
        ),
        home: const Scaffold(
          body: LiquidGlassCard(
            role: GlassRole.content,
            tint: Color(0x44FF0000),
            child: Text('reduced-card'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = tester.widget<Container>(
      find.descendant(
        of: find.byType(LiquidGlassCard),
        matching: find.byType(Container),
      ).first,
    );
    final color = (container.decoration! as BoxDecoration).color!;
    expect(color.a, 1.0);
  });
}
