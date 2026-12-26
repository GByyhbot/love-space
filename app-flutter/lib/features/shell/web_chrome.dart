/// 视觉对齐 Web · 试点段（2.3.1/VC231）：壳层 chrome 组件与语义色表。
///
/// 范围：悬浮底栏 Dock（方案 A 浮层重构，`bottomNavigationBar` 置 null）+
/// 顶栏 42×42 圆钮组 + WebBadge 角标 + chrome 语义色表。
/// 纪律：
/// · 玻璃 α 全部**显式取值**（不许从 `ColorScheme.fromSeed` 派生玻璃 α），
///   出处逐条标注 `static/style.css:行号`（web-visual-plan.md 盘点表 1.5/1.6）。
/// · Dock 在尺寸动画全程使用同一块实时背景滤镜。
/// · 动效只用 opacity/transform（AnimatedContainer/AnimatedScale，Motion 令牌
///   120/220ms）；水滴双弹簧（app.js:399-407）以「胶囊色/透明度 220ms + 内容
///   scale 120ms」双 tween 近似（盘点 W4 落定，不引新依赖、不调弹簧参数）。
/// · 不改 tokens.dart 既有常量语义；tab 结构 / IndexedStack / 手势 / 路由零变化。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../core/theme/glass_luminance.dart';
import '../../core/theme/glass_theme.dart';
import '../../core/theme/glass_tokens.dart';
import '../../core/theme/liquid_glass_shader.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/avatar_media.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/pressable_scale.dart';

/// chrome 语义色表（深浅两档显式取值，widget 测试逐值断言）。
///
/// 玻璃三件套（dockBg/dockLine/dockShadow）是**纯常量**，与主题色无关——
/// Web 在 `:root` / `:root.dark` 两处显式给出（style.css:2736-2737），
/// seed 派生不出玻璃 α，故不许走 fromSeed。
/// 主题相关槽位（navPillBg/topBtnBorder/topbarBg）走 ColorScheme 最近语义档，
/// 映射关系逐条注明。
class ChromeColors {
  const ChromeColors({required this.brightness, required this.scheme});

  factory ChromeColors.of(ThemeData theme) => ChromeColors(
        brightness: theme.brightness,
        scheme: theme.colorScheme,
      );

  final Brightness brightness;
  final ColorScheme scheme;

  bool get _light => brightness == Brightness.light;

  /// Dock 玻璃底：浅 `rgba(255,255,255,.9)` / 夜 `rgba(28,22,30,.78)`。
  /// 出处 style.css:2736。
  Color get dockBg => _light
      ? const Color(0xE6FFFFFF)
      : const Color(0xC71C161E); // 28,22,30 → 0x1C161E

  /// Dock 描边 1px：浅 `rgba(0,0,0,.06)` / 夜 `rgba(255,255,255,.09)`。
  /// 出处 style.css:2737。
  Color get dockLine =>
      _light ? const Color(0x0F000000) : const Color(0x17FFFFFF);

  /// Dock 阴影（`0 10px 28px` 的色源）：浅 `rgba(90,50,70,.28)` /
  /// 夜 `rgba(0,0,0,.55)`。出处 style.css:2737/:2741。
  Color get dockShadow => _light
      ? const Color.fromRGBO(90, 50, 70, 0.28)
      : const Color.fromRGBO(0, 0, 0, 0.55);

  /// nav 选中胶囊底（--soft）：浅取 M3 [ColorScheme.primaryContainer]
  /// （--soft 的最近语义档），夜 `rgba(255,255,255,.14)` 显式值。
  /// 出处 style.css:2699（浅=--soft）/:2746（夜覆盖）。
  /// 2.3.6 Dock 顶部把手色（主人效果图，语义与 dockLine 同族）：
  /// 浅 = onSurface 系 rgba(28,22,30,.30)（dockBg 浅底上的实色线），
  /// 夜 = rgba(255,255,255,.34)（夜玻璃上的白线）。
  Color get dockHandle => _light
      ? const Color(0x4D1C161E) // .30×255≈77=0x4D
      : const Color(0x57FFFFFF); // .34×255≈87=0x57

  Color get navPillBg => _light
      ? scheme.primaryContainer
      : const Color(0x24FFFFFF); // .14×255≈36=0x24

  /// 顶栏圆钮底（--raised）：浅 = surface（style.css:74/:279），
  /// 夜 `rgba(255,255,255,.06)` 显式值（style.css:1522）。
  Color get topBtnBg => _light
      ? scheme.surface
      : const Color(0x0FFFFFFF); // .06×255≈15=0x0F

  /// 顶栏圆钮描边（--line-strong 的最近语义档）。出处 style.css:280。
  Color get topBtnBorder => scheme.outlineVariant;

  /// 顶栏圆钮阴影（--btn-lift `0 1px 2px`）：浅 `rgba(69,56,63,.07)` /
  /// 夜 `rgba(0,0,0,.4)`。出处 style.css:140/:1519。
  Color get topBtnShadow => _light
      ? const Color.fromRGBO(69, 56, 63, 0.07)
      : const Color.fromRGBO(0, 0, 0, 0.40);

  /// 顶栏半透明底：Web 原生端 `color-mix(var(--bg) 80%, transparent)`，
  /// App 端映射为 surface @80%（α 显式）。出处 style.css:2108。
  Color get topbarBg => scheme.surface.withValues(alpha: 0.80);

  /// 中央 + 钮阴影色：`rgba(0,0,0,.24)`（深浅同值）。出处 style.css:2749。
  Color get fabShadow => const Color.fromRGBO(0, 0, 0, 0.24);

  /// 角标 surface 外圈色（`0 0 0 2px var(--surface)`）。出处 style.css:287。
  Color get badgeRing => scheme.surface;
}

/// Web 语义色（「跟主题无关、跟明暗一起换」，style.css:37-45 浅 / :1512 夜）。
/// 试点段只用到绿/琥珀/紫（fertile）三族，随用随补。
abstract final class WebSemanticColors {
  static Color green(Brightness b) => b == Brightness.light
      ? const Color(0xFF4B6B3F)
      : const Color(0xFF8FB27C);

  /// --green-soft（style.css:39/:1512）
  static Color greenSoft(Brightness b) => b == Brightness.light
      ? const Color(0xFFEAF1E4)
      : const Color(0xFF2B3428);

  /// --amber（style.css:40/:1512）
  static Color amber(Brightness b) => b == Brightness.light
      ? const Color(0xFF8A5A22)
      : const Color(0xFFD2A472);

  /// --amber-soft（style.css:41/:1512）
  static Color amberSoft(Brightness b) => b == Brightness.light
      ? const Color(0xFFF7EEDF)
      : const Color(0xFF3A3026);

