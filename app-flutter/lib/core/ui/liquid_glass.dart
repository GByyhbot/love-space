/// Apple Liquid Glass（iOS 26 风格）轻量呈现基元（2.8.7 界面适配优化令）。
///
/// 性能护栏（Android 落地）：
/// · [LiquidGlassSurface] 是唯一允许使用 `BackdropFilter` 的新组件，且**仅限**
///   用于少量固定浮层（轨迹回放悬浮条、互动抽屉、悬浮操作胶囊）；
/// · [LiquidGlassCard] 用于滚动列表卡片，**禁用 `BackdropFilter`**，改用预烘焙
///   半透明底色 + 同心圆角 + 1px 高光描边 + 轻阴影，保证低端机滚动流畅。
library;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'package:love_space/core/theme/glass_luminance.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/liquid_glass_shader.dart';
import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'pressable_scale.dart';

/// 外层卡片默认圆角（对齐 Liquid Glass 大圆角 20，同心内嵌元素用 [kGlassInnerRadius]）。
const double kGlassRadius = AppRadius.large;

/// 嵌套元素圆角：`AppRadius.concentric(20, 8) = 12`（同心圆角：外圆角 = 内圆角 + 间距）。
const double kGlassInnerRadius = AppRadius.small;

/// 悬浮条 / 抽屉顶部特大圆角（28）。
const double kGlassSheetRadius = AppRadius.xl;

/// 等宽数字特性：防计时/百分比/分钟数跳动抖动。
const List<FontFeature> kTabularFigures = <FontFeature>[
  FontFeature.tabularFigures(),
];

/// 为数字文本附加等宽数字特性（[base] 为空时自动补默认样式）。
TextStyle tabularStyle(TextStyle? base) =>
    (base ?? const TextStyle()).copyWith(fontFeatures: kTabularFigures);

/// 滚动列表专用的分层清透玻璃卡片（静态零 `BackdropFilter`，默认 0.26 清透底 + 0.48 定向折射亮边）。
class LiquidGlassCard extends StatelessWidget {
  const LiquidGlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(Spacing.cardPad),
    this.radius = kGlassRadius,
    this.tier = GlassTier.thin,
    this.role,
    this.tint,
    this.borderColor,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final GlassTier tier;
  final GlassRole? role;
  final Color? tint;
  final Color? borderColor;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);

    // 高对比 / 降透明优先于任何显式 tint，确保极端可读性。
    final baseSurface = reduceTransparency
        ? (role != null
            ? glass.roleFillColor(context, cs, role!)
            : glass.fallbackColor(cs, tier))
        : (tint ??
            (role != null
                ? glass.roleFillColor(context, cs, role!)
                : glass.materialFillColor(cs, tier)));
    final br = BorderRadius.circular(radius);
    final shadows = role != null
        ? glass.roleShadows(role!)
        : glass.glassShadows(tier);
    final rimGradient = borderColor != null || reduceTransparency
        ? null
        : (role != null
            ? glass.roleRimGradient(cs, role!)
            : glass.rimRefractionGradient(cs, tier, isLiquid: false));

    final surfaceGrad = (tint == null && !reduceTransparency)
        ? glass.roleSurfaceGradient(context, cs, role ?? GlassRole.content)
        : null;

    final box = Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: surfaceGrad == null ? baseSurface : null,
        gradient: surfaceGrad,
        borderRadius: br,
        boxShadow: shadows,
      ),
      foregroundDecoration: reduceTransparency
          ? null
          : BoxDecoration(
              borderRadius: br,
              gradient: glass.topSpecularSheen(tier, isLiquid: false),
            ),
      child: CustomPaint(
        foregroundPainter: LiquidGlassRimPainter(
          borderRadius: br,
          gradient: rimGradient,
          solidColor: reduceTransparency ? glass.borderColor(cs) : borderColor,
          contrastAlpha: dark
              ? GlassStrokeTokens.outerContrastDarkAlpha
              : GlassStrokeTokens.outerContrastLightAlpha,
          strokeWidth: GlassStrokeTokens.cardRimWidth,
        ),
        child: Material(
          type: MaterialType.transparency,
          borderRadius: br,
          child: onTap == null
              ? Padding(padding: padding, child: child)
              : InkWell(
                  borderRadius: br,
                  onTap: onTap,
                  child: Padding(padding: padding, child: child),
                ),
        ),
      ),
    );

    if (onTap == null) return box;
    return GlassTapScale(pressedScale: 0.98, child: box);
  }
}

