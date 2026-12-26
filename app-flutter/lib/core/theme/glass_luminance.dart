/// 液态玻璃背景实时亮度探测与前景文字自适应极性作用域：
///
/// 玻璃本体保持极清透零重影（不叠加脏雾、不做宽距多点采样涂抹），转而以极低开销
/// （`pixelRatio = 0.08`，全屏约 32×68px ≈ 2KB 灰度图，滚动节流 130ms、静止 0 开销）
/// 采样玻璃正下方真实像素的平均感知亮度，经迟滞阈值（0.46 / 0.54）输出 `isOverDark`，
/// 驱动玻璃表面上的文字与图标自动在深墨色与亮白色之间平滑切换。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// 背景暗色切换阈值（低于此亮度切亮白前景文字）。
const double kGlassAdaptiveDarkThreshold = 0.46;

/// 背景亮色切换阈值（高于此亮度切深墨前景文字；0.46..0.54 迟滞区间防抖动闪烁）。
const double kGlassAdaptiveLightThreshold = 0.54;

/// 结合迟滞区间解析当前玻璃下方背景是否偏暗（true = 需用亮白文字，false = 需用深墨文字）。
bool resolveAdaptiveIsOverDark({
  required double luminance,
  required bool previousIsOverDark,
  double darkThreshold = kGlassAdaptiveDarkThreshold,
  double lightThreshold = kGlassAdaptiveLightThreshold,
}) {
  if (luminance < darkThreshold) return true;
  if (luminance > lightThreshold) return false;
  return previousIsOverDark;
}

/// 将玻璃自身的半透明底色/遮罩叠加到原始背景亮度上，得到文字正后方的真实等效亮度。
double blendOverlayLuminance(double baseLuma, Color? overlay) {
  if (overlay == null || overlay.a <= 0.001) return baseLuma;
  final a = overlay.a.clamp(0.0, 1.0);
  final overlayLuma =
      0.2126 * overlay.r + 0.7152 * overlay.g + 0.0722 * overlay.b;
  return (baseLuma * (1.0 - a) + overlayLuma * a).clamp(0.0, 1.0);
}

/// 极轻量的降采样背景亮度图（仅保存 0..255 感知亮度字节，约 2KB）。
@immutable
class GlassLuminanceMap {
  const GlassLuminanceMap({
    required this.boundaryGlobalRect,
    required this.width,
    required this.height,
    required this.lumaBytes,
  });

  factory GlassLuminanceMap.fromRgbaBytes({
    required Uint8List rgba,
    required int width,
    required int height,
    required Rect boundaryGlobalRect,
    Color fallbackColor = Colors.white,
  }) {
    final total = width * height;
    final luma = Uint8List(total);
    final fbR = (fallbackColor.r * 255.0).round().clamp(0, 255);
    final fbG = (fallbackColor.g * 255.0).round().clamp(0, 255);
    final fbB = (fallbackColor.b * 255.0).round().clamp(0, 255);
    final maxPixels = math.min(total, rgba.length ~/ 4);
    for (var i = 0; i < maxPixels; i++) {
      final o = i * 4;
      final a = rgba[o + 3];
      int r = rgba[o];
      int g = rgba[o + 1];
      int b = rgba[o + 2];
      // rawRgba 是 premultiplied alpha：透明像素按页面底色合成，避免透明区误判为纯黑。
      if (a < 255) {
        final invA = 255 - a;
        r = (r + ((fbR * invA) >> 8)).clamp(0, 255);
        g = (g + ((fbG * invA) >> 8)).clamp(0, 255);
        b = (b + ((fbB * invA) >> 8)).clamp(0, 255);
      }
      // Rec.709 感知亮度定点计算（0..255）
      luma[i] = ((54 * r + 183 * g + 19 * b) >> 8).clamp(0, 255);
    }
    return GlassLuminanceMap(
      boundaryGlobalRect: boundaryGlobalRect,
      width: width,
      height: height,
      lumaBytes: luma,
    );
  }

  final Rect boundaryGlobalRect;
  final int width;
  final int height;
  final Uint8List lumaBytes;

