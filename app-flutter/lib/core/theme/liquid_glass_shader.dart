/// 真液态玻璃 GPU 折射滤镜管理（参考 Kyant0/AndroidLiquidGlass 光学模型 + Impeller 单 Pass 着色器）。
///
/// 严格仅作用于导航栏（底部 Dock 与顶部导航栏），其余页面/弹层/卡片不启用着色器：
/// · 传入组件真实屏幕物理矩形 `uRect`（left, top, width, height），SDF 严格贴合胶囊/Dock 边界；
/// · 精确圆角矩形 SDF + `circleMap` 物理凸面折射（Kyant0 BottomTabs / Pill 光学参数）；
/// · 7 色谱角部加权彩虹色散（红橙黄绿青蓝紫）+ 45° 对角双高光 + 1.5x Vibrancy；
/// · 单 Pass 内置轻晶透模糊，零 `ImageFilter.compose(shader, blur)` 边界黑边。
library;

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint;

import 'glass_tokens.dart';

/// Kyant0 风格液态玻璃光学参数（逻辑 dp，构建滤镜时自动乘以 DPR）。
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

  /// 中心晶透微模糊半径（dp，保持真正通透不发白）。
  final double blurDp;

  /// Vibrancy 饱和度（Kyant0 默认 1.5）。
  final double saturation;

  static LiquidGlassOptics forRole(GlassRole role) => switch (role) {
        GlassRole.dock => const LiquidGlassOptics(
            refractionHeight: 20.0,
            refractionAmount: 24.0,
            depthEffect: 0.85,
            chromaticAberration: 0.90,
            blurDp: 1.4,
            saturation: 1.50,
          ),
        GlassRole.chromeTop => const LiquidGlassOptics(
            refractionHeight: 13.0,
            refractionAmount: 20.0,
            depthEffect: 0.75,
            chromaticAberration: 0.80,
            blurDp: 1.2,
            saturation: 1.45,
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

/// 全局编译并缓存 `shaders/liquid_glass.frag`，提供生命周期安全的滤镜构建。
abstract final class LiquidGlassShader {
  static ui.FragmentProgram? _program;
  static bool _loading = false;

  static bool get isReady =>
      _program != null && ui.ImageFilter.isShaderFilterSupported;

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

  /// 构建单 Pass 真液态折射 + 7 色谱色散 + 晶透模糊 + Vibrancy [ui.ImageFilter]。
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
    bool reduceTransparency = false,
  }) {
    if (reduceTransparency) return null;
    final program = _program;
    final hasValidRect = widgetRect != null &&
        widgetRect.left.isFinite &&
        widgetRect.top.isFinite &&
        widgetRect.width >= 8.0 &&
        widgetRect.height >= 8.0;
    final useShader = program != null &&
        ui.ImageFilter.isShaderFilterSupported &&
        hasValidRect &&
        optics.refractionAmount > 0 &&
        optics.refractionHeight > 0;
    if (!useShader) {
      return buildGlassImageFilter(
        sigma: sigma,
        saturation: saturation,
        reduceTransparency: false,
      );
    }
    try {
      final dpr = devicePixelRatio.clamp(1.0, 4.0);
      final shader = program.fragmentShader();
      // 索引 0, 1 为 uSize（由 Impeller 自动写入绑定纹理尺寸，即全屏物理尺寸）
      // 索引 2, 3, 4, 5 为 uRect（组件真实屏幕物理矩形：left, top, width, height）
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
      return ui.ImageFilter.shader(shader);
    } catch (e) {
      debugPrint('[liquid-glass] shader filter fallback: $e');
      return buildGlassImageFilter(
        sigma: sigma,
        saturation: saturation,
        reduceTransparency: false,
      );
    }
  }
}
