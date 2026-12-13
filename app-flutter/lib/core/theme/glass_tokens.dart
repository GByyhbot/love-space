/// Apple Liquid Glass（极清透液态透明玻璃）材质令牌、用途角色与共享滤镜（v3.1 晶透版）。
///
/// 核心参数（机主预览定稿）：
/// · 壳层 Liquid（顶栏 / Dock）：浅色底不透明度 0.06、模糊 σ = 3.0、饱和度 1.38、折射亮边 0.32；
/// · 内容 Card（静态零模糊）：浅色底不透明度 0.18、微染 2.5%、定向折射亮边 0.32；
/// · 降透明 / 高对比度：统一实底兜底、零模糊、关闭装饰高光。
library;

import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 表面呈现类别：真实液态透明玻璃 vs 静态分层清透材质。
enum GlassSurfaceKind {
  liquid,
  material,
}

/// 按页面用途划分的玻璃材质角色（推荐新代码优先按角色取色与滤镜）。
enum GlassRole {
  /// 固定顶栏（实时模糊 σ=2，随滚动微提底色保可读）。
  chromeTop,

  /// 底部五栏悬浮 Dock（实时模糊 σ=2，底色 0.06，晶透水滴质感）。
  dock,

  /// 独立悬浮胶囊 / 工具组（仅在无父级取样时开启实时模糊）。
  floatingGroup,

  /// 普通内容卡片（零实时背景滤镜，静态 0.26 清透玻璃面）。
  content,

  /// 分组与输入框（零模糊，稍稳底色与聚焦描边）。
  field,

  /// 底部弹层与对话框（零模糊，高可读实体面 + 晶透顶缘亮边）。
  sheet,

  /// 受保护/隐私锁定页（纯实底，禁止透出底层内容）。
  protected,
}

/// 单角色材质参数规格。
@immutable
class GlassRoleSpec {
  const GlassRoleSpec({
    required this.usesBackdrop,
    required this.sigma,
    required this.saturation,
    required this.lightAlpha,
    required this.darkAlpha,
    required this.scrolledLightAlpha,
    required this.scrolledDarkAlpha,
    required this.tintStrength,
    required this.rimLightAlpha,
    required this.rimDarkAlpha,
    required this.fallbackAlpha,
  });

  final bool usesBackdrop;
  final double sigma;
  final double saturation;
  final double lightAlpha;
  final double darkAlpha;
  final double scrolledLightAlpha;
  final double scrolledDarkAlpha;
  final double tintStrength;
  final double rimLightAlpha;
  final double rimDarkAlpha;
  final double fallbackAlpha;

  static const GlassRoleSpec chromeTop = GlassRoleSpec(
    usesBackdrop: true,
    sigma: 3.0,
    saturation: 1.38,
    lightAlpha: 0.06,
    darkAlpha: 0.16,
    scrolledLightAlpha: 0.14,
    scrolledDarkAlpha: 0.24,
    tintStrength: 0.02,
    rimLightAlpha: 0.32,
    rimDarkAlpha: 0.26,
    fallbackAlpha: 1.0,
  );

  static const GlassRoleSpec dock = GlassRoleSpec(
    usesBackdrop: true,
    sigma: 3.0,
    saturation: 1.38,
    lightAlpha: 0.06,
    darkAlpha: 0.18,
    scrolledLightAlpha: 0.06,
    scrolledDarkAlpha: 0.18,
    tintStrength: 0.02,
    rimLightAlpha: 0.32,
    rimDarkAlpha: 0.28,
    fallbackAlpha: 1.0,
  );

  static const GlassRoleSpec floatingGroup = GlassRoleSpec(
    usesBackdrop: true,
    sigma: 3.0,
    saturation: 1.38,
    lightAlpha: 0.08,
    darkAlpha: 0.20,
    scrolledLightAlpha: 0.08,
    scrolledDarkAlpha: 0.20,
    tintStrength: 0.025,
    rimLightAlpha: 0.32,
    rimDarkAlpha: 0.26,
    fallbackAlpha: 1.0,
  );

