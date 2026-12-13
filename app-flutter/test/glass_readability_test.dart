import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_dialog.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('玻璃表面在照片上保留文字对比度 $brightness', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Builder(
            builder: (context) {
              final glass = GlassThemeExtension.of(context);
              final colors = Theme.of(context).colorScheme;
              for (final role in [GlassRole.sheet, GlassRole.chromeTop]) {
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
                  final bg = Color.alphaBlend(
                    color,
                    backdrop,
                  ).computeLuminance();
                  final fg = colors.onSurface.computeLuminance();
                  final ratio = (bg + .05) / (fg + .05);
                  expect(
                    ratio > 1 ? ratio : 1 / ratio,
                    greaterThanOrEqualTo(4.5),
                  );
                }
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