  /// 计算 [targetGlobalRect] 正下方区域在亮度图中的平均感知亮度（0.0=纯黑 .. 1.0=纯白）。
  double? sampleLuminance(Rect targetGlobalRect) {
    if (width <= 0 || height <= 0 || lumaBytes.isEmpty) return null;
    if (boundaryGlobalRect.width <= 0 || boundaryGlobalRect.height <= 0) {
      return null;
    }
    final clipped = targetGlobalRect.intersect(boundaryGlobalRect);
    if (clipped.isEmpty || clipped.width < 1.0 || clipped.height < 1.0) {
      return null;
    }
    final scaleX = width / boundaryGlobalRect.width;
    final scaleY = height / boundaryGlobalRect.height;
    final x0 = ((clipped.left - boundaryGlobalRect.left) * scaleX)
        .floor()
        .clamp(0, width - 1);
    final x1 = ((clipped.right - boundaryGlobalRect.left) * scaleX)
        .ceil()
        .clamp(x0 + 1, width);
    final y0 = ((clipped.top - boundaryGlobalRect.top) * scaleY)
        .floor()
        .clamp(0, height - 1);
    final y1 = ((clipped.bottom - boundaryGlobalRect.top) * scaleY)
        .ceil()
        .clamp(y0 + 1, height);

    var sum = 0;
    var count = 0;
    for (var y = y0; y < y1; y++) {
      final row = y * width;
      for (var x = x0; x < x1; x++) {
        sum += lumaBytes[row + x];
        count++;
      }
    }
    if (count == 0) return null;
    return (sum / (count * 255.0)).clamp(0.0, 1.0);
  }
}

/// 页面级背景降采样控制器：被同页所有液态玻璃组件共享（单次 32×68 抓图同时服务顶栏/底栏/弹层）。
class GlassBackdropSampler extends ChangeNotifier {
  final GlobalKey boundaryKey = GlobalKey(debugLabel: 'glass-backdrop-content');

  Color fallbackColor = Colors.white;
  GlassLuminanceMap? _map;
  bool _capturing = false;
  bool _sampleQueued = false;
  bool _pendingResample = false;
  bool _disposed = false;
  DateTime _lastCaptureAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 降采样比例（全屏 400×860dp 仅生成 ~32×68px 亮度图，零卡顿）。
  static const double _samplePixelRatio = 0.08;

  /// 滚动期间最小采样间隔（ms），避免高频 readback 掉帧。
  static const int _throttleMs = 130;

  /// 单测控制开关（默认测试绑定下自动跳过真机 GPU readback，保证零挂起与确定性）。
  static bool debugDisableLiveSampling = false;

  static bool get _isTestBinding {
    final name = WidgetsBinding.instance.runtimeType.toString();
    return name.contains('Test');
  }

  GlassLuminanceMap? get currentMap => _map;

  /// 查询屏幕逻辑坐标 [globalRect] 下方的平均背景亮度。
  double? sampleLuminance(Rect globalRect) => _map?.sampleLuminance(globalRect);

  /// 单测注入确定性亮度图并广播更新。
  @visibleForTesting
  void setTestLuminanceMap(GlassLuminanceMap? map) {
    if (_disposed) return;
    _map = map;
    notifyListeners();
  }

