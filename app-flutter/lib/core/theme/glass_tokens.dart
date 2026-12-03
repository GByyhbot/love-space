/// Apple Liquid Glass 与静态 Material 材质阶梯、光学折射描边与共享滤镜令牌（3.0.0 A1/A3 返工正本）。
///
/// 明确区分两类表面语义：
/// · Liquid 口径 = 真实高斯模糊 + 高饱和提升 + 低不透明度透底 + 顶缘主高光 + 折射亮边（只用于浮动面与首屏英雄浮层）；
/// · Material 口径 = 静态分层实体表面（分档拉开透明度、主题染色比、投影强度与边缘反光，用于滚动内容面）。
library;

import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 表面呈现类别：真实液态玻璃 vs 静态分层材质。
enum GlassSurfaceKind {
  liquid,
  material,
}

/// 五档材质语义阶梯（Ultra Thin / Thin / Regular / Thick / Clear）。
enum GlassTier {
  ultraThin,
  thin,
  regular,
  thick,
  clear,
}

/// 单档光学材质参数规格（Liquid 与 Material 同级分档但参数显式隔离）。
@immutable
class GlassTierSpec {
  const GlassTierSpec({
    required this.sigma,
    required this.liquidSigma,
    required this.saturation,
    required this.lightFillAlpha,
    required this.darkFillAlpha,
    required this.materialLightAlpha,
    required this.materialDarkAlpha,
    required this.materialTintStrength,
    required this.specularTopLightAlpha,
    required this.specularTopDarkAlpha,
    required this.refractionRimLightAlpha,
    required this.refractionRimDarkAlpha,
    required this.fallbackAlpha,
  });

  /// A1 基线默认模糊强度。
  final double sigma;

  /// Liquid 浮动面光学推荐模糊强度（让背后色彩/内容清晰透出并与之交互）。
  final double liquidSigma;

  /// 色彩饱和度提升系数（> 1.0 呈现苹果玻璃鲜艳透色质感）。
  final double saturation;

  /// Liquid 表面低不透明度透底 alpha（浅/深）。
  final double lightFillAlpha;
  final double darkFillAlpha;

  /// Material 静态表面分层不透明度（Thin < Regular < Thick 肉眼分档可辨）。
  final double materialLightAlpha;
  final double materialDarkAlpha;

  /// Material 静态表面随主色的微染浓度（Thin/Regular/Thick 逐档拉开色调）。
  final double materialTintStrength;

  /// 顶缘主高光峰值透明度（浅/深）。
  final double specularTopLightAlpha;
  final double specularTopDarkAlpha;

  /// 边缘折射轮廓亮线峰值（浅/深）。
  final double refractionRimLightAlpha;
  final double refractionRimDarkAlpha;

  /// 降透明 / 高对比度兜底高不透明度。
  final double fallbackAlpha;

  static const GlassTierSpec ultraThin = GlassTierSpec(
    sigma: 8,
    liquidSigma: 12,
    saturation: 1.38,
    lightFillAlpha: 0.22,
    darkFillAlpha: 0.20,
    materialLightAlpha: 0.62,
    materialDarkAlpha: 0.44,
    materialTintStrength: 0.03,
    specularTopLightAlpha: 0.68,
    specularTopDarkAlpha: 0.26,
    refractionRimLightAlpha: 0.40,
    refractionRimDarkAlpha: 0.16,
    fallbackAlpha: 0.92,
  );

  static const GlassTierSpec thin = GlassTierSpec(
    sigma: 14,
    liquidSigma: 16,
    saturation: 1.46,
    lightFillAlpha: 0.28,
    darkFillAlpha: 0.26,
    materialLightAlpha: 0.72,
    materialDarkAlpha: 0.56,
    materialTintStrength: 0.045,
    specularTopLightAlpha: 0.74,
    specularTopDarkAlpha: 0.30,
    refractionRimLightAlpha: 0.48,
    refractionRimDarkAlpha: 0.20,
    fallbackAlpha: 0.94,
  );

