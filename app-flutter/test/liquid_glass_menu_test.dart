import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/ui/apple_ui.dart';
import 'package:love_space/core/ui/glass_dialog.dart';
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

  testWidgets('一级抽屉弹二级弹窗：GlassModalDepthScope 正确递增层级', (tester) async {
    int? sheetDepth;
    int? dialogDepth;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Colors.pink, Brightness.light),
        home: Scaffold(
          body: Builder(
            builder: (rootCtx) => Center(
              child: TextButton(
                onPressed: () {
                  showModalBottomSheet<void>(
                    context: rootCtx,
                    backgroundColor: Colors.transparent,
                    builder: (_) => AppleSheetContainer(
                      title: '一级抽屉',
                      child: Builder(
                        builder: (sheetCtx) {
                          sheetDepth = GlassModalDepthScope.depthOf(sheetCtx);
                          return TextButton(
                            onPressed: () {
                              showGlassDialog<void>(
                                context: sheetCtx,
                                builder: (_) => GlassDialog(
                                  title: const Text('二级弹窗'),
                                  content: Builder(
                                    builder: (dlgCtx) {
                                      dialogDepth =
                                          GlassModalDepthScope.depthOf(dlgCtx);
                                      return const Text('嵌套确认');
                                    },
                                  ),
                                ),
                              );
                            },
                            child: const Text('开二级弹窗'),
                          );
                        },
                      ),
                    ),
                  );
                },
                child: const Text('开一级抽屉'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('开一级抽屉'));
    await tester.pumpAndSettle();
    expect(sheetDepth, 1, reason: '一级抽屉内部深度应为 1');

    await tester.tap(find.text('开二级弹窗'));
    await tester.pumpAndSettle();
    expect(find.text('二级弹窗'), findsOneWidget);
    expect(dialogDepth, 2, reason: '二级弹窗内部深度应为 2');
  });
}