  /// 请求一次帧末降采样抓图；[immediate] 用于首次挂载、停滚、切 tab 或弹层展开。
  void scheduleSample({bool immediate = false}) {
    if (_disposed || debugDisableLiveSampling || _isTestBinding) return;
    if (_capturing) {
      if (immediate) _pendingResample = true;
      return;
    }
    if (!immediate) {
      final elapsed = DateTime.now().difference(_lastCaptureAt).inMilliseconds;
      if (elapsed < _throttleMs) return;
    }
    if (_sampleQueued) return;
    _sampleQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sampleQueued = false;
      if (!_disposed) {
        _captureNow();
      }
    });
  }

  Future<void> _captureNow() async {
    if (_disposed || _capturing) return;
    final ctx = boundaryKey.currentContext;
    final ro = ctx?.findRenderObject();
    if (ro is! RenderRepaintBoundary || !ro.attached || !ro.hasSize) return;
    if (ro.debugNeedsPaint) {
      // 下一帧重绘完成后自动补采，避免切 tab 首帧永久丢采样。
      _pendingResample = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && _pendingResample) {
          _pendingResample = false;
          scheduleSample(immediate: true);
        }
      });
      return;
    }
    final size = ro.size;
    if (size.width < 8.0 || size.height < 8.0) return;
    final origin = ro.localToGlobal(Offset.zero);
    if (!origin.dx.isFinite || !origin.dy.isFinite) return;

    _capturing = true;
    _pendingResample = false;
    _lastCaptureAt = DateTime.now();
    ui.Image? image;
    try {
      image = await ro.toImage(pixelRatio: _samplePixelRatio);
      if (_disposed) return;
      final byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (_disposed || byteData == null) return;
      _map = GlassLuminanceMap.fromRgbaBytes(
        rgba: byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
        width: image.width,
        height: image.height,
        boundaryGlobalRect: origin & size,
        fallbackColor: fallbackColor,
      );
      notifyListeners();
    } catch (_) {
      // 路由转场或引擎重建瞬间忽略单次采样失败，下一帧自动恢复。
    } finally {
      image?.dispose();
      _capturing = false;
      if (_pendingResample && !_disposed) {
        _pendingResample = false;
        scheduleSample(immediate: true);
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class _GlassBackdropHostScope extends InheritedWidget {
  const _GlassBackdropHostScope({
    required this.sampler,
    required super.child,
  });

  final GlassBackdropSampler sampler;

  @override
  bool updateShouldNotify(_GlassBackdropHostScope oldWidget) =>
      sampler != oldWidget.sampler;
}

/// 液态玻璃背景采样宿主：包在 `Scaffold` 外层，让同页顶栏、底栏与 Overlay 弹窗/菜单均可读取背景亮度。
class GlassBackdropHost extends StatefulWidget {
  const GlassBackdropHost({
    super.key,
    required this.child,
    this.trigger,
    this.fallbackColor,
    this.samplerOverride,
  });

  final Widget child;

  /// 外部状态变化令牌（如 tab 索引或抽屉展开状态），变化后自动触发一次精确重采。
  final Object? trigger;

  /// 当页面内容自身为透明背景时用于合成透明像素的默认画布底色。
  final Color? fallbackColor;

  /// 单测可注入自定义 [GlassBackdropSampler]。
  final GlassBackdropSampler? samplerOverride;

  static final List<GlassBackdropSampler> _activeStack =
      <GlassBackdropSampler>[];

  /// 优先返回最近祖先宿主；若位于根 Overlay（弹窗/菜单/底部抽屉），回退至当前顶层活跃页面宿主。
  static GlassBackdropSampler? maybeOf(BuildContext context) {
    final scoped = context
        .dependOnInheritedWidgetOfExactType<_GlassBackdropHostScope>()
        ?.sampler;
    if (scoped != null) return scoped;
    return _activeStack.isNotEmpty ? _activeStack.last : null;
  }

  @override
  State<GlassBackdropHost> createState() => _GlassBackdropHostState();
}

class _GlassBackdropHostState extends State<GlassBackdropHost> {
  GlassBackdropSampler? _ownedSampler;
  Timer? _postTransitionTimer;

  GlassBackdropSampler get _sampler =>
      widget.samplerOverride ?? (_ownedSampler ??= GlassBackdropSampler());

  void _scheduleWithSettle() {
    _sampler.scheduleSample(immediate: true);
    if (GlassBackdropSampler.debugDisableLiveSampling ||
        WidgetsBinding.instance.runtimeType.toString().contains('Test')) {
      return;
    }
    _postTransitionTimer?.cancel();
    // 等待 Tab 切换渐显（240ms）与图片缓存解码落帧后补采一次，避免停在旧帧亮度。
    _postTransitionTimer = Timer(const Duration(milliseconds: 280), () {
      if (mounted) _sampler.scheduleSample(immediate: true);
    });
  }

  @override
  void initState() {
    super.initState();
    GlassBackdropHost._activeStack.add(_sampler);
    _scheduleWithSettle();
  }

  @override
  void didUpdateWidget(covariant GlassBackdropHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.samplerOverride != widget.samplerOverride) {
      final oldSampler = oldWidget.samplerOverride ?? _ownedSampler;
      if (oldSampler != null) {
        GlassBackdropHost._activeStack.remove(oldSampler);
      }
      GlassBackdropHost._activeStack.add(_sampler);
    }
    if (oldWidget.trigger != widget.trigger) {
      _scheduleWithSettle();
    }
  }

  @override
  void dispose() {
    _postTransitionTimer?.cancel();
    _postTransitionTimer = null;
    GlassBackdropHost._activeStack.remove(_sampler);
    _ownedSampler?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    _sampler.fallbackColor = widget.fallbackColor ?? theme.colorScheme.surface;
    return _GlassBackdropHostScope(
      sampler: _sampler,
      child: widget.child,
    );
  }
}

/// 标记位于液态玻璃**下方**的可滚动页面内容区：
/// 仅包住页面正文（绝不包裹任何实时背景滤镜组件），自动监听滚动并驱动 [GlassBackdropSampler]。
class GlassBackdropContent extends StatelessWidget {
  const GlassBackdropContent({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // 严格仅读取当前路由祖先宿主，绝不回落 _activeStack.last 防止跨路由 GlobalKey 冲突。
    final sampler = context
        .dependOnInheritedWidgetOfExactType<_GlassBackdropHostScope>()
        ?.sampler;
    if (sampler == null) return child;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is ScrollUpdateNotification) {
          sampler.scheduleSample();
        } else if (notification is ScrollEndNotification ||
            notification is ScrollMetricsNotification) {
          sampler.scheduleSample(immediate: true);
        }
        return false;
      },
      child: RepaintBoundary(
        key: sampler.boundaryKey,
        child: child,
      ),
    );
  }
}