  static const GlassTierSpec regular = GlassTierSpec(
    sigma: 18,
    liquidSigma: 22,
    saturation: 1.52,
    lightFillAlpha: 0.36,
    darkFillAlpha: 0.34,
    materialLightAlpha: 0.84,
    materialDarkAlpha: 0.70,
    materialTintStrength: 0.065,
    specularTopLightAlpha: 0.84,
    specularTopDarkAlpha: 0.38,
    refractionRimLightAlpha: 0.58,
    refractionRimDarkAlpha: 0.24,
    fallbackAlpha: 0.94,
  );

  static const GlassTierSpec thick = GlassTierSpec(
    sigma: 26,
    liquidSigma: 26,
    saturation: 1.58,
    lightFillAlpha: 0.50,
    darkFillAlpha: 0.46,
    materialLightAlpha: 0.94,
    materialDarkAlpha: 0.84,
    materialTintStrength: 0.12,
    specularTopLightAlpha: 0.88,
    specularTopDarkAlpha: 0.42,
    refractionRimLightAlpha: 0.64,
    refractionRimDarkAlpha: 0.28,
    fallbackAlpha: 0.96,
  );

  static const GlassTierSpec clear = GlassTierSpec(
    sigma: 10,
    liquidSigma: 14,
    saturation: 1.65,
    lightFillAlpha: 0.14,
    darkFillAlpha: 0.16,
    materialLightAlpha: 0.48,
    materialDarkAlpha: 0.34,
    materialTintStrength: 0.02,
    specularTopLightAlpha: 0.90,
    specularTopDarkAlpha: 0.46,
    refractionRimLightAlpha: 0.62,
    refractionRimDarkAlpha: 0.30,
    fallbackAlpha: 0.88,
  );

  static GlassTierSpec of(GlassTier tier) => switch (tier) {
        GlassTier.ultraThin => ultraThin,
        GlassTier.thin => thin,
        GlassTier.regular => regular,
        GlassTier.thick => thick,
        GlassTier.clear => clear,
      };
}

/// 玻璃描边、镜面高光与透明降级统一常数。
abstract final class GlassStrokeTokens {
  static const double borderWidth = 0.8;
  static const double liquidBorderWidth = 1.0;
  static const double lightBorderAlpha = 0.58;
  static const double darkBorderAlpha = 0.22;
  static const double specularStartLightAlpha = 0.42;
  static const double specularStartDarkAlpha = 0.16;
  static const double outerContrastLightAlpha = 0.07;
  static const double outerContrastDarkAlpha = 0.32;
  static const double toastFallbackAlpha = 0.94;
  static const double sheetBorderLightAlpha = 0.55;
  static const double sheetBorderDarkAlpha = 0.14;
}

/// 饱和度 color matrix（amount=1 不变，>1 增饱和）。
ui.ColorFilter glassSaturationFilter(double amount) =>
    ui.ColorFilter.matrix(<double>[
      0.213 + 0.787 * amount,
      0.715 - 0.715 * amount,
      0.072 - 0.072 * amount,
      0,
      0,
      0.213 - 0.213 * amount,
      0.715 + 0.285 * amount,
      0.072 - 0.072 * amount,
      0,
      0,
      0.213 - 0.213 * amount,
      0.715 - 0.715 * amount,
      0.072 + 0.928 * amount,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
    ]);

/// 构建高斯模糊 + 色彩饱和度复合滤镜；降透明或 sigma <= 0 时返回 null。
ui.ImageFilter? buildGlassImageFilter({
  required double sigma,
  required double saturation,
  bool reduceTransparency = false,
}) {
  if (reduceTransparency || sigma <= 0) return null;
  final blur = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma);
  if ((saturation - 1.0).abs() < 0.001) return blur;
  return ui.ImageFilter.compose(
    outer: blur,
    inner: glassSaturationFilter(saturation),
  );
}
