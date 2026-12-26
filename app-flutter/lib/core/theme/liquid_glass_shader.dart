/// 真液态玻璃 GPU 折射滤镜管理（综合 Kyant0 / AVF-BTN-007 / 酷安液态玻璃底栏 / 拖拽实验台光学模型）。
///
/// 严格仅作用于导航栏（底部 Dock 与顶部导航栏），其余页面/弹层/卡片不启用着色器：
/// · 传入组件真实屏幕物理矩形 `uRect`（left, top, width, height），SDF 严格贴合胶囊/Dock 边界；
/// · 陡峭厚玻璃倒角折射 + 全周 7 色谱能量守恒色散 + 极低模糊（≤0.8dp）真通透；
/// · 定向菲涅尔双高光 + 浅色极细内暗环 + 底部导航栏交互放大镜透镜（uLensRect / uLensParams）；
/// · 单 Pass 内置轻晶透微模糊，零 `ImageFilter.compose(shader, blur)` 边界黑边。
library;

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'glass_tokens.dart';

/// 底部导航栏交互滑动液态放大镜透镜状态（屏幕逻辑 dp 坐标）。
class LiquidGlassLensState {
  const LiquidGlassLensState({
    required this.centerX,
    required this.centerY,
    required this.halfWidth,
    required this.halfHeight,
    required this.activeAmount,
    this.magnify = 1.24,
    this.velXNorm = 0.0,
    this.stretch = 0.0,
  });

  static const LiquidGlassLensState none = LiquidGlassLensState(
    centerX: 0.0,
    centerY: 0.0,
    halfWidth: 0.0,
    halfHeight: 0.0,
    activeAmount: 0.0,
    magnify: 1.0,
    velXNorm: 0.0,
    stretch: 0.0,
  );

  final double centerX;
  final double centerY;
  final double halfWidth;
  final double halfHeight;
  final double activeAmount;
  final double magnify;
  final double velXNorm;
  final double stretch;

  bool get isActive =>
      activeAmount > 0.001 &&
      halfWidth >= 4.0 &&
      halfHeight >= 4.0 &&
      centerX.isFinite &&
      centerY.isFinite;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LiquidGlassLensState &&
        (other.centerX - centerX).abs() < 0.25 &&
        (other.centerY - centerY).abs() < 0.25 &&
        (other.halfWidth - halfWidth).abs() < 0.25 &&
        (other.halfHeight - halfHeight).abs() < 0.25 &&
        (other.activeAmount - activeAmount).abs() < 0.003 &&
        (other.magnify - magnify).abs() < 0.003 &&
        (other.velXNorm - velXNorm).abs() < 0.01 &&
        (other.stretch - stretch).abs() < 0.005;
  }

  @override
  int get hashCode => Object.hash(
        centerX.round(),
        centerY.round(),
        halfWidth.round(),
        halfHeight.round(),
        (activeAmount * 100).round(),
      );
}

/// 液态玻璃光学参数（逻辑 dp，构建滤镜时自动乘以 DPR）。
class LiquidGlassOptics {
  const LiquidGlassOptics({
    required this.refractionHeight,
    required this.refractionAmount,
    required this.depthEffect,
    required this.chromaticAberration,
    required this.blurDp,
    required this.saturation,
  });

  /// 玻璃边缘物理倒角厚度（dp，越大玻璃越厚）。
  final double refractionHeight;

  /// 折射位移量（dp，越大边缘弯曲越强）。
  final double refractionAmount;

  /// 3D 球面深度弯曲权重（0.0–1.0）。
  final double depthEffect;

  /// 7 色谱彩虹色散强度（0.0–1.2）。
  final double chromaticAberration;

  /// 中心晶透微模糊半径（dp，按 AVF-BTN-007 保持 ≤ 1.2dp 才真正通透不发雾）。
  final double blurDp;

  /// Vibrancy 饱和度（1.45–1.50）。
  final double saturation;

  /// 悬浮形变菜单专用光学参数（厚倒角折光 + 清晰可读微模糊）。
  static const LiquidGlassOptics menu = LiquidGlassOptics(
    refractionHeight: 16.0,
    refractionAmount: 22.0,
    depthEffect: 0.78,
    chromaticAberration: 0.85,
    blurDp: 0.85,
    saturation: 1.48,
  );