/// 固定浮层与首屏英雄浮层专用的极清透液态玻璃表面（含 `BackdropFilter` + 定向折射亮边）。
class LiquidGlassSurface extends StatelessWidget {
  const LiquidGlassSurface({
    super.key,
    required this.child,
    this.borderRadius,
    this.padding = EdgeInsets.zero,
    this.sigma,
    this.tint,
    this.accentTint,
    this.tier = GlassTier.thin,
    this.role,
    this.enableSpecular = true,
    this.showTopSheen = true,
    this.lensListenable,
    this.opticsOverride,
    this.glassOverride,
  });

  final Widget child;
  final BorderRadius? borderRadius;
  final EdgeInsetsGeometry padding;
  final double? sigma;
  final Color? tint;
  final Color? accentTint;
  final GlassTier tier;
  final GlassRole? role;
  final bool enableSpecular;
  final bool showTopSheen;
  final ValueListenable<LiquidGlassLensState>? lensListenable;
  final LiquidGlassOptics? opticsOverride;
  final GlassThemeExtension? glassOverride;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final glass = glassOverride ?? GlassThemeExtension.of(context);
    final dark = glassOverride?.isDark ?? (theme.brightness == Brightness.dark);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final parentSampled = GlassBackdropScope.isSampledOf(context);
    final spec = GlassTierSpec.of(tier);
    final br = borderRadius ?? BorderRadius.circular(kGlassSheetRadius);

    final fill = reduceTransparency
        ? (role != null
            ? glass.roleFillColor(context, cs, role!, accentTint: accentTint)
            : glass.fallbackColor(cs, tier, accentTint: accentTint))
        : (tint ??
            (role != null
                ? glass.roleFillColor(context, cs, role!, accentTint: accentTint)
                : glass.liquidTintColor(cs, tier, accentTint: accentTint)));

    final hasCustomOptics = opticsOverride != null &&
        opticsOverride!.refractionAmount > 0 &&
        opticsOverride!.refractionHeight > 0;
    final useNavBackdrop = role != null &&
        (LiquidGlassShader.supportsRole(role!) || hasCustomOptics);
    final canSample = !parentSampled &&
        (role != null
            ? glass.shouldUseBackdrop(context, role!)
            : !reduceTransparency);
    final filter = (!canSample || useNavBackdrop)
        ? null
        : (role != null
            ? glass.roleImageFilter(
                context,
                role!,
                sigmaOverride: sigma,
                radius: br.topLeft.x,
              )
            : buildGlassImageFilter(
                sigma: sigma ?? spec.liquidSigma,
                saturation: spec.saturation,
                reduceTransparency: reduceTransparency,
              ));

    final contentChild =
        padding == EdgeInsets.zero ? child : Padding(padding: padding, child: child);

