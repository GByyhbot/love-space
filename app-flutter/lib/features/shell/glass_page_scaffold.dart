/// 顶栏统一化（2026-12-13，主人拍板「全部 44 处都改」）：二级页统一脚手架。
///
/// 目标：App 内**所有**顶栏与首页（壳层）同一形态——悬浮液态玻璃胶囊 +
/// 42×42 圆形玻璃返回钮 + 右侧圆形玻璃动作钮（[WebTopIconButton]）。
///
/// 页面侧只需把 `Scaffold(appBar: AppBar(...), body: ...)` 换成
/// `GlassPageScaffold(title: 'X', body: ...)`，本组件负责：
/// · `extendBodyBehindAppBar` + 顶部状态栏柔光遮罩（与首页同一实现）；
/// · 正文经 [ShellChromeScope] 与注入的 `MediaQuery.padding.top` 拿到
///   [topInset]——`SafeArea` / 读 MediaQuery 的容器自动让位；**硬编码 padding
///   的滚动容器仍需页面自己把顶部改成 `GlassPageScaffold.topInsetOf(context)`**
///   （组件无法代改，避免双重内边距）。
/// · 返回钮缺省 [WebBackButton]（`Navigator.maybePop`，与系统手势同语义）。
///
/// 🔴 红线：不改 [AppleGlassAppBar] 既有壳层行为；五 tab 结构零变化。
library;

import 'package:flutter/material.dart';

import '../../core/theme/glass_luminance.dart';
import '../../core/ui/apple_ui.dart';
import 'web_chrome.dart';

/// 顶栏占位高度（状态栏 + kToolbarHeight），供页面拼滚动容器顶部内边距。
/// 若已在 [GlassPageScaffold] / [ShellChromeScope] 子树内，直接复用已算好的顶距避免双倍叠加。
double glassPageTopInset(BuildContext context) {
  final scoped = ShellChromeScope.topInsetOf(context);
  if (scoped > 0) return scoped;
  return MediaQuery.paddingOf(context).top + kToolbarHeight;
}

class GlassPageScaffold extends StatelessWidget {
  const GlassPageScaffold({
    super.key,
    this.title,
    this.titleWidget,
    this.leading,
    this.actions = const <Widget>[],
    required this.body,
    this.floatingActionButton,
    this.floatingActionButtonLocation,
    this.bottomNavigationBar,
    this.forceDark = false,
    this.scrimColor,
    this.backgroundColor,
    this.resizeToAvoidBottomInset,
    this.showBack = true,
    this.wrapBackground = true,
  });

  /// 简洁标题（单行，常显）。与 [titleWidget] 同时给出时以 [titleWidget] 为准。
  final String? title;

  /// 复合标题（副标题 / 计数等），常显。
  final Widget? titleWidget;

  /// 左侧自定义钮；缺省按 [showBack] 决定是否给 [WebBackButton]。
  final Widget? leading;

  /// 右侧动作钮——统一用 [WebTopIconButton]（圆形玻璃钮）。
  final List<Widget> actions;

  final Widget body;
  final Widget? floatingActionButton;
  final FloatingActionButtonLocation? floatingActionButtonLocation;
  final Widget? bottomNavigationBar;

  /// 黑底沉浸页（视频/图片/音乐播放器）走深色玻璃档。
  final bool forceDark;

  /// 顶部状态栏遮罩底色；沉浸页传 `Colors.black`。
  final Color? scrimColor;

  final Color? backgroundColor;
  final bool? resizeToAvoidBottomInset;

  /// 是否给默认返回钮（根页无栈可返回时自动不给）。
  final bool showBack;

  /// 是否外包 [ApplePageBackground]。页面自己已包背景（或有自定义背景装饰）
  /// 时传 false，避免双重背景叠加。
  final bool wrapBackground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final topInset = glassPageTopInset(context);
    final canPop = Navigator.of(context).canPop();
    final effectiveLeading = leading ??
        (showBack && canPop
            ? WebBackButton(forceDark: forceDark)
            : null);
    final canvasColor =
        (backgroundColor != null && backgroundColor != Colors.transparent)
            ? backgroundColor!
            : appleCanvasColor(theme);
    return GlassBackdropHost(
      fallbackColor: canvasColor,
      child: Scaffold(
        backgroundColor: backgroundColor ?? appleCanvasColor(theme),
        extendBodyBehindAppBar: true,
        resizeToAvoidBottomInset: resizeToAvoidBottomInset,
        appBar: AppleGlassAppBar(
          collapsedTitle: title,
          title: titleWidget,
          // 二级页无「页头大标题滚动收起」交互：恒 1.0，标题常显。
          collapseProgress: 1.0,
          leading: effectiveLeading,
          actions: actions,
          forceDark: forceDark,
          scrimColor: scrimColor,
        ),
        floatingActionButton: floatingActionButton,
        floatingActionButtonLocation: floatingActionButtonLocation,
        bottomNavigationBar: bottomNavigationBar,
        body: GlassBackdropContent(
          child: ShellChromeScope(
            topInset: topInset,
            child: MediaQuery(
              // 注入顶部让位：SafeArea 与读 MediaQuery.padding 的容器自动生效。
              data: MediaQuery.of(context).copyWith(
                padding: MediaQuery.paddingOf(context).copyWith(top: topInset),
              ),
              child: wrapBackground ? ApplePageBackground(child: body) : body,
            ),
          ),
        ),
      ),
    );
  }
}
