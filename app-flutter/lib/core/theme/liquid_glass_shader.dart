/// 真液态玻璃 GPU 折射滤镜管理（Impeller `ImageFilter.shader` + GLSL 光学折射）。
///
/// 在真机 Impeller 渲染管线下，将 `shaders/liquid_glass.frag` 与轻模糊/饱和度复合，
/// 对玻璃边缘倒角产生真实斯涅尔定律弯曲折射、RGB 边缘色散、菲涅尔亮边与物理厚度感；
/// 在无 Impeller 的单测或软件回退环境下自动回退到标准模糊+饱和度滤镜，零异常、零回归。
library;

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint;

import 'glass_tokens.dart';

/// 液态玻璃折射光学参数配置（逻辑像素，构建滤镜时自动乘以 DPR）。
class LiquidGlassOptics {
  const LiquidGlassOptics({
    required this.bevel,
    required this.refraction,
    required this.dispersion,
    required this.specular,
  });

  /// 物理玻璃边缘倒角厚度（逻辑像素，越大玻璃越厚）。
  final double bevel;

  /// 光学折射位移强度（逻辑像素，越大边缘弯曲越明显）。
  final double refraction;

  /// RGB 边缘色散系数（0.0–0.35）。
  final double dispersion;

  /// 菲涅尔高光与内壁焦散强度。
  final double specular;

  static LiquidGlassOptics forRole(GlassRole role) => switch (role) {
        GlassRole.dock => const LiquidGlassOptics(
            bevel: 22.0,
            refraction: 18.0,
            dispersion: 0.22,
            specular: 0.85,
          ),
        GlassRole.chromeTop => const LiquidGlassOptics(
            bevel: 17.0,
            refraction: 14.0,
            dispersion: 0.16,
            specular: 0.80,
          ),
        GlassRole.floatingGroup ||
        GlassRole.sheet ||
        GlassRole.content ||
        GlassRole.field ||
        GlassRole.protected =>
          const LiquidGlassOptics(
            bevel: 0.0,
            refraction: 0.0,
            dispersion: 0.0,
            specular: 0.0,
          ),
      };

  static LiquidGlassOptics forTier(GlassTier tier) => switch (tier) {
        GlassTier.ultraThin => const LiquidGlassOptics(
            bevel: 16.0,
            refraction: 12.0,
            dispersion: 0.15,
            specular: 0.78,
          ),
        GlassTier.thin || GlassTier.clear => const LiquidGlassOptics(
            bevel: 20.0,
            refraction: 16.0,
            dispersion: 0.20,
            specular: 0.86,
          ),
        GlassTier.regular => const LiquidGlassOptics(
            bevel: 22.0,
            refraction: 18.0,
            dispersion: 0.22,
            specular: 0.88,
          ),
        GlassTier.thick => const LiquidGlassOptics(
            bevel: 26.0,
            refraction: 21.0,
            dispersion: 0.24,
            specular: 0.92,
          ),
      };
}

/// 全局编译并缓存 `shaders/liquid_glass.frag`，提供线程/生命周期安全的滤镜构建。
abstract final class LiquidGlassShader {
  static ui.FragmentProgram? _program;
  static bool _loading = false;

  static bool get isReady =>
      _program != null && ui.ImageFilter.isShaderFilterSupported;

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

  /// 构建真液态折射 + 晶透轻模糊 + 色彩增饱和复合 [ui.ImageFilter]。
  /// 不支持 shader 滤镜或降透明时自动安全退化。
  static ui.ImageFilter? buildFilter({
    required double sigma,
    required double saturation,
    required double radius,
    required double devicePixelRatio,
    required bool isDark,
    required LiquidGlassOptics optics,
    bool reduceTransparency = false,
  }) {
    if (reduceTransparency) return null;
    final program = _program;
    final useShader = program != null &&
        ui.ImageFilter.isShaderFilterSupported &&
        optics.refraction > 0 &&
        optics.bevel > 0;
    // 真液态玻璃中段需保持晶透（极轻模糊），且 blur 必须用 TileMode.clamp
    // 防止默认 decal 透明黑边被折射采样带入形成黑带。
    final effectiveSigma = useShader
        ? (sigma * 0.36).clamp(0.6, 1.8)
        : sigma;
    final ui.ImageFilter? base;
    if (useShader) {
      final blur = ui.ImageFilter.blur(
        sigmaX: effectiveSigma,
        sigmaY: effectiveSigma,
        tileMode: ui.TileMode.clamp,
      );
      final sat = saturation < 1.32 ? 1.32 : saturation;
      base = ui.ImageFilter.compose(
        outer: blur,
        inner: glassSaturationFilter(sat),
      );
    } else {
      base = buildGlassImageFilter(
        sigma: sigma,
        saturation: saturation,
        reduceTransparency: false,
      );
    }
    if (!useShader) return base;
    try {
      final dpr = devicePixelRatio.clamp(1.0, 4.0);
      final shader = program.fragmentShader();
      // 索引 0, 1 为 uSize（由 Impeller 自动写入绑定纹理尺寸）
      shader.setFloat(2, (radius.clamp(0.0, 200.0)) * dpr);
      shader.setFloat(3, optics.bevel * dpr);
      shader.setFloat(4, optics.refraction * dpr);
      shader.setFloat(5, optics.dispersion);
      shader.setFloat(6, optics.specular);
      shader.setFloat(7, isDark ? 1.0 : 0.0);
      final refract = ui.ImageFilter.shader(shader);
      if (base == null) return refract;
      return ui.ImageFilter.compose(outer: refract, inner: base);
    } catch (e) {
      debugPrint('[liquid-glass] shader filter fallback: $e');
      return base;
    }
  }
}