    final inner = Container(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: br,
      ),
      foregroundDecoration: (enableSpecular && showTopSheen && !reduceTransparency)
          ? BoxDecoration(
              borderRadius: br,
              gradient: glass.topSpecularSheen(tier, isLiquid: true),
            )
          : null,
      child: CustomPaint(
        foregroundPainter: enableSpecular
            ? LiquidGlassRimPainter(
                borderRadius: br,
                gradient: reduceTransparency
                    ? null
                    : (role != null
                        ? glass.roleRimGradient(cs, role!)
                        : glass.rimRefractionGradient(cs, tier, isLiquid: true)),
                solidColor: reduceTransparency ? glass.borderColor(cs) : null,
                contrastAlpha: dark
                    ? GlassStrokeTokens.outerContrastDarkAlpha
                    : GlassStrokeTokens.outerContrastLightAlpha,
                strokeWidth: GlassStrokeTokens.liquidRimWidth,
              )
            : null,
        child: GlassBackdropScope(
          sampled: ((useNavBackdrop && canSample) || filter != null) || parentSampled,
          child: contentChild,
        ),
      ),
    );

    return Container(
      decoration: BoxDecoration(
        borderRadius: br,
        boxShadow: (useNavBackdrop &&
                LiquidGlassShader.isReady &&
                !reduceTransparency)
            ? glass.menuGlassShadows(darkOverride: dark, reduced: false)
            : (role != null
                ? glass.roleShadows(role!, glowColor: accentTint)
                : glass.glassShadows(
                    tier,
                    elevated: true,
                    glowColor: accentTint,
                  )),
      ),
      child: ClipRRect(
        borderRadius: br,
        child: useNavBackdrop
            ? LiquidGlassBackdrop(
                role: role!,
                radius: br.topLeft.x,
                sigmaOverride: sigma,
                glass: glass,
                lensListenable: lensListenable,
                opticsOverride: opticsOverride,
                surfaceOverlayColor: accentTint != null
                    ? fill
                    : null,
                child: inner,
              )
            : (filter == null
                ? inner
                : BackdropFilter(
                    filter: filter,
                    child: inner,
                  )),
      ),
    );
  }
}

/// 供容器级平移动画（如 [MotionIndexedStack]）向下透传动画帧通知，
/// 让内部 [LiquidGlassBackdrop] 同步刷新真实屏幕矩形 `uRect`，绝不依赖 `OpacityLayer`。
class GlassMotionScope extends InheritedWidget {
  const GlassMotionScope({
    super.key,
    required this.animation,
    required super.child,
  });

  final Listenable animation;

  static Listenable? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GlassMotionScope>()?.animation;

  @override
  bool updateShouldNotify(GlassMotionScope oldWidget) =>
      animation != oldWidget.animation;
}

/// 导航栏专用真液态玻璃背景滤镜容器：
/// 精确追踪组件在屏幕坐标系中的真实边界矩形（`uRect`），供 Impeller 单 Pass 折射着色器
/// 以组件自身尺寸计算圆角矩形 SDF 与凸面色散，彻底杜绝全屏 `uSize` 导致的斜切白角。
///
/// · 不引入 `RepaintBoundary`（满足单测护栏与 BackdropFilter 合成要求）；
/// · 自动监听尺寸变化、路由切换动画、屏幕指标变化及外部驱动动画（如 Dock 抽屉展开）；
/// · 降透明 / 父级已取样时直接返回 [child]（零 `BackdropFilter`）。
class LiquidGlassBackdrop extends StatefulWidget {
  const LiquidGlassBackdrop({
    super.key,
    required this.role,
    required this.radius,
    required this.child,
    this.sigmaOverride,
    this.glass,
    this.animation,
    this.lensListenable,
    this.opticsOverride,
    this.lockTone = false,
    this.surfaceOverlayColor,
  });

  final GlassRole role;
  final double radius;
  final double? sigmaOverride;
  final GlassThemeExtension? glass;
  final Listenable? animation;
  final ValueListenable<LiquidGlassLensState>? lensListenable;
  final LiquidGlassOptics? opticsOverride;

  /// 为 true 时（如黑底沉浸查看页 `forceDark`）锁定前景极性不随背景翻转。
  final bool lockTone;

  /// 玻璃自身的半透明表面叠色（如弹窗遮罩/染色底），用于在计算背景亮度时一并合成。
  final Color? surfaceOverlayColor;
  final Widget child;

  @override
  State<LiquidGlassBackdrop> createState() => _LiquidGlassBackdropState();
}

