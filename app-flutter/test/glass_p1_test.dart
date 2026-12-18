import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/theme/glass_luminance.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/ui/empty_view.dart';
import 'package:love_space/core/ui/error_view.dart';
import 'package:love_space/core/ui/glass_button.dart';
import 'package:love_space/core/ui/liquid_glass.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('反差照片上卡片加强衬底且不启用实时模糊 $brightness', (tester) async {
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: Scaffold(body: GlassAdaptiveContentScope(
          isOverDark: brightness == Brightness.light,
          child: LiquidGlassCard(
            onTap: () => taps++,
            child: const Text('打开相册'),
          ),
        )),
      ));
      final context = tester.element(find.byType(LiquidGlassCard));
      final gradient = GlassThemeExtension.of(context).roleSurfaceGradient(
        context, Theme.of(context).colorScheme, GlassRole.content,
      );
      expect(gradient!.colors.every((c) => c.a >= 0.87), isTrue);
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.tap(find.text('打开相册'));
      expect(taps, 1);
    });
  }

  testWidgets('窄屏放大文字下按钮可操作且空状态可滚动', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2), highContrast: true),
        child: SizedBox(width: 190, height: 270, child: Column(children: [
          GlassButton(
            label: '继续上传到相册',
            icon: Icons.upload,
            enableBlur: true,
            onPressed: () => taps++,
          ),
          const Expanded(child: AppEmptyView(
            icon: Icons.photo, title: '还没有照片', hint: '选择照片开始记录',
          )),
        ])),
      )),
    ));
    await tester.tap(find.byType(GlassButton));
    expect(taps, 1);
    await tester.ensureVisible(find.text('选择照片开始记录'));
    await tester.pumpAndSettle();
    expect(find.byType(BackdropFilter), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('列表内空态与错误提示沿用外层滚动', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ListView(
      children: [
        const AppEmptyView(icon: Icons.photo, title: '暂无照片', hint: '尝试添加照片'),
        AppErrorView(detail: '暂时不可用', onRetry: () {}),
      ],
    ))));
    expect(find.byType(Scrollable), findsOneWidget);
  });
}