/// 向液态玻璃内部子组件广播当前玻璃正下方背景是暗色还是亮色，用于自动切换前景文字/图标颜色。
class GlassAdaptiveContentScope extends InheritedWidget {
  const GlassAdaptiveContentScope({
    super.key,
    required this.isOverDark,
    this.backdropLuminance,
    required super.child,
  });

  /// true 表示玻璃下方背景偏暗（前景应使用亮白文字/图标）；false 表示偏亮（前景应使用深墨色文字/图标）。
  final bool isOverDark;

  /// 最近一次测得的背景等效亮度（0.0..1.0），未采样时为 null。
  final double? backdropLuminance;

  static bool? isOverDarkOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<GlassAdaptiveContentScope>()
      ?.isOverDark;

  static double? luminanceOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<GlassAdaptiveContentScope>()
      ?.backdropLuminance;

  @override
  bool updateShouldNotify(GlassAdaptiveContentScope oldWidget) =>
      isOverDark != oldWidget.isOverDark ||
      backdropLuminance != oldWidget.backdropLuminance;
}

/// 独立前景探针：供不在 [LiquidGlassBackdrop] 内的悬浮标题（如首页左上方透明顶栏标题）实时探测背后亮度。
class GlassAdaptiveToneProbe extends StatefulWidget {
  const GlassAdaptiveToneProbe({
    super.key,
    required this.defaultDark,
    required this.child,
    this.disabled = false,
    this.surfaceOverlayColor,
  });

  final bool defaultDark;
  final bool disabled;
  final Color? surfaceOverlayColor;
  final Widget child;

  @override
  State<GlassAdaptiveToneProbe> createState() => _GlassAdaptiveToneProbeState();
}

class _GlassAdaptiveToneProbeState extends State<GlassAdaptiveToneProbe> {
  GlassBackdropSampler? _sampler;
  late bool _isOverDark = widget.defaultDark;
  double? _luma;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 隐藏标签不参与坐标换算，重新显示时按当前背景重新取样。
    final next = TickerMode.valuesOf(context).enabled
        ? GlassBackdropHost.maybeOf(context)
        : null;
    if (next != _sampler) {
      _sampler?.removeListener(_recompute);
      _sampler = next;
      _sampler?.addListener(_recompute);
      _recompute();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _recompute();
      });
    }
  }

  @override
  void didUpdateWidget(covariant GlassAdaptiveToneProbe oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.disabled != widget.disabled ||
        oldWidget.defaultDark != widget.defaultDark ||
        oldWidget.surfaceOverlayColor != widget.surfaceOverlayColor) {
      if (widget.disabled || _luma == null) {
        _isOverDark = widget.defaultDark;
      }
      _recompute();
    }
  }

  @override
  void dispose() {
    _sampler?.removeListener(_recompute);
    super.dispose();
  }

  void _recompute() {
    if (!mounted) return;
    if (widget.disabled) {
      if (_isOverDark != widget.defaultDark) {
        setState(() => _isOverDark = widget.defaultDark);
      }
      return;
    }
    final sampler = _sampler;
    if (sampler == null) return;
    final ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return;
    final origin = ro.localToGlobal(Offset.zero);
    if (!origin.dx.isFinite || !origin.dy.isFinite) return;
    final rawLuma = sampler.sampleLuminance(origin & ro.size);
    if (rawLuma == null) return;
    final effectiveLuma = blendOverlayLuminance(
      rawLuma,
      widget.surfaceOverlayColor,
    );
    final nextDark = resolveAdaptiveIsOverDark(
      luminance: effectiveLuma,
      previousIsOverDark: _isOverDark,
    );
    if (nextDark != _isOverDark || _luma != effectiveLuma) {
      setState(() {
        _luma = effectiveLuma;
        _isOverDark = nextDark;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return GlassAdaptiveContentScope(
      isOverDark: widget.disabled ? widget.defaultDark : _isOverDark,
      backdropLuminance: _luma,
      child: widget.child,
    );
  }
}