class _LiquidGlassBackdropState extends State<LiquidGlassBackdrop>
    with WidgetsBindingObserver {
  Rect? _rect;
  Rect? _pendingRect;
  bool _measureScheduled = false;
  bool _observingMetrics = false;
  Animation<double>? _routeAnim;
  Animation<double>? _routeSecondaryAnim;
  Listenable? _motionScopeAnim;
  GlassBackdropSampler? _sampler;
  bool? _isOverDark;
  double? _backdropLuma;
  Object? _filterCacheKey;
  LiquidGlassShaderHandle? _filterHandle;

  void _retireFilterHandle(LiquidGlassShaderHandle? old) {
    if (old?.shader == null) return;
    // 延迟至本帧光栅化结束后释放旧 FragmentShader，避免释放仍在帧管线里的原生句柄。
    WidgetsBinding.instance.addPostFrameCallback((_) => old!.dispose());
  }

  bool _visible = true;

  bool get _needsRectTracking {
    if (_sampler != null) return true;
    if (!LiquidGlassShader.isReady) return false;
    final o = widget.opticsOverride;
    if (o != null && o.refractionAmount > 0 && o.refractionHeight > 0) {
      return true;
    }
    return LiquidGlassShader.supportsRole(widget.role);
  }

  @override
  void initState() {
    super.initState();
    _syncObservers();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasVisible = _visible;
    _visible = TickerMode.valuesOf(context).enabled;
    if (_visible && !wasVisible && _needsRectTracking) _scheduleMeasure();
    final nextSampler = GlassBackdropHost.maybeOf(context);
    if (nextSampler != _sampler) {
      _sampler?.removeListener(_onBackdropSampled);
      _sampler = nextSampler;
      _sampler?.addListener(_onBackdropSampled);
      _syncObservers();
      if (_visible) _sampler?.scheduleSample(immediate: true);
    }
    _syncRouteAnimations();
    _syncMotionScope();
    _recomputeAdaptiveTone(notify: false);
  }

  @override
  void didUpdateWidget(covariant LiquidGlassBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      oldWidget.animation?.removeListener(_onExternalTick);
      if (_needsRectTracking) {
        widget.animation?.addListener(_onExternalTick);
      }
    }
    if (oldWidget.role != widget.role) {
      _syncObservers();
      _syncRouteAnimations();
      _syncMotionScope();
    }
    if (oldWidget.lockTone != widget.lockTone ||
        oldWidget.surfaceOverlayColor != widget.surfaceOverlayColor ||
        oldWidget.glass?.brightness != widget.glass?.brightness) {
      _recomputeAdaptiveTone(notify: false);
    }
  }

  @override
  void dispose() {
    _sampler?.removeListener(_onBackdropSampled);
    if (_observingMetrics) {
      WidgetsBinding.instance.removeObserver(this);
      _observingMetrics = false;
    }
    widget.animation?.removeListener(_onExternalTick);
    _routeAnim?.removeStatusListener(_onRouteStatus);
    _routeSecondaryAnim?.removeStatusListener(_onRouteStatus);
    _motionScopeAnim?.removeListener(_onExternalTick);
    _filterHandle?.dispose();
    _filterHandle = null;
    _filterCacheKey = null;
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    if (_needsRectTracking) {
      _scheduleMeasure();
    }
  }

  void _syncObservers() {
    if (_needsRectTracking && !_observingMetrics) {
      WidgetsBinding.instance.addObserver(this);
      _observingMetrics = true;
      widget.animation?.addListener(_onExternalTick);
      _scheduleMeasure();
    } else if (!_needsRectTracking && _observingMetrics) {
      WidgetsBinding.instance.removeObserver(this);
      _observingMetrics = false;
      widget.animation?.removeListener(_onExternalTick);
    }
  }

  void _syncRouteAnimations() {
    final route = ModalRoute.of(context);
    final nextPrimary = _visible && _needsRectTracking ? route?.animation : null;
    final nextSecondary = _visible && _needsRectTracking ? route?.secondaryAnimation : null;
    if (_routeAnim != nextPrimary) {
      _routeAnim?.removeStatusListener(_onRouteStatus);
      _routeAnim = nextPrimary;
      _routeAnim?.addStatusListener(_onRouteStatus);
    }
    if (_routeSecondaryAnim != nextSecondary) {
      _routeSecondaryAnim?.removeStatusListener(_onRouteStatus);
      _routeSecondaryAnim = nextSecondary;
      _routeSecondaryAnim?.addStatusListener(_onRouteStatus);
    }
  }

  void _syncMotionScope() {
    final nextMotion = _visible && _needsRectTracking
        ? GlassMotionScope.maybeOf(context)
        : null;
    if (_motionScopeAnim != nextMotion) {
      _motionScopeAnim?.removeListener(_onExternalTick);
      _motionScopeAnim = nextMotion;
      _motionScopeAnim?.addListener(_onExternalTick);
    }
  }

  // 路由滑动时避免两页同时对整片背景做折射，保留控件、色层和点击区域。
  bool get _routeMoving =>
      (_routeAnim?.isAnimating ?? false) ||
      (_routeSecondaryAnim?.isAnimating ?? false);

  void _onRouteStatus(AnimationStatus status) {
    if (!mounted) return;
    setState(() {});
    if (!_routeMoving) _scheduleMeasure();
  }

  void _onExternalTick() {
    _scheduleMeasure();
  }

  void _onBackdropSampled() {
    if (!_visible || !mounted) return;
    _recomputeAdaptiveTone(notify: true);
  }

  void _recomputeAdaptiveTone({required bool notify}) {
    final glass = widget.glass ?? GlassThemeExtension.of(context);
    if (widget.lockTone ||
        !glass.autoContrast ||
        glass.effectiveReduceTransparency(context)) {
      if (_isOverDark != glass.isDark || _backdropLuma != null) {
        _isOverDark = glass.isDark;
        _backdropLuma = null;
        if (notify && mounted) setState(() {});
      }
      return;
    }
    final rect = _rect;
    final sampler = _sampler;
    if (rect == null || sampler == null) {
      _isOverDark ??= glass.isDark;
      return;
    }
    final rawLuma = sampler.sampleLuminance(rect);
    if (rawLuma == null) return;
    final effectiveLuma = blendOverlayLuminance(
      rawLuma,
      widget.surfaceOverlayColor,
    );
    final prev = _isOverDark ?? glass.isDark;
    final next = resolveAdaptiveIsOverDark(
      luminance: effectiveLuma,
      previousIsOverDark: prev,
    );
    if (next != _isOverDark || _backdropLuma != effectiveLuma) {
      _isOverDark = next;
      _backdropLuma = effectiveLuma;
      if (notify && mounted) setState(() {});
    }
  }

  static bool _rectAlmostEqual(Rect? a, Rect? b) {
    if (a == null || b == null) return a == b;
    const eps = 0.5;
    return (a.left - b.left).abs() < eps &&
        (a.top - b.top).abs() < eps &&
        (a.width - b.width).abs() < eps &&
        (a.height - b.height).abs() < eps;
  }

  void _handleObservedRect(Rect measured) {
    if (!_visible || !_needsRectTracking) return;
    if (_rectAlmostEqual(_rect, measured)) return;
    _pendingRect = measured;
    _scheduleMeasure();
  }

  void _scheduleMeasure() {
    if (!_visible || _routeMoving || _measureScheduled || !mounted) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      Rect? next = _pendingRect;
      _pendingRect = null;
      final ro = context.findRenderObject();
      if (ro is RenderBox && ro.attached && ro.hasSize) {
        final rect = MatrixUtils.transformRect(
          ro.getTransformTo(null),
          Offset.zero & ro.size,
        );
        if (rect.left.isFinite &&
            rect.top.isFinite &&
            rect.width >= 8.0 &&
            rect.height >= 8.0) {
          next = rect;
        }
      }
      if (next != null && !_rectAlmostEqual(_rect, next)) {
        _rect = next;
        _recomputeAdaptiveTone(notify: false);
        setState(() {});
        _sampler?.scheduleSample();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final glass = widget.glass ?? GlassThemeExtension.of(context);
    final effectiveOverDark = (widget.lockTone ||
            !glass.autoContrast ||
            glass.effectiveReduceTransparency(context))
        ? glass.isDark
        : (_isOverDark ?? glass.isDark);
    Widget buildBackdrop(LiquidGlassLensState? lens) {
      final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 3.0;
      final cacheKey = (
        widget.role,
        widget.sigmaOverride,
        widget.radius,
        dpr,
        glass.isDark,
        glass.autoContrast,
        glass.effectiveReduceTransparency(context),
        LiquidGlassShader.isReady,
        _rect,
        widget.opticsOverride,
        lens,
      );
      if (_filterCacheKey != cacheKey) {
        final next = glass.roleImageFilterHandle(
          context,
          widget.role,
          sigmaOverride: widget.sigmaOverride,
          radius: widget.radius,
          widgetRect: _rect,
          lens: lens,
          opticsOverride: widget.opticsOverride,
        );
        final prev = _filterHandle;
        _filterHandle = next;
        _filterCacheKey = cacheKey;
        if (!identical(prev, next)) {
          _retireFilterHandle(prev);
        }
      }
      final filter = _filterHandle?.filter;
      if (filter == null) return widget.child;
      final backdrop = BackdropFilter(
        enabled: !_routeMoving,
        filter: filter,
        child: widget.child,
      );
      if (!_needsRectTracking) return backdrop;
      return _RectTrackerProxy(
        onRectObserved: _handleObservedRect,
        child: backdrop,
      );
    }

    final Widget content;
    final lensListenable = widget.lensListenable;
    if (!glass.shouldUseBackdrop(context, widget.role)) {
      content = widget.child;
    } else if (lensListenable == null || !LiquidGlassShader.isReady) {
      content = buildBackdrop(null);
    } else {
      content = ValueListenableBuilder<LiquidGlassLensState>(
        valueListenable: lensListenable,
        builder: (context, lens, _) => buildBackdrop(lens),
      );
    }
    return GlassAdaptiveContentScope(
      isOverDark: effectiveOverDark,
      backdropLuminance: _backdropLuma,
      child: content,
    );
  }
}