  /// 一级/二级居中弹窗专用光学参数（柔和厚边折射 + 高可读清晰微模糊）。
  static const LiquidGlassOptics dialog = LiquidGlassOptics(
    refractionHeight: 16.0,
    refractionAmount: 20.0,
    depthEffect: 0.72,
    chromaticAberration: 0.78,
    blurDp: 1.05,
    saturation: 1.46,
  );

  /// 底部抽屉/弹层专用光学参数（顶缘厚玻璃倒角折射 + 清透可读微模糊）。
  static const LiquidGlassOptics sheet = LiquidGlassOptics(
    refractionHeight: 18.0,
    refractionAmount: 22.0,
    depthEffect: 0.70,
    chromaticAberration: 0.76,
    blurDp: 1.15,
    saturation: 1.45,
  );

  static LiquidGlassOptics forRole(GlassRole role) => switch (role) {
        GlassRole.dock => const LiquidGlassOptics(
            refractionHeight: 15.00,
            refractionAmount: 17.00,
            depthEffect: 0.36,
            chromaticAberration: 0.28,
            blurDp: 0.60,
            saturation: 1.10,
          ),
        GlassRole.chromeTop => const LiquidGlassOptics(
            refractionHeight: 10.00,
            refractionAmount: 12.00,
            depthEffect: 0.32,
            chromaticAberration: 0.24,
            blurDp: 0.55,
            saturation: 1.08,
          ),
        GlassRole.floatingGroup ||
        GlassRole.sheet ||
        GlassRole.content ||
        GlassRole.field ||
        GlassRole.protected =>
          const LiquidGlassOptics(
            refractionHeight: 0.0,
            refractionAmount: 0.0,
            depthEffect: 0.0,
            chromaticAberration: 0.0,
            blurDp: 0.0,
            saturation: 1.0,
          ),
      };
}

/// 持有单次构建出的滤镜与底层 [ui.FragmentShader]，供 State 层按参数键缓存并在替换/销毁时显式释放。
class LiquidGlassShaderHandle {
  const LiquidGlassShaderHandle({required this.filter, this.shader});

  final ui.ImageFilter filter;
  final ui.FragmentShader? shader;

  void dispose() {
    shader?.dispose();
  }
}

/// 全局编译并缓存 `shaders/liquid_glass.frag`，提供生命周期安全的滤镜构建。
abstract final class LiquidGlassShader {
  static ui.FragmentProgram? _program;
  static bool _loading = false;

  /// 单测注入开关：覆盖 [isReady] 以验证真机着色器启用时的 UI 透明度/对比度分支。
  @visibleForTesting
  static bool? debugForceReady;

  static bool get isReady =>
      debugForceReady ?? (_program != null && ui.ImageFilter.isShaderFilterSupported);

  static bool supportsRole(GlassRole role) =>
      role == GlassRole.dock || role == GlassRole.chromeTop;

  /// 在 `main()` 启动阶段预加载着色器，确保首帧即启用真液态折射。
  static Future<void> init() async {
    if (_program != null || _loading) return;
    if (!ui.ImageFilter.isShaderFilterSupported) return;
    _loading = true;
    try {
      _program = await ui.FragmentProgram.fromAsset('shaders/liquid_glass.frag');
    } catch (e) {
      debugPrint('[liquid-glass] shader init fallback: $e');
    } finally {
      _loading = false;
    }
  }

