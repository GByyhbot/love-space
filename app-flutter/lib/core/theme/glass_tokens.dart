/// Apple Liquid Glass 材质阶梯、描边高光与共享滤镜令牌（3.0.0 A1）。
library;

import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 五档 Liquid Glass 材质语义阶梯。
enum GlassTier {
  ultraThin,
  thin,
  regular,
  thick,
  clear,
}

/// 单档玻璃材质参数规格。
@immutable
class GlassTierSpec {
  const GlassTierSpec({
    required this.sigma,
    required this.saturation,
    required this.lightFillAlpha,
    required this.darkFillAlpha,
    required this.fallbackAlpha,
  });

  final double sigma;
  final double saturation;
  final double lightFillAlpha;
  final double darkFillAlpha;
  final double fallbackAlpha;

  static const GlassTierSpec ultraThin = GlassTierSpec(
    sigma: 8,
    saturation: 1.15,
    lightFillAlpha: 0.42,
    darkFillAlpha: 0.36,
    fallbackAlpha: 0.92,
  );

  static const GlassTierSpec thin = GlassTierSpec(
    sigma: 14,
    saturation: 1.25,
    lightFillAlpha: 0.56,
    darkFillAlpha: 0.50,
    fallbackAlpha: 0.94,
  );

  static const GlassTierSpec regular = GlassTierSpec(
    sigma: 18,
    saturation: 1.28,
    lightFillAlpha: 0.68,
    darkFillAlpha: 0.58,
    fallbackAlpha: 0.94,
  );

  static const GlassTierSpec thick = GlassTierSpec(
    sigma: 26,
    saturation: 1.32,
    lightFillAlpha: 0.78,
    darkFillAlpha: 0.68,
    fallbackAlpha: 0.96,
  );

  static const GlassTierSpec clear = GlassTierSpec(
    sigma: 10,
    saturation: 1.10,
    lightFillAlpha: 0.16,
    darkFillAlpha: 0.14,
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
  static const double lightBorderAlpha = 0.52;
  static const double darkBorderAlpha = 0.20;
  static const double specularStartLightAlpha = 0.34;
  static const double specularStartDarkAlpha = 0.12;
  static const double toastFallbackAlpha = 0.94;
  static const double sheetBorderLightAlpha = 0.55;
  static const double sheetBorderDarkAlpha = 0.12;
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