class _RectTrackerProxy extends SingleChildRenderObjectWidget {
  const _RectTrackerProxy({
    required this.onRectObserved,
    required super.child,
  });

  final ValueChanged<Rect> onRectObserved;

  @override
  _RenderRectTrackerProxy createRenderObject(BuildContext context) =>
      _RenderRectTrackerProxy(onRectObserved);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderRectTrackerProxy renderObject,
  ) {
    renderObject.onRectObserved = onRectObserved;
  }
}

class _RenderRectTrackerProxy extends RenderProxyBox {
  _RenderRectTrackerProxy(this.onRectObserved);

  ValueChanged<Rect> onRectObserved;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (attached && hasSize && size.width >= 8.0 && size.height >= 8.0) {
      final rect = MatrixUtils.transformRect(
        getTransformTo(null),
        Offset.zero & size,
      );
      if (rect.left.isFinite &&
          rect.top.isFinite &&
          rect.width >= 8.0 &&
          rect.height >= 8.0) {
        onRectObserved(rect);
      }
    }
  }
}

/// 光学 3D 水滴折射描边画笔（外缘极细反差线 + 内缘定向高光折射轮廓）。
class LiquidGlassRimPainter extends CustomPainter {
  const LiquidGlassRimPainter({
    required this.borderRadius,
    this.gradient,
    this.solidColor,
    required this.contrastAlpha,
    required this.strokeWidth,
  });