  static const GlassRoleSpec content = GlassRoleSpec(
    usesBackdrop: false,
    sigma: 0.0,
    saturation: 1.0,
    lightAlpha: 0.18,
    darkAlpha: 0.26,
    scrolledLightAlpha: 0.18,
    scrolledDarkAlpha: 0.26,
    tintStrength: 0.025,
    rimLightAlpha: 0.32,
    rimDarkAlpha: 0.24,
    fallbackAlpha: 1.0,
  );

  static const GlassRoleSpec field = GlassRoleSpec(
    usesBackdrop: false,
    sigma: 0.0,
    saturation: 1.0,
    lightAlpha: 0.24,
    darkAlpha: 0.32,
    scrolledLightAlpha: 0.24,
    scrolledDarkAlpha: 0.32,
    tintStrength: 0.025,
    rimLightAlpha: 0.32,
    rimDarkAlpha: 0.22,
    fallbackAlpha: 1.0,
  );

  /// 弹层 / 弹窗（2026-12-13 主人二次拍板改**真液态玻璃**）：
  /// `usesBackdrop: true` + σ=3 + 增饱和 1.38，与顶栏 / Dock / 互动抽屉同款
  /// 实时背景滤镜，背后内容真实模糊透出。底色 α 取 0.30/0.34（高于 Dock 的
  /// 0.06）——弹层内文字与表单多，靠模糊 + 这层薄底保可读。液态折射亮边
  /// 0.46/0.36。降透明时 `fallbackAlpha: 1.0` 退回实心。
  static const GlassRoleSpec sheet = GlassRoleSpec(
    usesBackdrop: true,
    sigma: 3.0,
    saturation: 1.38,
    lightAlpha: 0.30,
    darkAlpha: 0.34,
    scrolledLightAlpha: 0.30,
    scrolledDarkAlpha: 0.34,
    tintStrength: 0.03,
    rimLightAlpha: 0.46,
    rimDarkAlpha: 0.36,
    fallbackAlpha: 1.0,
  );

  static const GlassRoleSpec protected = GlassRoleSpec(
    usesBackdrop: false,
    sigma: 0.0,
    saturation: 1.0,
    lightAlpha: 1.0,
    darkAlpha: 1.0,
    scrolledLightAlpha: 1.0,
    scrolledDarkAlpha: 1.0,
    tintStrength: 0.0,
    rimLightAlpha: 0.0,
    rimDarkAlpha: 0.0,
    fallbackAlpha: 1.0,
  );

  static GlassRoleSpec of(GlassRole role) => switch (role) {
        GlassRole.chromeTop => chromeTop,
        GlassRole.dock => dock,
        GlassRole.floatingGroup => floatingGroup,
        GlassRole.content => content,
        GlassRole.field => field,
        GlassRole.sheet => sheet,
        GlassRole.protected => protected,
      };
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

  /// A1 兼容基线模糊刻度（保留供历史单测与试验页对照）。
  final double sigma;

  /// Liquid 浮动面晶透模糊强度（定稿 2.0，thick 4.0）。
  final double liquidSigma;

  /// 色彩饱和度微提系数（1.24–1.30 呈现清澈透色而非发油）。
  final double saturation;

  /// Liquid 表面晶透不透明度（浅/深）。
  final double lightFillAlpha;
  final double darkFillAlpha;

  /// Material 静态清透表面分层不透明度（Thin 0.26 < Regular 0.34 < Thick 0.88）。
  final double materialLightAlpha;
  final double materialDarkAlpha;

  /// Material 静态表面随主色的微染浓度。
  final double materialTintStrength;

  /// 顶缘镜面高光峰值透明度（浅/深）。
  final double specularTopLightAlpha;
  final double specularTopDarkAlpha;