  /// --fertile 排卵窗紫（style.css:61/:1513）
  static Color fertile(Brightness b) => b == Brightness.light
      ? const Color(0xFF7B63A0)
      : const Color(0xFFB49BD6);

  /// --info（style.css:44 浅 #3F6A8E / :1508 夜 rgb 143,182,212=#8FB6D4）。
  /// 2.3.4（推广段一重做）：kind-album 的 tint-blue（--tint-blue rgba(info,.05)，
  /// :1935）。
  static Color info(Brightness b) => b == Brightness.light
      ? const Color(0xFF3F6A8E)
      : const Color(0xFF8FB6D4);

  /// 卡片顶部内高光（--hairline：浅 rgba(255,255,255,.72)，夜 .05）。
  /// 出处 style.css:1937/:2017。
  static Color cardHairline(Brightness b) => b == Brightness.light
      ? const Color.fromRGBO(255, 255, 255, 0.72)
      : const Color.fromRGBO(255, 255, 255, 0.05);
}

/// chrome 尺寸刻度（数值出处逐条标注，勿凭感觉改）。
abstract final class ChromeMetrics {
  /// Dock 距屏幕左右下各 10px。出处 style.css:2738。
  static const double dockInset = 10;

  /// Dock 内边距 6px。出处 style.css:2738。
  static const double dockPadding = 6;

  /// Dock 圆角 24。出处 style.css:2739。
  static const double dockRadius = 24;

  /// Dock 液态透明玻璃（与 GlassRoleSpec.dock 严格一致）：blur 3.0 + saturate 1.38。
  static const double dockBlurSigma = 3.0;
  static const double dockSaturation = 1.38;

  /// Dock 阴影 `0 10px 28px`。出处 style.css:2741。
  static const double dockShadowOffsetY = 10;
  static const double dockShadowBlur = 28;

  /// nav 项 min-height 46 / 同心圆角 17（dockRadius 24 - 描边 1 - dockPadding 6 = 17）/ 图标 20 / 文字 11。
  static const double navItemHeight = 46;
  static const double navItemRadius = 17;
  static const double navIconSize = 20;
  static const double navLabelSize = 12;

  /// 中央 + 钮 46×46、图标 22、阴影 `0 4px 14px`。
  /// 出处 style.css:2747-2749。2.3.6 起钮已移除（上滑抽屉替代），尺寸档保留。
  static const double fabSize = 46;
  static const double fabIconSize = 22;
  static const double fabShadowOffsetY = 4;
  static const double fabShadowBlur = 14;

  /// 2.3.6 Dock 顶部把手：38×4.5 短横线（主人效果图拍板），把手行高 14
  /// （把手 4.5 + 上下呼吸空间）。把手与上滑手势都属 Dock 自身，
  /// 热区严格限于 Dock 边界内（冻结事故红线：不做覆盖正文的独立浮层）。
  static const double dockHandleWidth = 38;
  static const double dockHandleHeight = 4.5;
  static const double dockHandleRow = 14;

  /// Dock 上滑开抽屉阈值：累计位移 ≥48px 或上滑速度 ≥500px/s。
  static const double drawerDragDistance = 48;
  static const double drawerDragVelocity = 500;

  /// 顶栏圆钮 42×42、图标 19、钮组间距 9（手机档）。出处 style.css:279/:284/:1399。
  static const double topBtnSize = 42;
  static const double topBtnIconSize = 19;
  static const double topBtnGap = 9;

  /// 头像钮 44×44。出处 style.css:431。
  static const double avatarBtnSize = 44;

  /// 未读角标 min-width 17。出处 style.css:286。
  static const double badgeMinWidth = 17;

  /// 滚动主体底部让位 116（2.3.6：Dock 加把手行后总高 72 = 6*2+14+46，
  /// 原 104 按 +12 复核上调）。
  static const double contentBottom = 116;

  /// 页头：副题与标题间距 5、页头与首卡间距 16。出处 style.css:343/:342。
  static const double headingSubGap = 5;
  static const double headingMargin = 16;
}

/// Web `--serif` 字体族（style.css:153：Georgia,"Songti SC","Microsoft YaHei",serif）。
/// Flutter 端直引族名、缺失时系统默认回退，不引新字体依赖包（盘点表口径）。
const String webSerifFamily = 'Georgia';
const List<String> webSerifFallback = <String>['Songti SC', 'Microsoft YaHei'];

/// serif 数字/名字样式（hero 天数 42、stats 22、倒计时 26 等共用字族）。
TextStyle webSerifStyle(
  double fontSize, {
  required Color color,
  FontWeight fontWeight = FontWeight.w500,
  double? height,
  double? letterSpacing,
}) =>
    TextStyle(
      fontFamily: webSerifFamily,
      fontFamilyFallback: webSerifFallback,
      fontSize: fontSize,
      height: height,
      letterSpacing: letterSpacing,
      color: color,
      fontWeight: fontWeight,
    );

// 饱和度滤镜已抽至 core/theme/glass_tokens.dart（glassSaturationFilter / buildGlassImageFilter）供白名单共享。

/// ── 悬浮底栏 Dock（方案 A 浮层）──────────────────────────────────
///
/// 形态对齐 Web sw296（style.css:2736-2749）：距边 10、radius 24、玻璃底
/// blur(18) saturate(1.25)、阴影 0 10px 28px；nav 项 min-height 46、radius 14、
/// 图标 20 上文字下、字 11；中央 + 钮 46×46 圆形 primary 底 **嵌行内居中**
/// （Web 实读 margin-top:0，不凸出、无凹口——盘点表 1.6 ⚠️ 口径）；选中态
/// soft 胶囊（radius 14）衬底，水滴动效以双 tween 近似（见文件头注释）。
///
/// 🔴 tab 结构红线：仍五 tab（首页/时光/相册/我们/角落），IndexedStack 与
/// 手势零变化；本组件只画 chrome，不持有任何页面。
class WebDock extends StatefulWidget {
  const WebDock({
    super.key,
    required this.currentIndex,
    required this.onTab,
    required this.onOpenDrawer,
    this.hideHandle = false,
    this.drawerExpanded = false,
    this.drawerContent,
    this.onCloseDrawer,
  });

  final int currentIndex;
  final ValueChanged<int> onTab;

  /// 2.3.6：原 onCompose（+ 钮）改为开抽屉回调（把手点击 / Dock 上滑）。
  final VoidCallback onOpenDrawer;

  /// 抽屉展开时隐藏 Dock 自带横条，避免屏上同时出现两条横条（手势仍归 Dock 本体）。
  final bool hideHandle;