  final BorderRadius borderRadius;
  final LinearGradient? gradient;
  final Color? solidColor;
  final double contrastAlpha;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final rrect = borderRadius.toRRect(rect);

    // 1. 外缘清晰反差轮廓线（保证浅/深背景下圆角边界利落分明）
    final outerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8
      ..color = Colors.black.withValues(alpha: contrastAlpha);
    canvas.drawRRect(rrect.deflate(0.4), outerPaint);

    // 2. 主水滴折射亮边（加厚 1.25–1.5px，整圈连续可见 + 左上/右下高光强化）
    final innerRect = rrect.deflate(strokeWidth * 0.5 + 0.45);
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    if (gradient != null) {
      rimPaint.shader = gradient!.createShader(rect);
    } else if (solidColor != null) {
      rimPaint.color = solidColor!;
    } else {
      rimPaint.color = Colors.white.withValues(alpha: 0.65);
    }
    canvas.drawRRect(innerRect, rimPaint);

    // 3. 内侧微距厚度倒角光带（在亮边内缩 1.4px 处再补一层柔光，撑出物理玻璃厚度感）
    if (gradient != null && size.width > 24 && size.height > 24) {
      final bevelRect = rrect.deflate(strokeWidth + 1.35);
      final bevelPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = Colors.white.withValues(
          alpha: contrastAlpha > 0.25 ? 0.12 : 0.24,
        );
      canvas.drawRRect(bevelRect, bevelPaint);
    }
  }

  @override
  bool shouldRepaint(LiquidGlassRimPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius ||
      oldDelegate.gradient != gradient ||
      oldDelegate.solidColor != solidColor ||
      oldDelegate.contrastAlpha != contrastAlpha ||
      oldDelegate.strokeWidth != strokeWidth;
}

