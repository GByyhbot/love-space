import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_button.dart';
import 'package:love_space/core/ui/glass_search_bar.dart';
import 'package:love_space/features/home/home_cards.dart';
import 'package:love_space/features/settings/settings_home_page.dart';
import 'package:love_space/main.dart' show buildAppTheme;

void main() {
  testWidgets('Home: homeCardShell 与 AppleGroupedSection 对齐 0.8px 描边与高光前景', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.dark),
        home: Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: <Widget>[
                homeCardShell(
                  context,
                  tapKey: const Key('pilot-home-card'),
                  onTap: () {},
                  child: const Text('今年的我们'),
                ),
                const SizedBox(height: 12),
                const AppleGroupedSection(
                  title: '外观',
                  children: <Widget>[
                    ListTile(title: Text('空间信息')),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final containers = tester.widgetList<Container>(find.byType(Container));
    final glassDecorated = containers.where((c) {
      final dec = c.decoration;
      final fg = c.foregroundDecoration;
      return dec is BoxDecoration &&
          dec.border is Border &&
          (dec.border! as Border).top.width == GlassStrokeTokens.borderWidth &&
          fg is BoxDecoration &&
          fg.gradient != null;
    });
    expect(glassDecorated.length, greaterThanOrEqualTo(2));
  });

  testWidgets('Chat: GlassSearchBar 胶囊装饰兼容沉浸态与透明降级', (tester) async {
    late BoxDecoration normalDeco;
    late BoxDecoration reducedDeco;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: Builder(
          builder: (context) {
            normalDeco = GlassSearchBar.capsuleDecoration(
              context: context,
              immersive: true,
            );
            return const SizedBox();
          },
        ),
      ),
    );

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
        home: Builder(
          builder: (context) {
            reducedDeco = GlassSearchBar.capsuleDecoration(
              context: context,
              immersive: true,
            );
            return const SizedBox();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(normalDeco.borderRadius, BorderRadius.circular(26));
    expect((normalDeco.border! as Border).top.width, GlassStrokeTokens.borderWidth);
    expect(reducedDeco.color?.a, 1.0);
  });

  testWidgets('SettingsHomePage: 接入 AppleGlassAppBar 与 GlassButton，高对比降级省略 BackdropFilter',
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

    expect(find.byType(AppleGlassAppBar), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);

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
    expect(find.byType(BackdropFilter), findsNothing);
  });
}