  /// 「记录此刻」Dock 内展开（机主 2026-12-03 定稿）：true 时 Dock 本体原地
  /// 向上长高，[drawerContent] 在把手行之上展开，底行仍是 Dock 导航本体；
  /// 不再另起底部弹层。展开和收起期间持续使用同一块玻璃。
  final bool drawerExpanded;

  /// 展开区内容（六格入口），由壳层组装传入；收起且动画归零后移出树。
  final Widget? drawerContent;

  /// 收起回调（把手点按 / Dock 下滑触发）。
  final VoidCallback? onCloseDrawer;

  static const List<(int, IconData, String)> _tabs = <(int, IconData, String)>[
    (0, Icons.home_rounded, '首页'),
    (1, Icons.history_rounded, '时光'),
    (2, Icons.photo_library_rounded, '相册'),
    (3, Icons.favorite_rounded, '我们'),
    (4, Icons.lock_outline_rounded, '角落'),
  ];

  @override
  State<WebDock> createState() => _WebDockState();
}

class _WebDockState extends State<WebDock> with SingleTickerProviderStateMixin {
  // 滑动累计位移（开/收抽屉阈值见 ChromeMetrics.drawerDragDistance）。
  double _dragDy = 0;

  late final AnimationController _drawerAnim;
  late final Animation<double> _drawerFade;
  late final ValueNotifier<LiquidGlassLensState> _lensNotifier;

  @override
  void initState() {
    super.initState();
    _lensNotifier = ValueNotifier<LiquidGlassLensState>(
      LiquidGlassLensState.none,
    );
    _drawerAnim = AnimationController(
      vsync: this,
      duration: Motion.gentle,
      reverseDuration: Motion.slow,
      value: widget.drawerExpanded ? 1.0 : 0.0,
    );
    _drawerFade = CurvedAnimation(
      parent: _drawerAnim,
      curve: const Interval(0.36, 1.0, curve: Curves.easeOut),
      reverseCurve: const Interval(0.0, 0.50, curve: Curves.easeIn),
    );
  }