/// 分段项配置（供 [LiquidPillSegmented] 使用）。
class LiquidPillSegment<T> {
  const LiquidPillSegment({
    required this.value,
    required this.label,
    this.key,
  });

  final T value;
  final String label;
  final Key? key;
}

/// 同心胶囊分段控制器（外圆角 14，内间距 3，选中胶囊圆角 11）。
class LiquidPillSegmented<T> extends StatelessWidget {
  const LiquidPillSegmented({
    super.key,
    required this.segments,
    required this.selected,
    required this.onChanged,
    this.expand = false,
  });

  final List<LiquidPillSegment<T>> segments;
  final T selected;
  final ValueChanged<T> onChanged;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;

    Widget buildItem(LiquidPillSegment<T> seg) {
      final isSelected = seg.value == selected;
      final item = GestureDetector(
        key: seg.key,
        behavior: HitTestBehavior.opaque,
        onTap: isSelected ? null : () => onChanged(seg.value),
        child: Semantics(
          button: true,
          selected: isSelected,
          child: AnimatedContainer(
            duration: context.motionOn ? Motion.fast : Duration.zero,
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: isSelected
                  ? (dark ? cs.primaryContainer : cs.surface)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(11),
              border: isSelected && !dark
                  ? Border.all(
                      color: cs.outline.withValues(alpha: 0.24),
                      width: 0.7,
                    )
                  : null,
              boxShadow: isSelected
                  ? <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(alpha: dark ? 0.25 : 0.08),
                        blurRadius: 6,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            alignment: Alignment.center,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                seg.label,
                maxLines: 1,
                style: theme.textTheme.labelMedium?.copyWith(
                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                  color: isSelected
                      ? (dark ? cs.onPrimaryContainer : cs.onSurface)
                      : (dark ? cs.outline : cs.onSurfaceVariant),
                ),
              ),
            ),
          ),
        ),
      );
      return expand ? Expanded(child: item) : item;
    }

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: dark
            ? cs.surfaceContainerHighest.withValues(alpha: 0.55)
            : cs.surfaceContainerHighest.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: dark
              ? cs.outlineVariant.withValues(alpha: 0.45)
              : cs.outline.withValues(alpha: 0.28),
        ),
      ),
      child: Row(
        mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
        children: [for (final s in segments) buildItem(s)],
      ),
    );
  }
}

/// 状态灯语义档。
enum LivePillTone { active, idle, warn }

/// 在线 / 休眠 / 停用胶囊状态灯（默认单行省略，[ellipsis]=false 时完整展示不截断）。
class LiveStatusPill extends StatelessWidget {
  const LiveStatusPill({
    super.key,
    required this.label,
    this.tone = LivePillTone.active,
    this.ellipsis = true,
  });

