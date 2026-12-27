import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/main.dart' show buildAppTheme;

void main() {
  for (final brightness in Brightness.values) {
    for (final seed in [Colors.grey, Colors.pink, Colors.blue]) {
      testWidgets('页面使用不透明渐变，降低透明度和高对比度不改变底色 $brightness $seed', (
        tester,
      ) async {
        final theme = buildAppTheme(seed, brightness);
        final expected = ApplePageBackground.gradientFor(theme);
        expect(expected.colors.first, isNot(expected.colors.last));
        expect(expected.colors.every((color) => color.a == 1), isTrue);
        for (final reduced in [false, true]) {
          for (final contrast in [false, true]) {
            await tester.pumpWidget(
              Theme(
                data: theme.copyWith(
                  extensions: [
                    GlassThemeExtension.fromBrightness(
                      brightness,
                      reduceTransparency: reduced,
                    ),
                  ],
                ),
                child: MediaQuery(
                  data: MediaQueryData(highContrast: contrast),
                  child: const ApplePageBackground(child: SizedBox.expand()),
                ),
              ),
            );
            final box = tester.widget<DecoratedBox>(find.byType(DecoratedBox));
            expect((box.decoration as BoxDecoration).gradient, expected);
          }
        }
      });
    }
  }
}
