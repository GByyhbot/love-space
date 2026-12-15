import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/ui/liquid_glass_menu.dart';
import 'package:love_space/main.dart' show buildAppTheme;

void main() {
  testWidgets('LiquidGlassPopupMenuButton 打开、选中回调、外部点击关闭', (tester) async {
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: LiquidGlassPopupMenuButton<String>(
              tooltip: '更多操作',
              initialValue: 'edit',
              onSelected: (v) => picked = v,
              itemBuilder: (_) => const [
                LiquidGlassMenuItem(
                  value: 'edit',
                  label: '编辑',
                  icon: Icons.edit_rounded,
                ),
                LiquidGlassMenuDivider(),
                LiquidGlassMenuItem(
                  value: 'delete',
                  label: '删除',
                  icon: Icons.delete_outline_rounded,
                  destructive: true,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    // 点击按钮弹出液态玻璃菜单
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('编辑'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);

    // 点外部空白关闭，不触发 onSelected
    await tester.tapAt(const Offset(20, 400));
    await tester.pumpAndSettle();
    expect(find.text('编辑'), findsNothing);
    expect(picked, isNull);

    // 再次打开并选中「删除」
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(picked, 'delete');
    expect(find.text('删除'), findsNothing);
  });

  testWidgets('LiquidGlassPopupMenuButton 遵守降低透明度与减弱动效及 forceDark',
      (tester) async {
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light).copyWith(
          extensions: <ThemeExtension<dynamic>>[
            GlassThemeExtension.fromBrightness(
              Brightness.light,
              reduceTransparency: true,
              reduceMotion: true,
            ),
          ],
        ),
        home: Scaffold(
          body: Center(
            child: LiquidGlassPopupMenuButton<String>(
              tooltip: '深色菜单',
              forceDark: true,
              onSelected: (v) => picked = v,
              itemBuilder: (_) => const [
                LiquidGlassMenuItem(value: '1.5x', label: '倍速 1.5x'),
              ],
              child: const Padding(
                padding: EdgeInsets.all(10),
                child: Text('倍速'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('倍速'));
    await tester.pump();
    expect(find.text('倍速 1.5x'), findsOneWidget);
    // 降低透明度时必须零 BackdropFilter
    expect(find.byType(BackdropFilter), findsNothing);

    await tester.tap(find.text('倍速 1.5x'));
    await tester.pump();
    expect(picked, '1.5x');
  });
}