  final String label;
  final LivePillTone tone;
  final bool ellipsis;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final (bg, fg, dot, border) = switch (tone) {
      LivePillTone.active => (
          cs.primaryContainer.withValues(alpha: dark ? 0.78 : 0.88),
          cs.onPrimaryContainer,
          cs.primary,
          cs.primary.withValues(alpha: dark ? 0.35 : 0.28),
        ),
      LivePillTone.idle => (
          dark
              ? cs.surfaceContainerHighest.withValues(alpha: 0.72)
              : cs.surface.withValues(alpha: 0.94),
          dark ? cs.outline : cs.onSurfaceVariant,
          dark ? cs.outline : cs.onSurfaceVariant,
          dark
              ? cs.outlineVariant.withValues(alpha: 0.45)
              : cs.outline.withValues(alpha: 0.28),
        ),
      LivePillTone.warn => (
          cs.errorContainer.withValues(alpha: dark ? 0.78 : 0.88),
          cs.error,
          cs.error,
          cs.error.withValues(alpha: 0.35),
        ),
    };
    final textWidget = Text(
      label,
      maxLines: ellipsis ? 1 : 2,
      softWrap: !ellipsis,
      overflow: ellipsis ? TextOverflow.ellipsis : TextOverflow.visible,
      style: theme.textTheme.labelSmall?.copyWith(
        color: fg,
        fontWeight: FontWeight.w600,
      ),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border, width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Flexible(child: textWidget),
        ],
      ),
    );
  }
}

/// 44×44 电量圆环指示器（等宽数字防抖，<=20% 切换警示色）。
class BatteryRing extends StatelessWidget {
  const BatteryRing({
    super.key,
    required this.battery,
    this.charging,
  });

  final int battery;
  final bool? charging;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final clamped = battery.clamp(0, 100);
    final low = clamped <= 20 && charging != true;
    final fill = low ? cs.error : cs.primary;
    final track = cs.outlineVariant.withValues(alpha: 0.45);
    final subLabel = charging == true
        ? '充电中'
        : (clamped <= 20 ? '低电量' : (charging == false ? '未充电' : null));

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 44,
          height: 44,
          child: CustomPaint(
            painter: _BatteryRingPainter(
              fraction: clamped / 100.0,
              track: track,
              fill: fill,
            ),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Text(
                    '$clamped%',
                    maxLines: 1,
                    style: tabularStyle(
                      theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: low ? cs.error : cs.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (subLabel != null) ...[
          const SizedBox(height: 3),
          Text(
            subLabel,
            maxLines: 1,
            style: theme.textTheme.labelSmall?.copyWith(
              color: low ? cs.error : cs.outline,
              fontSize: 10,
            ),
          ),
        ],
      ],
    );
  }
}

class _BatteryRingPainter extends CustomPainter {
  const _BatteryRingPainter({
    required this.fraction,
    required this.track,
    required this.fill,
  });

  final double fraction;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 4.0;
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.shortestSide - stroke) / 2;
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = track
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke,
    );
    if (fraction > 0) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        -1.5707963267948966,
        6.283185307179586 * fraction,
        false,
        Paint()
          ..color = fill
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(_BatteryRingPainter old) =>
      old.fraction != fraction || old.track != track || old.fill != fill;
}

/// 统一卡片区头（苹果风格分组小标题 + 可选右侧动作文案）。
class GlassSectionHeader extends StatelessWidget {
  const GlassSectionHeader({
    super.key,
    required this.title,
    this.trailing,
    this.padding = const EdgeInsets.symmetric(horizontal: Spacing.xs),
  });

  final String title;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(
                color: cs.outline,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// 列表顶/底微渐隐遮罩（纯 Gradient，无 BackdropFilter，配合悬浮玻璃栏使用）。
class GlassEdgeFade extends StatelessWidget {
  const GlassEdgeFade({
    super.key,
    this.top = false,
    this.height = 24,
  });

  final bool top;
  final double height;

  @override
  Widget build(BuildContext context) {
    final bg = Theme.of(context).colorScheme.surface;
    return IgnorePointer(
      child: Container(
        height: height,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: top ? Alignment.topCenter : Alignment.bottomCenter,
            end: top ? Alignment.bottomCenter : Alignment.topCenter,
            colors: [bg.withValues(alpha: 0.85), bg.withValues(alpha: 0)],
          ),
        ),
      ),
    );
  }
}