  /// 构建带资源句柄的滤镜：调用方按参数键缓存并负责在参数变化或 dispose 时释放旧 [ui.FragmentShader]。
  static LiquidGlassShaderHandle? buildFilterHandle({
    required double sigma,
    required double saturation,
    required double radius,
    required double devicePixelRatio,
    required bool isDark,
    required LiquidGlassOptics optics,
    ui.Rect? widgetRect,
    LiquidGlassLensState? lens,
    bool reduceTransparency = false,
  }) {
    if (reduceTransparency) return null;
    final program = _program;
    final hasValidRect = widgetRect != null &&
        widgetRect.left.isFinite &&
        widgetRect.top.isFinite &&
        widgetRect.width >= 8.0 &&
        widgetRect.height >= 8.0;
    final wantsShader = program != null &&
        ui.ImageFilter.isShaderFilterSupported &&
        optics.refractionAmount > 0 &&
        optics.refractionHeight > 0;
    final useShader = wantsShader && hasValidRect;
    if (!useShader) {
      final fallback = buildGlassImageFilter(
        sigma: wantsShader ? optics.blurDp.clamp(0.5, 2.5) : sigma,
        saturation: wantsShader ? optics.saturation : saturation,
        reduceTransparency: false,
      );
      return fallback == null ? null : LiquidGlassShaderHandle(filter: fallback);
    }
    ui.FragmentShader? shader;
    try {
      final dpr = devicePixelRatio.clamp(1.0, 4.0);
      shader = program.fragmentShader();
      // 索引 0, 1 为 uSize（由 Impeller 自动写入全屏绑定纹理尺寸）
      // 索引 2..5 为 uRect（组件真实屏幕物理矩形：left, top, width, height）
      shader.setFloat(2, widgetRect.left * dpr);
      shader.setFloat(3, widgetRect.top * dpr);
      shader.setFloat(4, widgetRect.width * dpr);
      shader.setFloat(5, widgetRect.height * dpr);
      shader.setFloat(6, (radius.clamp(0.0, 200.0)) * dpr);
      shader.setFloat(7, optics.refractionHeight * dpr);
      shader.setFloat(8, optics.refractionAmount * dpr);
      shader.setFloat(9, optics.depthEffect);
      shader.setFloat(10, optics.chromaticAberration);
      shader.setFloat(11, optics.blurDp * dpr);
      shader.setFloat(12, optics.saturation);
      shader.setFloat(13, isDark ? 1.0 : 0.0);
      // 索引 14..17 为 uLensRect，18..21 为 uLensParams
      if (lens != null && lens.isActive) {
        shader.setFloat(14, lens.centerX * dpr);
        shader.setFloat(15, lens.centerY * dpr);
        shader.setFloat(16, lens.halfWidth * dpr);
        shader.setFloat(17, lens.halfHeight * dpr);
        shader.setFloat(18, lens.activeAmount.clamp(0.0, 1.0));
        shader.setFloat(19, lens.magnify.clamp(1.0, 1.40));
        shader.setFloat(20, lens.velXNorm.clamp(-1.0, 1.0));
        shader.setFloat(21, lens.stretch.clamp(0.0, 0.40));
      } else {
        shader.setFloat(14, 0.0);
        shader.setFloat(15, 0.0);
        shader.setFloat(16, 0.0);
        shader.setFloat(17, 0.0);
        shader.setFloat(18, 0.0);
        shader.setFloat(19, 1.0);
        shader.setFloat(20, 0.0);
        shader.setFloat(21, 0.0);
      }
      return LiquidGlassShaderHandle(
        filter: ui.ImageFilter.shader(shader),
        shader: shader,
      );
    } catch (e) {
      shader?.dispose();
      debugPrint('[liquid-glass] shader filter fallback: $e');
      final fallback = buildGlassImageFilter(
        sigma: sigma,
        saturation: saturation,
        reduceTransparency: false,
      );
      return fallback == null ? null : LiquidGlassShaderHandle(filter: fallback);
    }
  }

  /// 构建单 Pass 真液态折射 + 7 色谱色散 + 晶透微模糊 + 交互放大镜透镜 [ui.ImageFilter]。
  ///
  /// [widgetRect] 为组件在屏幕坐标系中的逻辑 dp 矩形（来自 `RenderBox.localToGlobal`）；
  /// 未就绪或尺寸无效时自动回落标准毛玻璃滤镜，绝不以全屏 `uSize` 错画 SDF。
  static ui.ImageFilter? buildFilter({
    required double sigma,
    required double saturation,
    required double radius,
    required double devicePixelRatio,
    required bool isDark,
    required LiquidGlassOptics optics,
    ui.Rect? widgetRect,
    LiquidGlassLensState? lens,
    bool reduceTransparency = false,
  }) =>
      buildFilterHandle(
        sigma: sigma,
        saturation: saturation,
        radius: radius,
        devicePixelRatio: devicePixelRatio,
        isDark: isDark,
        optics: optics,
        widgetRect: widgetRect,
        lens: lens,
        reduceTransparency: reduceTransparency,
      )?.filter;
}