  /// 边缘水滴折射亮线峰值（浅/深，定稿 0.48）。
  final double refractionRimLightAlpha;
  final double refractionRimDarkAlpha;

  /// 降透明 / 高对比度兜底高不透明度。
  final double fallbackAlpha;

  static const GlassTierSpec ultraThin = GlassTierSpec(
    sigma: 8,
    liquidSigma: 2.5,
    saturation: 1.34,
    lightFillAlpha: 0.05,
    darkFillAlpha: 0.14,
    materialLightAlpha: 0.14,
    materialDarkAlpha: 0.22,
    materialTintStrength: 0.02,
    specularTopLightAlpha: 0.28,
    specularTopDarkAlpha: 0.18,
    refractionRimLightAlpha: 0.28,
    refractionRimDarkAlpha: 0.22,
    fallbackAlpha: 0.96,
  );

  static const GlassTierSpec thin = GlassTierSpec(
    sigma: 14,
    liquidSigma: 3.0,
    saturation: 1.38,
    lightFillAlpha: 0.06,
    darkFillAlpha: 0.16,
    materialLightAlpha: 0.18,
    materialDarkAlpha: 0.26,
    materialTintStrength: 0.025,
    specularTopLightAlpha: 0.32,
    specularTopDarkAlpha: 0.20,
    refractionRimLightAlpha: 0.32,
    refractionRimDarkAlpha: 0.24,
    fallbackAlpha: 0.96,
  );

  static const GlassTierSpec regular = GlassTierSpec(
    sigma: 18,
    liquidSigma: 3.0,
    saturation: 1.38,
    lightFillAlpha: 0.06,
    darkFillAlpha: 0.18,
    materialLightAlpha: 0.24,
    materialDarkAlpha: 0.32,
    materialTintStrength: 0.035,
    specularTopLightAlpha: 0.36,
    specularTopDarkAlpha: 0.22,
    refractionRimLightAlpha: 0.32,
    refractionRimDarkAlpha: 0.26,
    fallbackAlpha: 0.94,
  );

  static const GlassTierSpec thick = GlassTierSpec(
    sigma: 26,
    liquidSigma: 5.0,
    saturation: 1.38,
    lightFillAlpha: 0.14,
    darkFillAlpha: 0.26,
    materialLightAlpha: 0.86,
    materialDarkAlpha: 0.86,
    materialTintStrength: 0.05,
    specularTopLightAlpha: 0.42,
    specularTopDarkAlpha: 0.24,
    refractionRimLightAlpha: 0.36,
    refractionRimDarkAlpha: 0.28,
    fallbackAlpha: 0.98,
  );

  static const GlassTierSpec clear = GlassTierSpec(
    sigma: 10,
    liquidSigma: 3.0,
    saturation: 1.38,
    lightFillAlpha: 0.05,
    darkFillAlpha: 0.14,
    materialLightAlpha: 0.14,
    materialDarkAlpha: 0.20,
    materialTintStrength: 0.015,
    specularTopLightAlpha: 0.30,
    specularTopDarkAlpha: 0.20,
    refractionRimLightAlpha: 0.32,
    refractionRimDarkAlpha: 0.24,
    fallbackAlpha: 0.96,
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
  static const double cardRimWidth = 1.25;
  static const double liquidBorderWidth = 1.0;
  static const double liquidRimWidth = 1.5;
  static const double lightBorderAlpha = 0.32;
  static const double darkBorderAlpha = 0.24;
  static const double specularStartLightAlpha = 0.24;
  static const double specularStartDarkAlpha = 0.14;
  static const double outerContrastLightAlpha = 0.06;
  static const double outerContrastDarkAlpha = 0.28;
  static const double toastFallbackAlpha = 0.94;
  static const double sheetBorderLightAlpha = 0.42;
  static const double sheetBorderDarkAlpha = 0.22;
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
