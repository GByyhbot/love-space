import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_dialog.dart';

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
}