  @override
  void didUpdateWidget(WebDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.drawerExpanded != widget.drawerExpanded) {
      final reduceMotion =
          GlassThemeExtension.of(context).effectiveReduceMotion(context);
      if (reduceMotion) {
        _drawerAnim.value = widget.drawerExpanded ? 1.0 : 0.0;
      } else {
        _drawerAnim.animateTo(
          widget.drawerExpanded ? 1.0 : 0.0,
          duration: widget.drawerExpanded ? Motion.gentle : Motion.slow,
          curve: widget.drawerExpanded
              ? const Cubic(0.16, 1.0, 0.30, 1.0)
              : Curves.easeInCubic,
        );
      }
    }
  }

  @override
  void dispose() {
    _lensNotifier.dispose();
    _drawerAnim.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails d) {
    _dragDy = (_dragDy + d.delta.dy).clamp(-1000.0, 1000.0);
  }

  void _onDragEnd(DragEndDetails d) {
    final v = d.velocity.pixelsPerSecond.dy;
    if (widget.drawerExpanded) {
      final crossed = _dragDy >= ChromeMetrics.drawerDragDistance ||
          v >= ChromeMetrics.drawerDragVelocity;
      _dragDy = 0;
      if (crossed) widget.onCloseDrawer?.call();
    } else {
      final crossed = _dragDy <= -ChromeMetrics.drawerDragDistance ||
          v <= -ChromeMetrics.drawerDragVelocity;
      _dragDy = 0;
      if (crossed) widget.onOpenDrawer();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final colors = ChromeColors.of(theme);
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final reduceMotion = glass.effectiveReduceMotion(context);
    final useBackdrop = glass.shouldUseBackdrop(context, GlassRole.dock);
    final liquidBg = reduceTransparency
        ? glass.roleFillColor(context, cs, GlassRole.dock)
        : Colors.transparent;
    final dockBr = BorderRadius.circular(ChromeMetrics.dockRadius);
    final dockContent = Padding(
      padding: const EdgeInsets.all(ChromeMetrics.dockPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 「记录此刻」展开区：Dock 本体长高，内容在把手行之上揭示；
          // 圆角全程 dockRadius 不变（防同心圆角问题复发）。
          if (widget.drawerContent != null)
            AnimatedBuilder(
              animation: _drawerAnim,
              child: widget.drawerContent,
              builder: (context, child) {
                if (!widget.drawerExpanded && _drawerAnim.value <= 0.0) {
                  return const SizedBox.shrink();
                }
                final slide = _drawerFade.drive(
                  Tween<Offset>(
                    begin: const Offset(0, 0.045),
                    end: Offset.zero,
                  ),
                );
                return SizeTransition(
                  sizeFactor: _drawerAnim,
                  alignment: Alignment.topCenter,
                  child: IgnorePointer(
                    ignoring: !widget.drawerExpanded,
                    child: FadeTransition(
                      opacity: _drawerFade,
                      child: SlideTransition(
                        position: slide,
                        child: child,
                      ),
                    ),
                  ),
                );
              },
            ),
          // 把手行：38×4.5 短横线居中，点击即开抽屉。
          IgnorePointer(
            ignoring: widget.hideHandle,
            child: AnimatedOpacity(
              opacity: widget.hideHandle ? 0.0 : 1.0,
              duration: reduceMotion ? Duration.zero : Motion.fast,
              child: SizedBox(
                key: const Key('shell-dock-handle'),
                height: ChromeMetrics.dockHandleRow,
                width: double.infinity,
                child: Center(
                  child: Builder(
                    builder: (handleCtx) {
                      final overDark = glass.adaptiveIsOverDark(handleCtx);
                      final handleBase = overDark
                          ? Colors.white.withValues(alpha: 0.46)
                          : (glass.isDark
                              ? const Color(0xFF14161B).withValues(alpha: 0.32)
                              : colors.dockHandle);
                      return InkWell(
                        onTap: widget.drawerExpanded
                            ? (widget.onCloseDrawer ?? widget.onOpenDrawer)
                            : widget.onOpenDrawer,
                        borderRadius: BorderRadius.circular(99),
                        child: AnimatedContainer(
                          duration: reduceMotion ? Duration.zero : Motion.base,
                          curve: Curves.easeOutCubic,
                          width: widget.drawerExpanded
                              ? ChromeMetrics.dockHandleWidth + 8
                              : ChromeMetrics.dockHandleWidth,
                          height: ChromeMetrics.dockHandleHeight,
                          decoration: BoxDecoration(
                            color: widget.drawerExpanded
                                ? handleBase.withValues(alpha: 0.72)
                                : handleBase,
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 2),
          Builder(
            builder: (navCtx) => _navigation(navCtx, reduceMotion),
          ),
        ],
      ),
    );

    // 关键：CustomPaint 包在 Padding 之外，确保三层玻璃倒角边严格贴合 Dock 外沿（零 6px 内缩双框）。
    final liveDockShader = LiquidGlassShader.isReady && !reduceTransparency;
    Widget buildDockSurface(double drawerProgress) {
      final t = drawerProgress.clamp(0.0, 1.0);
      LinearGradient? surfaceGrad;
      if (!reduceTransparency && t > 0.001) {
        final collapsedGrad = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: const <double>[0.0, 0.5, 1.0],
          colors: <Color>[liquidBg, liquidBg, liquidBg],
        );
        surfaceGrad = LinearGradient.lerp(
          collapsedGrad,
          glass.menuGlassSurfaceGradient(cs, alphaBoost: 0.12),
          t,
        );
      }
      final rimRole =
          (liveDockShader && t > 0.35) ? GlassRole.chromeTop : GlassRole.dock;
      return Container(
        decoration: BoxDecoration(
          color: surfaceGrad == null ? liquidBg : null,
          gradient: surfaceGrad,
          borderRadius: dockBr,
        ),
        foregroundDecoration: reduceTransparency || t <= 0.001
            ? null
            : BoxDecoration(
                borderRadius: dockBr,
                gradient: glass.topSpecularSheen(GlassTier.thin, isLiquid: true),
              ),
        child: CustomPaint(
          foregroundPainter: LiquidGlassRimPainter(
            borderRadius: dockBr,
            gradient: reduceTransparency
                ? null
                : glass.roleRimGradient(cs, rimRole),
            solidColor: reduceTransparency ? colors.dockLine : null,
            contrastAlpha: glass.isDark
                ? GlassStrokeTokens.outerContrastDarkAlpha
                : GlassStrokeTokens.outerContrastLightAlpha,
            strokeWidth: GlassStrokeTokens.liquidRimWidth,
          ),
          child: useBackdrop
              ? GlassBackdropScope(sampled: true, child: dockContent)
              : dockContent,
        ),
      );
    }

    final Widget dockBody;
    if (!useBackdrop) {
      dockBody = buildDockSurface(widget.drawerExpanded ? 1.0 : 0.0);
    } else if (liveDockShader) {
      dockBody = AnimatedBuilder(
        animation: _drawerAnim,
        builder: (context, _) {
          final t = _drawerAnim.value.clamp(0.0, 1.0);
          return LiquidGlassBackdrop(
            role: GlassRole.dock,
            radius: ChromeMetrics.dockRadius,
            glass: glass,
            animation: _drawerAnim,
            lensListenable: _lensNotifier,
            opticsOverride: t > 0.35 ? LiquidGlassOptics.menu : null,
            surfaceOverlayColor: t > 0.35
                ? (glass.isDark
                    ? cs.surfaceContainerHigh.withValues(alpha: 0.52)
                    : Colors.white.withValues(alpha: 0.42))
                : liquidBg,
            child: buildDockSurface(t),
          );
        },
      );
    } else {
      dockBody = LiquidGlassBackdrop(
        role: GlassRole.dock,
        radius: ChromeMetrics.dockRadius,
        glass: glass,
        animation: _drawerAnim,
        lensListenable: _lensNotifier,
        surfaceOverlayColor: liquidBg,
        child: buildDockSurface(0.0),
      );
    }

    // 2.3.6：+ 钮移除，五 tab 严格等宽（Expanded ×5）；顶部把手行 +
    // Dock 整体上滑手势（ GestureDetector 挂 Dock 容器内）。
    return GestureDetector(
      behavior: HitTestBehavior.deferToChild,
      onVerticalDragUpdate: _onDragUpdate,
      onVerticalDragEnd: _onDragEnd,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(ChromeMetrics.dockRadius),
          boxShadow: !widget.drawerExpanded
              ? null
              : liveDockShader
                  ? glass.menuGlassShadows(reduced: false)
                  : glass.roleShadows(GlassRole.dock),
        ),
        child: ClipRRect(
          borderRadius: dockBr,
          child: dockBody,
        ),
      ),
    );
  }

  /// 单个 nav 项：46 高、radius 14、图标 20 + 12px 文字，选中 primary 字 +
  /// soft 胶囊衬底（胶囊色 220ms / 内容 scale 120ms 双 tween 近似水滴动效）。
  Widget _navigation(BuildContext context, bool reduceMotion) {
    final tabs = WebDock._tabs;
    return DockSelectionTrack(
      count: tabs.length,
      selection: tabs.indexWhere((tab) => tab.$1 == widget.currentIndex),
      onSelect: (slotIndex) {
        if (slotIndex >= 0 && slotIndex < tabs.length) {
          widget.onTab(tabs[slotIndex].$1);
        }
      },
      lensNotifier: _lensNotifier,
      child: Row(children: [
        for (final tab in tabs)
          Expanded(
            child: GlassAdaptiveToneProbe(
              surfaceOverlayColor: Colors.transparent,
              defaultDark: GlassThemeExtension.of(context).isDark,
              disabled: GlassThemeExtension.of(context)
                      .effectiveReduceTransparency(context) ||
                  !GlassThemeExtension.of(context).autoContrast,
              child: Semantics(
                selected: tab.$1 == widget.currentIndex,
                button: true,
                child: Builder(
                  builder: (tabCtx) => _navItem(tabCtx, tab, reduceMotion),
                ),
              ),
            ),
          ),
      ]),
    );
  }

  Widget _navItem(
    BuildContext context,
    (int, IconData, String) tab,
    bool reduceMotion,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final glass = GlassThemeExtension.of(context);
    final overDark = glass.adaptiveIsOverDark(context);
    final active = tab.$1 == widget.currentIndex;
    final fg = active
        ? glass.adaptiveGlassAccent(cs, darkOverride: overDark)
        : glass.adaptiveGlassForeground(
            cs,
            emphasis: false,
            darkOverride: overDark,
          );
    final textShadows = glass.adaptiveGlassTextShadows(
      context,
      darkOverride: overDark,
    );
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: Key('shell-nav-${tab.$1}'),
        borderRadius: BorderRadius.circular(ChromeMetrics.navItemRadius),
        onTap: () => widget.onTab(tab.$1),
        child: SizedBox(
          height: ChromeMetrics.navItemHeight,
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.25,
            child: Center(
              child: AnimatedScale(
                scale: active ? 1.0 : 0.97,
                duration: reduceMotion ? Duration.zero : Motion.fast,
                curve: Motion.springCurve,
                child: TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: fg),
                  duration: reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  builder: (context, animatedFg, _) {
                    final color = animatedFg ?? fg;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        Icon(
                          tab.$2,
                          size: ChromeMetrics.navIconSize,
                          color: color,
                          shadows: textShadows,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          tab.$3,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: ChromeMetrics.navLabelSize,
                            height: 1.1,
                            fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                            color: color,
                            shadows: textShadows,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部液态玻璃导航选中胶囊与交互滑动放大镜轨道：
/// · 采用欠阻尼物理弹簧（k=280, ζ=0.56，8 子步半隐式欧拉，参考酷安液态玻璃底栏 / AVF-BTN-007），
///   切页带自然速度拉长与微过冲；静止时自动停 Ticker 零空转。
/// · 支持水平按拖跟手滑动切页（含 iOS 0.55 橡皮筋越界阻尼、切格触觉反馈、松手继承惯性速度回弹），
///   并同步驱动单 Pass GPU 着色器的 `uLensRect / uLensParams` 实时放大折射透镜与暖白光晕；
///   与外层垂直上滑抽屉手势、各页签点击手势完全正交互不抢夺。
class DockSelectionTrack extends StatefulWidget {
  const DockSelectionTrack({
    super.key,
    required this.count,
    required this.selection,
    required this.child,
    this.onSelect,
    this.lensNotifier,
  });

  final int count;
  final int selection;
  final Widget child;
  final ValueChanged<int>? onSelect;
  final ValueNotifier<LiquidGlassLensState>? lensNotifier;

  @override
  State<DockSelectionTrack> createState() => _DockSelectionTrackState();
}

class _DockSelectionTrackState extends State<DockSelectionTrack>
    with SingleTickerProviderStateMixin {
  static const double _posStiffness = 280.0;
  static const double _posDampingRatio = 0.56;
  static const double _lensStiffness = 420.0;
  static const double _lensDampingRatio = 0.62;
  static const double _rubberCoeff = 0.55;
  static const int _substeps = 8;

  late final Ticker _ticker;
  Duration _lastElapsed = Duration.zero;
  double _settleElapsed = 0.0;

  double _trackWidth = 0.0;
  double _trackHeight = ChromeMetrics.navItemHeight;
  bool _initialized = false;

  double _pos = 0.0; // 当前胶囊中心 x（轨道局部坐标）
  double _vx = 0.0; // 水平弹簧速度（px/s）
  double _smoothVel = 0.0; // 滑动平均速度（避免松手抖动）
  double _lensA = 0.0; // 透镜浮现程度（0..1）
  double _lensAv = 0.0; // 透镜弹簧速度

  bool _dragging = false;
  double _dragRawX = 0.0;
  int _lastHoverSlot = -1;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void didUpdateWidget(covariant DockSelectionTrack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selection != widget.selection && _initialized && !_dragging) {
      final reduceMotion = !context.motionOn;
      final target = _slotCenter(widget.selection);
      if (reduceMotion) {
        _snapTo(target);
      } else {
        // 从静止点按切页时轻触发一次液态透镜微光，拖放释放（_lensA 已高）不额外弹起
        if (_lensA < 0.25) {
          _lensAv = math.max(_lensAv, 4.2);
        }
        _startTicker();
      }
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  double get _slotWidth =>
      widget.count > 0 && _trackWidth > 0 ? _trackWidth / widget.count : 0.0;

  double _slotCenter(int index) {
    if (widget.count <= 0 || _trackWidth <= 0) return 0.0;
    final clamped = index.clamp(0, widget.count - 1);
    return (clamped + 0.5) * _slotWidth;
  }

  int _nearestSlot(double x) {
    if (widget.count <= 0 || _slotWidth <= 0) return 0;
    return (x / _slotWidth).floor().clamp(0, widget.count - 1);
  }

  /// iOS 橡皮筋位移公式（参考 橡皮筋与弹簧.js：c=0.55）。
  static double _rubber(double excess, double maxPull) {
    if (maxPull <= 0.0) return 0.0;
    return excess.sign *
        (1.0 - 1.0 / ((excess.abs() * _rubberCoeff) / maxPull + 1.0)) *
        maxPull;
  }

  double _applyRubberBounds(double rawX) {
    final slot = _slotWidth;
    if (slot <= 0) return rawX;
    final minX = slot * 0.5;
    final maxX = _trackWidth - slot * 0.5;
    final maxPull = slot * 0.42;
    if (rawX < minX) return minX + _rubber(rawX - minX, maxPull);
    if (rawX > maxX) return maxX + _rubber(rawX - maxX, maxPull);
    return rawX;
  }

  void _startTicker() {
    _settleElapsed = 0.0;
    if (!_ticker.isActive) {
      _lastElapsed = Duration.zero;
      _ticker.start();
    }
  }

  void _stopTicker() {
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _lastElapsed = Duration.zero;
    _settleElapsed = 0.0;
  }

  void _snapTo(double targetX) {
    _stopTicker();
    setState(() {
      _pos = targetX;
      _vx = 0.0;
      _smoothVel = 0.0;
      _lensA = 0.0;
      _lensAv = 0.0;
    });
    _publishLensState();
  }

  void _onTick(Duration elapsed) {
    if (!mounted) {
      _stopTicker();
      return;
    }
    final rawDt = _lastElapsed == Duration.zero
        ? (1.0 / 60.0)
        : (elapsed - _lastElapsed).inMicroseconds / 1e6;
    _lastElapsed = elapsed;
    final dt = rawDt.clamp(1.0 / 240.0, 1.0 / 30.0);

    final targetX = _slotCenter(widget.selection);
    final h = dt / _substeps;

    if (_dragging) {
      final nx = _applyRubberBounds(_dragRawX);
      final instVel = (nx - _pos) / math.max(dt, 1e-3);
      _smoothVel = _smoothVel * 0.6 + instVel * 0.4;
      _pos = nx;
      _vx = 0.0;
      _settleElapsed = 0.0;
    } else {
      final c = 2.0 * _posDampingRatio * math.sqrt(_posStiffness);
      for (var i = 0; i < _substeps; i++) {
        final a = -_posStiffness * (_pos - targetX) - c * _vx;
        _vx += a * h;
        _pos += _vx * h;
      }
      _smoothVel = _smoothVel * 0.65 + _vx * 0.35;
      _settleElapsed += dt;
    }

    // 透镜出现 / 收回弹簧（k=420, ζ=0.62）
    final targetLens = _dragging ? 1.0 : 0.0;
    final ca = 2.0 * _lensDampingRatio * math.sqrt(_lensStiffness);
    for (var i = 0; i < _substeps; i++) {
      final aa = -_lensStiffness * (_lensA - targetLens) - ca * _lensAv;
      _lensAv += aa * h;
      _lensA += _lensAv * h;
    }
    if (_lensA < 0.0) {
      _lensA = 0.0;
      if (_lensAv < 0.0) _lensAv = 0.0;
    }

    final settled = !_dragging &&
        ((_pos - targetX).abs() < 0.25 &&
                _vx.abs() < 2.0 &&
                (_lensA - targetLens).abs() < 0.005 &&
                _lensAv.abs() < 0.05 ||
            _settleElapsed >= 1.2);
    if (settled) {
      _pos = targetX;
      _vx = 0.0;
      _smoothVel = 0.0;
      _lensA = 0.0;
      _lensAv = 0.0;
      _stopTicker();
    }

    setState(() {});
    _publishLensState();
  }

  double get _stretchAmount {
    final a = _lensA.clamp(0.0, 1.0);
    final raw = (_smoothVel.abs() * 0.00038).clamp(0.0, 0.30);
    return raw * (a * 1.4 + 0.35).clamp(0.0, 1.0);
  }

  void _publishLensState() {
    final notifier = widget.lensNotifier;
    if (notifier == null || !mounted) return;
    final a = _lensA.clamp(0.0, 1.0);
    if (a <= 0.002 || _slotWidth <= 0) {
      if (notifier.value.isActive) {
        notifier.value = LiquidGlassLensState.none;
      }
      return;
    }
    final ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return;
    final globalCenter = ro.localToGlobal(Offset(_pos, ro.size.height * 0.5));
    if (!globalCenter.dx.isFinite || !globalCenter.dy.isFinite) return;
    final st = _stretchAmount;
    final halfW = (_slotWidth * (0.52 + 0.14 * a)) * (1.0 + st);
    final halfH = (ro.size.height * (0.50 + 0.12 * a)) * (1.0 - st * 0.32);
    final next = LiquidGlassLensState(
      centerX: globalCenter.dx,
      centerY: globalCenter.dy,
      halfWidth: halfW,
      halfHeight: halfH,
      activeAmount: a,
      magnify: 1.24,
      velXNorm: (_smoothVel / 900.0).clamp(-1.0, 1.0),
      stretch: st,
    );
    if (notifier.value != next) {
      notifier.value = next;
    }
  }

  void _onHorizontalDragStart(DragStartDetails d) {
    if (widget.onSelect == null || widget.count <= 1 || _slotWidth <= 0) return;
    final reduceMotion = !context.motionOn;
    _dragging = true;
    _dragRawX = d.localPosition.dx;
    _lastHoverSlot = _nearestSlot(_dragRawX);
    if (reduceMotion) {
      setState(() => _pos = _slotCenter(_lastHoverSlot));
      return;
    }
    _pos = _applyRubberBounds(_dragRawX);
    _smoothVel = 0.0;
    _startTicker();
  }

  void _onHorizontalDragUpdate(DragUpdateDetails d) {
    if (!_dragging || _slotWidth <= 0) return;
    _dragRawX = d.localPosition.dx;
    final nextPos = _applyRubberBounds(_dragRawX);
    final instVel = d.delta.dx * 60.0;
    _smoothVel = _smoothVel * 0.6 + instVel * 0.4;
    _pos = nextPos;
    final hover = _nearestSlot(nextPos);
    if (hover != _lastHoverSlot) {
      _lastHoverSlot = hover;
      HapticFeedback.selectionClick();
    }
    if (!context.motionOn) {
      setState(() => _pos = _slotCenter(hover));
      return;
    }
    setState(() {});
    _publishLensState();
    _startTicker();
  }

  void _finishHorizontalDrag([double? primaryVelocity]) {
    if (!_dragging) return;
    _dragging = false;
    final finalPos = _applyRubberBounds(_dragRawX);
    _pos = finalPos;
    final slot = _nearestSlot(finalPos);
    if (slot != widget.selection) {
      widget.onSelect?.call(slot);
    }
    if (!context.motionOn) {
      _snapTo(_slotCenter(slot));
      return;
    }
    final throwVel = primaryVelocity ?? _smoothVel;
    // 继承松手惯性速度（参考 酷安 dock-gl.js / 拖拽实验台）
    _vx = ((_smoothVel * 0.55) + (throwVel * 0.45)).clamp(-1200.0, 1200.0) * 0.45;
    _startTicker();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final glass = GlassThemeExtension.of(context);
    final dark = glass.adaptiveIsOverDark(context);
    final reduced = glass.effectiveReduceTransparency(context);
    final cs = theme.colorScheme;

    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final height = constraints.hasBoundedHeight && constraints.maxHeight.isFinite
          ? constraints.maxHeight
          : ChromeMetrics.navItemHeight;
      final widthChanged = (width - _trackWidth).abs() > 0.5;
      _trackWidth = width;
      _trackHeight = height;

      final slot = widget.count > 0 ? width / widget.count : 0.0;
      if (!_initialized || (widthChanged && !_dragging && !_ticker.isActive)) {
        _pos = _slotCenter(widget.selection);
        _initialized = true;
      }

      final a = _lensA.clamp(0.0, 1.0);
      final st = _stretchAmount;
      final pillW = (slot * (1.0 + 0.14 * a)) * (1.0 + st);
      final pillH =
          (_trackHeight * (1.0 + 0.08 * a)) * (1.0 - st * 0.30);
      final minLeft = -slot * 0.12;
      final maxLeft = math.max(minLeft, width - pillW + slot * 0.12);
      final pillLeft = (_pos - pillW * 0.5).clamp(minLeft, maxLeft);
      final pillTop = (_trackHeight - pillH) * 0.5;
      // 透镜浮起时静态遮罩自动变清透，让底层单 Pass GPU 放大折射透镜直接透出
      final fillFade = reduced ? 1.0 : (1.0 - a * 0.58).clamp(0.32, 1.0);
      final rimBoost = reduced ? 0.0 : (a * 0.22);

      final track = Stack(
        clipBehavior: Clip.none,
        children: [
          if (widget.selection >= 0 && slot > 0)
            Positioned(
              left: pillLeft,
              top: pillTop,
              width: pillW,
              height: pillH,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: reduced ? cs.primaryContainer : null,
                    gradient: reduced
                        ? null
                        : LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: dark
                                ? <Color>[
                                    Colors.white.withValues(alpha: 0.28 * fillFade),
                                    cs.primary.withValues(alpha: 0.20 * fillFade),
                                    Colors.white.withValues(alpha: 0.12 * fillFade),
                                  ]
                                : <Color>[
                                    Colors.white.withValues(alpha: 0.56 * fillFade),
                                    cs.primaryContainer
                                        .withValues(alpha: 0.30 * fillFade),
                                    Colors.white.withValues(alpha: 0.22 * fillFade),
                                  ],
                          ),
                    borderRadius: BorderRadius.circular(
                      ChromeMetrics.navItemRadius + a * 6.0,
                    ),
                    border: Border.all(
                      color: Colors.white.withValues(
                        alpha: reduced
                            ? 0.0
                            : ((dark ? 0.44 : 0.78) + rimBoost).clamp(0.0, 1.0),
                      ),
                      width: GlassStrokeTokens.cardRimWidth + a * 0.35,
                    ),
                    boxShadow: reduced
                        ? null
                        : <BoxShadow>[
                            BoxShadow(
                              blurStyle: BlurStyle.outer,
                              color: Colors.black.withValues(
                                alpha: (dark ? 0.24 : 0.08) * (1.0 + a * 0.5),
                              ),
                              blurRadius: 10 + a * 6,
                              offset: Offset(0, 3 + a * 2),
                            ),
                          ],
                  ),
                ),
              ),
            ),
          widget.child,
        ],
      );

      if (widget.onSelect == null || widget.count <= 1) {
        return track;
      }
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: _onHorizontalDragStart,
        onHorizontalDragUpdate: _onHorizontalDragUpdate,
        onHorizontalDragEnd: (d) =>
            _finishHorizontalDrag(d.velocity.pixelsPerSecond.dx),
        onHorizontalDragCancel: () => _finishHorizontalDrag(0.0),
        child: track,
      );
    });
  }
}

/// ── 顶栏 42×42 圆形图标钮（style.css:278-284）────────────────────
///
/// 形态：pill 圆、--raised 底、1px --line-strong 描边、--btn-lift 阴影、
/// 图标 19。功能与去向由外层注入（通知 → /notices、私聊 → /messages），
/// 零新增入口；未读角标走 [WebBadge]（primary 底 + surface 2px 外圈）。
class WebTopIconButton extends StatelessWidget {
  const WebTopIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.badge,
    this.forceDark = false,
  });

  final String tooltip;
  final IconData icon;

  /// 顶栏统一化：允许 null 表示禁用态（图标降 40% 透明度、不响应点按），
  /// 与原各页 `IconButton(onPressed: _busy ? null : ...)` 行为一致。
  final VoidCallback? onPressed;
  final Widget? badge;

  /// 顶栏统一化（2026-12-13）：黑底沉浸页强制深色档（玻璃底与图标一并转深色/
  /// 浅色），与 [AppleGlassAppBar.forceDark] 同步使用。默认 false 跟随主题。
  final bool forceDark;

  @override
  Widget build(BuildContext context) {
    final baseTheme = Theme.of(context);
    final theme = forceDark
        ? baseTheme.copyWith(
            brightness: Brightness.dark,
            colorScheme: ColorScheme.dark(primary: baseTheme.colorScheme.primary),
          )
        : baseTheme;
    final colors = ChromeColors.of(theme);
    final glass = GlassThemeExtension.of(context);
    final reduced = glass.effectiveReduceTransparency(context);
    final reduceMotion = glass.effectiveReduceMotion(context);
    final dark = glass.adaptiveIsOverDark(context, forceDark: forceDark);
    final targetIconColor = onPressed == null
        ? glass
            .adaptiveGlassForeground(
              theme.colorScheme,
              emphasis: false,
              darkOverride: dark,
            )
            .withValues(alpha: 0.4)
        : glass.adaptiveGlassForeground(
            theme.colorScheme,
            emphasis: false,
            darkOverride: dark,
          );
    final iconShadows = onPressed == null
        ? null
        : glass.adaptiveGlassTextShadows(context, darkOverride: dark);
    final circleBtn = Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: reduced ? colors.topBtnBg : null,
        gradient: reduced
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                stops: const <double>[0.0, 0.5, 1.0],
                colors: dark
                    ? <Color>[
                        Colors.white.withValues(alpha: 0.18),
                        Colors.white.withValues(alpha: 0.07),
                        Colors.white.withValues(alpha: 0.12),
                      ]
                    : <Color>[
                        Colors.white.withValues(alpha: 0.34),
                        Colors.white.withValues(alpha: 0.12),
                        Colors.white.withValues(alpha: 0.22),
                      ],
              ),
        border: Border.all(
          color: reduced
              ? colors.topBtnBorder
              : Colors.white.withValues(alpha: dark ? 0.36 : 0.78),
          width: GlassStrokeTokens.cardRimWidth,
        ),
        boxShadow: reduced
            ? null
            : <BoxShadow>[
                BoxShadow(
                  blurStyle: BlurStyle.outer,
                  color: Colors.black.withValues(alpha: dark ? 0.20 : 0.05),
                  offset: const Offset(0, 1.5),
                  blurRadius: 5,
                ),
              ],
      ),
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed == null
              ? null
              : () {
                  HapticFeedback.selectionClick();
                  onPressed!();
                },
          customBorder: const CircleBorder(),
          child: Center(
            child: TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: targetIconColor),
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              builder: (context, animatedColor, _) => Icon(
                icon,
                size: ChromeMetrics.topBtnIconSize,
                color: animatedColor ?? targetIconColor,
                shadows: iconShadows,
              ),
            ),
          ),
        ),
      ),
    );
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: ChromeMetrics.topBtnSize,
        height: ChromeMetrics.topBtnSize,
        child: Stack(
          clipBehavior: Clip.none,
          children: <Widget>[
            GlassTapScale(
              enabled: onPressed != null,
              pressedScale: 0.92,
              child: circleBtn,
            ),
            Positioned(
              right: -2,
              top: -1,
              child: AnimatedSwitcher(
                duration: context.motionOn
                    ? const Duration(milliseconds: 200)
                    : Duration.zero,
                transitionBuilder: (child, animation) => ScaleTransition(
                  scale: animation,
                  child: FadeTransition(opacity: animation, child: child),
                ),
                child: badge ?? const SizedBox.shrink(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// ── 顶栏统一化（2026-12-13）：圆形玻璃返回钮 ──────────────────────
///
/// 与 [WebTopIconButton] 同一形态（42×42 圆、玻璃底、1px 描边、图标 19），
/// 供全部二级页顶栏 leading 使用，替代各页手写的 `IconButton` / `BackButton`。
/// [onPressed] 缺省走 `Navigator.maybePop`（与系统返回手势同语义）。
class WebBackButton extends StatelessWidget {
  const WebBackButton({
    super.key,
    this.onPressed,
    this.forceDark = false,
    this.tooltip,
  });

  final VoidCallback? onPressed;
  final bool forceDark;

  /// 缺省走 [MaterialLocalizations.backButtonTooltip]（中文环境「返回」、
  /// 英文环境 "Back"），与 Material `BackButton` 同源——既跟随系统语言，
  /// 也让 `WidgetTester.pageBack()`（按 'Back' tooltip 找钮）继续可用。
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    return WebTopIconButton(
      tooltip: tooltip ?? MaterialLocalizations.of(context).backButtonTooltip,
      icon: Icons.arrow_back_ios_new_rounded,
      forceDark: forceDark,
      onPressed: onPressed ?? () => Navigator.of(context).maybePop(),
    );
  }
}

/// ── 顶栏统一化（2026-12-13）：文字型玻璃胶囊钮 ──────────────────────
///
/// 供「全部已读」「添加渠道」这类**文字动作**使用：与 [WebTopIconButton]
/// 同一玻璃底/描边/阴影语言，形态改为胶囊 + 文字（高度跟随顶栏圆钮）。
/// 纯图标动作仍用 [WebTopIconButton]，不要用本组件包图标。
class WebCapsuleTextButton extends StatelessWidget {
  const WebCapsuleTextButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.forceDark = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool forceDark;

  @override
  Widget build(BuildContext context) {
    final baseTheme = Theme.of(context);
    final theme = forceDark
        ? baseTheme.copyWith(
            brightness: Brightness.dark,
            colorScheme: ColorScheme.dark(primary: baseTheme.colorScheme.primary),
          )
        : baseTheme;
    final colors = ChromeColors.of(theme);
    final glass = GlassThemeExtension.of(context);
    final reduced = glass.effectiveReduceTransparency(context);
    final reduceMotion = glass.effectiveReduceMotion(context);
    final dark = glass.adaptiveIsOverDark(context, forceDark: forceDark);
    final targetColor = onPressed == null
        ? glass
            .adaptiveGlassForeground(
              theme.colorScheme,
              emphasis: false,
              darkOverride: dark,
            )
            .withValues(alpha: 0.4)
        : glass.adaptiveGlassForeground(
            theme.colorScheme,
            emphasis: true,
            darkOverride: dark,
          );
    final labelShadows = onPressed == null
        ? null
        : glass.adaptiveGlassTextShadows(context, darkOverride: dark);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: Container(
          height: ChromeMetrics.topBtnSize,
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.pill),
            color: reduced ? colors.topBtnBg : null,
            gradient: reduced
                ? null
                : LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    stops: const <double>[0.0, 0.5, 1.0],
                    colors: dark
                        ? <Color>[
                            Colors.white.withValues(alpha: 0.18),
                            Colors.white.withValues(alpha: 0.07),
                            Colors.white.withValues(alpha: 0.12),
                          ]
                        : <Color>[
                            Colors.white.withValues(alpha: 0.34),
                            Colors.white.withValues(alpha: 0.12),
                            Colors.white.withValues(alpha: 0.22),
                          ],
                  ),
            border: Border.all(
              color: reduced
                  ? colors.topBtnBorder
                  : Colors.white.withValues(alpha: dark ? 0.36 : 0.78),
              width: GlassStrokeTokens.cardRimWidth,
            ),
          ),
          alignment: Alignment.center,
          child: TweenAnimationBuilder<Color?>(
            tween: ColorTween(end: targetColor),
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            builder: (context, animatedColor, _) => Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: animatedColor ?? targetColor,
                shadows: labelShadows,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 未读角标：min-width 17、padding 3px 4px、primary 底白字 10px w700、
/// `0 0 0 2px var(--surface)` 外圈（用 2px border 同效）。出处 style.css:285-287。
class WebBadge extends StatelessWidget {
  const WebBadge(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ring = ChromeColors.of(Theme.of(context)).badgeRing;
    final duration = context.motionOn
        ? const Duration(milliseconds: 250)
        : Duration.zero;
    final number = Text(
      label,
      key: ValueKey(label),
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: 10,
        height: 1,
        fontWeight: FontWeight.w700,
        fontFeatures: AppType.tabularFeatures,
        color: cs.onPrimary,
      ),
    );
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      child: Container(
        constraints: const BoxConstraints(minWidth: ChromeMetrics.badgeMinWidth),
        padding: const EdgeInsets.symmetric(horizontal: Spacing.xs, vertical: 3),
        decoration: BoxDecoration(
          color: cs.primary,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(color: ring, width: 2),
        ),
        child: ClipRect(
          child: AnimatedSwitcher(
            duration: duration,
            layoutBuilder: (current, previous) => Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                for (final child in previous) Positioned.fill(child: child),
                ?current,
              ],
            ),
            transitionBuilder: (child, animation) => AnimatedBuilder(
              animation: animation,
              child: child,
              builder: (_, child) {
                final progress = animation.value;
                final outgoing = animation.status == AnimationStatus.reverse;
                return FractionalTranslation(
                  translation: Offset(0, (outgoing ? -1 : 1) * (1 - progress)),
                  child: FadeTransition(
                    opacity: animation,
                    child: Transform.scale(
                      scale: 1 + 0.2 * (1 - (2 * progress - 1).abs()),
                      child: child,
                    ),
                  ),
                );
              },
            ),
            child: number,
          ),
        ),
      ),
    );
  }
}

/// 顶栏头像钮：44×44、padding 2、1px --line、surface 底（style.css:431），
/// 内圈头像沿用既有 primaryContainer 首字母口径。功能零变化（→ /profile）。
class WebAvatarButton extends StatelessWidget {
  const WebAvatarButton({
    super.key,
    required this.initial,
    required this.onPressed,
    this.avatarId = '',
  });

  /// 首字母（空名兜底 '?'，与旧 CircleAvatar 口径一致）
  final String initial;
  final VoidCallback onPressed;

  /// 2.3.7：头像媒体 id（users.avatar）——非空走 AvatarMedia 照片，
  /// 空/加载失败回退首字母。低频缓存 + 鉴权头与动态图同一路径。
  final String avatarId;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: '账号资料',
      child: SizedBox(
        width: ChromeMetrics.avatarBtnSize,
        height: ChromeMetrics.avatarBtnSize,
        child: Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: cs.surface,
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Material(
            color: Colors.transparent,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onPressed,
              customBorder: const CircleBorder(),
              child: Center(
                // 2.3.7：照片头像（低频缓存 + 鉴权头），空/失败回退首字母。
                child: AvatarMedia(
                  avatarId: avatarId,
                  name: initial,
                  radius: 17,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
