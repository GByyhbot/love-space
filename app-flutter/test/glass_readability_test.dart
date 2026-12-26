import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/theme/glass_luminance.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_dialog.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/features/shell/web_chrome.dart';

void main() {
  test('顶栏及弹层采用半值，滚动不改变弹层底色', () {
    expect(GlassRoleSpec.chromeTop.sigma, 3.5);
    const sheet = GlassRoleSpec.sheet;
    expect(sheet.sigma, 5);
    expect(sheet.lightAlpha, .38);
    expect(sheet.darkAlpha, .40);
    expect(sheet.scrolledLightAlpha, sheet.lightAlpha);
    expect(sheet.scrolledDarkAlpha, sheet.darkAlpha);
  });

  for (final brightness in Brightness.values) {
    testWidgets('对话框与抽屉共用输入底色，聚焦增强且不影响页面 $brightness', (tester) async {
      for (final dialog in [true, false]) {
        const field = TextField();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: dialog
                  ? const GlassDialog(content: field)
                  : const AppleSheetContainer(child: field),
            ),
          ),
        );
        final context = tester.element(find.byType(TextField));
        final decoration = InputDecorationTheme.of(context);
        final fill = decoration.fillColor!;
        final focused = WidgetStateProperty.resolveAs<Color>(fill, {
          WidgetState.focused,
        });
        expect(
          fill.a,
          closeTo(brightness == Brightness.dark ? .54 : .40, 0.5 / 255),
        );
        expect(focused.a, greaterThan(fill.a));
        expect(
          decoration.focusedBorder!.borderSide.color,
          Theme.of(context).colorScheme.primary,
        );
        expect(
          InputDecorationTheme.of(tester.element(find.byType(Scaffold)))
              .fillColor,
          isNull,
        );
        expect(find.byType(BackdropFilter), findsOneWidget);
      }
    });

    testWidgets('顶栏静止和滚动时的实际像素对比度 $brightness', (tester) async {
      final previous = debugDisableShadows;
      debugDisableShadows = false;
      try {
        final key = GlobalKey();
        final theme = ThemeData(brightness: brightness);
        for (final t in [0.0, 0.5, 1.0]) {
          for (final backdrop in [
            Colors.white,
            Colors.black,
            const Color(0xff808080),
          ]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: theme,
                home: Center(
                  child: RepaintBoundary(
                    key: key,
                    child: SizedBox(
                      width: 320,
                      height: 56,
                      child: ColoredBox(
                        color: backdrop,
                        child: AppleGlassAppBar(collapseProgress: t),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            final boundary =
                key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final pixel = (await tester.runAsync(() async {
              final image = await boundary.toImage();
              try {
                final bytes = await image.toByteData(
                  format: ui.ImageByteFormat.rawRgba,
                );
                final n = (image.width * 28 + 160) * 4;
                return Color.fromARGB(
                  255,
                  bytes!.getUint8(n),
                  bytes.getUint8(n + 1),
                  bytes.getUint8(n + 2),
                );
              } finally {
                image.dispose();
              }
            }))!;
            final ratio =
                (pixel.computeLuminance() + .05) /
                (theme.colorScheme.onSurface.computeLuminance() + .05);
            expect(
              ratio > 1 ? ratio : 1 / ratio,
              greaterThanOrEqualTo(4.5),
              reason: '$backdrop, $t, $pixel',
            );
            if (backdrop == const Color(0xff808080)) {
              final a = brightness == Brightness.light
                  ? .28 + .06 * t
                  : .33 + .05 * t;
              final base = brightness == Brightness.light
                  ? Colors.white
                  : theme.colorScheme.surfaceContainerLow;
              final expected = Color.alphaBlend(
                base.withValues(alpha: a),
                backdrop,
              );
              expect(pixel.g, closeTo(expected.g, .045));
            }
          }
        }
      } finally {
        debugDisableShadows = previous;
      }
    });
    testWidgets('玻璃表面在照片上保留文字对比度 $brightness', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Builder(
            builder: (context) {
              final glass = GlassThemeExtension.of(context);
              final colors = Theme.of(context).colorScheme;
              const role = GlassRole.sheet;
              final gradient = glass.roleSurfaceGradient(
                context,
                colors,
                role,
                scrollProgress: 1,
              )!;
              final backdrop = brightness == Brightness.light
                  ? Colors.black
                  : Colors.white;
              for (final color in gradient.colors) {
                // 弹层下先绘制路由遮罩。
                final bg = Color.alphaBlend(
                  color,
                  Color.alphaBlend(glassModalBarrier(brightness), backdrop),
                ).computeLuminance();
                final fg = colors.onSurface.computeLuminance();
                final ratio = (bg + .05) / (fg + .05);
                expect(
                  ratio > 1 ? ratio : 1 / ratio,
                  greaterThanOrEqualTo(4.5),
                );
              }
              return const SizedBox();
            },
          ),
        ),
      );
    });
  }

  testWidgets('小屏顶栏保留返回、三枚操作按钮和双行标题', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(1.8),
          ),
          child: Scaffold(
            appBar: AppleGlassAppBar(
              leading: const SizedBox.square(dimension: 42),
              title: const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('一起看', style: TextStyle(fontSize: 16)),
                  Text('很长的副标题和状态说明', style: TextStyle(fontSize: 12)),
                ],
              ),
              actions: List.generate(
                3,
                (i) => SizedBox.square(dimension: 42, child: Text('$i')),
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(
      tester.getRect(find.text('一起看')).right,
      lessThan(tester.getRect(find.text('0')).left),
    );
  });

  testWidgets('横屏键盘挤压后仍能滚到弹窗操作区', (tester) async {
    await tester.binding.setSurfaceSize(const Size(600, 360));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var done = false;
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(600, 360),
            viewInsets: EdgeInsets.only(bottom: 175),
            textScaler: TextScaler.linear(1.6),
          ),
          child: GlassDialog(
            title: const Text('长标题需要换行且不能挤掉操作区'),
            content: const SizedBox(height: 300),
            actions: [
              TextButton(onPressed: () => done = true, child: const Text('完成')),
            ],
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完成'));
    expect(done, isTrue);
  });

  test('GlassThemeExtension autoContrast 默认开启且支持 copyWith / lerp', () {
    final light = GlassThemeExtension.fromBrightness(Brightness.light);
    final darkOff = GlassThemeExtension.fromBrightness(
      Brightness.dark,
      autoContrast: false,
    );
    expect(light.autoContrast, isTrue);
    expect(light.copyWith(autoContrast: false).autoContrast, isFalse);
    expect(light.lerp(darkOff, 0.2).autoContrast, isTrue);
    expect(light.lerp(darkOff, 0.8).autoContrast, isFalse);
  });

  for (final brightness in Brightness.values) {
    testWidgets('自适应液态玻璃文字光晕与顶栏自定义标题对比度 $brightness', (tester) async {
      late List<Shadow> activeShadows;
      late List<Shadow> reducedShadows;
      late List<Shadow> disabledShadows;
      late Color emphasisFg;
      late Color secondaryFg;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            brightness: brightness,
            extensions: <ThemeExtension<dynamic>>[
              GlassThemeExtension.fromBrightness(brightness),
            ],
          ),
          home: Scaffold(
            appBar: const AppleGlassAppBar(
              leading: WebBackButton(),
              title: Text('设置'),
            ),
            body: Builder(
              builder: (context) {
                final cs = Theme.of(context).colorScheme;
                final g = GlassThemeExtension.of(context);
                activeShadows = g.adaptiveGlassTextShadows(context);
                reducedShadows = g
                    .copyWith(reduceTransparency: true)
                    .adaptiveGlassTextShadows(context);
                disabledShadows = g
                    .copyWith(autoContrast: false)
                    .adaptiveGlassTextShadows(context);
                emphasisFg = g.adaptiveGlassForeground(cs, emphasis: true);
                secondaryFg = g.adaptiveGlassForeground(cs, emphasis: false);
                return WebDock(
                  currentIndex: 0,
                  onTab: (_) {},
                  onOpenDrawer: () {},
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(activeShadows, isNotEmpty);
      expect(reducedShadows, isEmpty);
      expect(disabledShadows, isEmpty);
      if (brightness == Brightness.dark) {
        expect(emphasisFg.computeLuminance(), greaterThan(0.8));
        expect(secondaryFg.computeLuminance(), greaterThan(0.6));
      } else {
        expect(emphasisFg.computeLuminance(), lessThan(0.1));
        expect(secondaryFg.computeLuminance(), lessThan(0.2));
      }

      final titleContext = tester.element(find.text('设置'));
      final titleStyle = DefaultTextStyle.of(titleContext).style;
      expect(titleStyle.shadows, isNotNull);
      expect(titleStyle.shadows, isNotEmpty);
    });
  }

  test('GlassLuminanceMap 区域亮度计算、透明底合成与迟滞防抖阈值', () {
    // 构造 4×4 RGBA：上半 2 行纯黑，下半 2 行纯白
    final rgba = Uint8List(4 * 4 * 4);
    for (var y = 0; y < 4; y++) {
      for (var x = 0; x < 4; x++) {
        final o = (y * 4 + x) * 4;
        final v = y < 2 ? 12 : 244;
        rgba[o] = v;
        rgba[o + 1] = v;
        rgba[o + 2] = v;
        rgba[o + 3] = 255;
      }
    }
    final map = GlassLuminanceMap.fromRgbaBytes(
      rgba: rgba,
      width: 4,
      height: 4,
      boundaryGlobalRect: const Rect.fromLTWH(0, 0, 400, 800),
    );
    expect(map.sampleLuminance(const Rect.fromLTWH(0, 0, 400, 100))!, lessThan(0.1));
    expect(map.sampleLuminance(const Rect.fromLTWH(0, 600, 400, 100))!, greaterThan(0.9));

    // 全透明像素应按页面画布底色合成，绝不误判为纯黑
    final transparentRgba = Uint8List(4 * 4 * 4);
    final lightFallbackMap = GlassLuminanceMap.fromRgbaBytes(
      rgba: transparentRgba,
      width: 4,
      height: 4,
      boundaryGlobalRect: const Rect.fromLTWH(0, 0, 400, 800),
      fallbackColor: Colors.white,
    );
    expect(
      lightFallbackMap.sampleLuminance(const Rect.fromLTWH(0, 0, 400, 800))!,
      greaterThan(0.95),
    );

    // 迟滞区间防抖（0.46..0.54 维持原态）
    expect(resolveAdaptiveIsOverDark(luminance: 0.2, previousIsOverDark: false), isTrue);
    expect(resolveAdaptiveIsOverDark(luminance: 0.50, previousIsOverDark: true), isTrue);
    expect(resolveAdaptiveIsOverDark(luminance: 0.50, previousIsOverDark: false), isFalse);
    expect(resolveAdaptiveIsOverDark(luminance: 0.8, previousIsOverDark: true), isFalse);

    // 半透明表面叠色等效亮度合成
    expect(
      blendOverlayLuminance(0.0, Colors.white.withValues(alpha: 0.5)),
      closeTo(0.5, 0.02),
    );
  });

  testWidgets('顶栏跟随照片切换前景色，底栏文字与叠加后的底色保持足够对比度', (tester) async {
    void checkDockContrast(Color text, int gray) {
      final probe = tester.widget<GlassAdaptiveToneProbe>(
        find.ancestor(of: find.text('时光'), matching: find.byType(GlassAdaptiveToneProbe)).first,
      );
      final background = Color.alphaBlend(
        probe.surfaceOverlayColor!,
        Color.fromARGB(255, gray, gray, gray),
      );
      final ink = Color.alphaBlend(text, background).computeLuminance();
      final paper = background.computeLuminance();
      final ratio = ink > paper
          ? (ink + .05) / (paper + .05)
          : (paper + .05) / (ink + .05);
      expect(ratio, greaterThanOrEqualTo(4.5));
    }

    GlassLuminanceMap solidMap(int gray) {
      final rgba = Uint8List(4 * 4 * 4);
      for (var i = 0; i < 16; i++) {
        rgba[i * 4] = gray;
        rgba[i * 4 + 1] = gray;
        rgba[i * 4 + 2] = gray;
        rgba[i * 4 + 3] = 255;
      }
      return GlassLuminanceMap.fromRgbaBytes(
        rgba: rgba,
        width: 4,
        height: 4,
        boundaryGlobalRect: const Rect.fromLTWH(0, 0, 800, 600),
      );
    }

    final sampler = GlassBackdropSampler();
    addTearDown(sampler.dispose);

    // 1) 浅色主题：暗图滚到玻璃下 -> 文字自动翻白；亮图滚回 -> 文字翻回深墨
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: Brightness.light,
          extensions: <ThemeExtension<dynamic>>[
            GlassThemeExtension.fromBrightness(Brightness.light),
          ],
        ),
        home: GlassBackdropHost(
          samplerOverride: sampler,
          child: Scaffold(
            extendBodyBehindAppBar: true,
            appBar: const AppleGlassAppBar(
              leading: WebBackButton(),
              title: Text('设置'),
            ),
            body: Stack(
              children: [
                const Positioned.fill(
                  child: GlassBackdropContent(child: SizedBox.expand()),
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
      ),
    );
    await tester.pumpAndSettle();

    // 直接检查常规导航的绘制层，选中项和展开抽屉有各自的底色。
    final bars = tester.widgetList<LiquidGlassBackdrop>(
      find.byType(LiquidGlassBackdrop),
    ).where((bar) => bar.role == GlassRole.chromeTop || bar.role == GlassRole.dock);
    expect(bars.map((bar) => bar.role), containsAll([GlassRole.chromeTop, GlassRole.dock]));
    for (final bar in bars) {
      final surface = bar.child as Container;
      final decoration = surface.decoration! as BoxDecoration;
      expect(decoration.color?.a, 0);
      expect(decoration.gradient, isNull);
      expect(surface.foregroundDecoration, isNull);
    }

    // 初始浅背景 -> 深墨字
    sampler.setTestLuminanceMap(solidMap(235));
    await tester.pumpAndSettle();
    final lightTitle = DefaultTextStyle.of(tester.element(find.text('设置'))).style.color!;
    final lightDock = tester.widget<Text>(find.text('时光')).style!.color!;
    expect(lightTitle.computeLuminance(), lessThan(0.25));
    checkDockContrast(lightDock, 235);

    // 深色照片滑到玻璃下 -> 自动切换为亮白字
    sampler.setTestLuminanceMap(solidMap(24));
    await tester.pumpAndSettle();
    final darkPhotoTitle = DefaultTextStyle.of(tester.element(find.text('设置'))).style.color!;
    final darkPhotoDock = tester.widget<Text>(find.text('时光')).style!.color!;
    expect(darkPhotoTitle.computeLuminance(), greaterThan(0.75));
    checkDockContrast(darkPhotoDock, 24);

    // 2) 深色主题下遇到纯白高光背景 -> 自动切换为深墨字
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          brightness: Brightness.dark,
          extensions: <ThemeExtension<dynamic>>[
            GlassThemeExtension.fromBrightness(Brightness.dark),
          ],
        ),
        home: GlassBackdropHost(
          samplerOverride: sampler,
          child: Scaffold(
            extendBodyBehindAppBar: true,
            appBar: const AppleGlassAppBar(
              leading: WebBackButton(),
              title: Text('设置'),
            ),
            body: Stack(
              children: [
                const Positioned.fill(
                  child: GlassBackdropContent(child: SizedBox.expand()),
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
      ),
    );
    await tester.pumpAndSettle();
    sampler.setTestLuminanceMap(solidMap(242));
    await tester.pumpAndSettle();
    final brightPhotoTitle = DefaultTextStyle.of(tester.element(find.text('设置'))).style.color!;
    final brightPhotoDock = tester.widget<Text>(find.text('时光')).style!.color!;
    expect(brightPhotoTitle.computeLuminance(), lessThan(0.25));
    checkDockContrast(brightPhotoDock, 242);
  });

  test('菜单/弹窗/抽屉共享同口径晶透玻璃渐变与外扩清透阴影（BlurStyle.outer）', () {
    for (final brightness in Brightness.values) {
      final glass = GlassThemeExtension.fromBrightness(brightness);
      final cs = ThemeData(brightness: brightness).colorScheme;
      final grad = glass.menuGlassSurfaceGradient(cs);
      expect(grad.colors.length, 3);
      final boosted = glass.menuGlassSurfaceGradient(cs, alphaBoost: 0.06);
      expect(boosted.colors[1].a, greaterThan(grad.colors[1].a));

      final liveShadows = glass.menuGlassShadows(reduced: false);
      expect(liveShadows, isNotEmpty);
      expect(liveShadows.every((s) => s.blurStyle == BlurStyle.outer), isTrue);

      final reducedShadows = glass.menuGlassShadows(reduced: true);
      expect(reducedShadows.length, 1);
      expect(reducedShadows.first.blurStyle, BlurStyle.normal);
    }
  });
}
