/// Liquid Glass 与 Material 主题扩展（3.0.0 A1/A3 返工）：
/// 提供真玻璃低透色、染色玻璃、静态 Material 分档填色、顶缘高光及边缘折射渐变。
library;

import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import 'glass_tokens.dart';

/// 统一动效门控入口：App 动效开关（space.motion，经主题 [GlassThemeExtension.reduceMotion]
/// 注入）或系统「移除动画」任一开启即视为关闭。组件一律经此判断，不再各自读
/// `spaceAppearanceProvider.motion`（后者看不到系统开关）。
extension MotionPolicyX on BuildContext {
  bool get motionOn =>
      !GlassThemeExtension.of(this).effectiveReduceMotion(this);
}

@immutable
class GlassThemeExtension extends ThemeExtension<GlassThemeExtension> {
  const GlassThemeExtension({
    required this.brightness,
    this.reduceTransparency = false,
    this.reduceMotion = false,
    this.toastFallbackAlpha = GlassStrokeTokens.toastFallbackAlpha,
  });

  factory GlassThemeExtension.fromBrightness(
    Brightness brightness, {
    bool reduceTransparency = false,
    bool reduceMotion = false,
  }) =>
      GlassThemeExtension(
        brightness: brightness,
        reduceTransparency: reduceTransparency,
        reduceMotion: reduceMotion,
      );

  final Brightness brightness;
  final bool reduceTransparency;
  final bool reduceMotion;
  final double toastFallbackAlpha;

  bool get isDark => brightness == Brightness.dark;

  /// 读取主题内的玻璃扩展；独立单测未注入时自动按当前亮度回落默认值。
  static GlassThemeExtension of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<GlassThemeExtension>() ??
        GlassThemeExtension.fromBrightness(theme.brightness);
  }

  /// 是否启用透明降级（应用内开关或系统高对比度）。
  bool effectiveReduceTransparency(BuildContext context) =>
      reduceTransparency || (MediaQuery.maybeHighContrastOf(context) ?? false);

  /// 是否启用动效减弱（应用内开关或系统 Reduce Motion）。
  bool effectiveReduceMotion(BuildContext context) =>
      reduceMotion || MediaQuery.disableAnimationsOf(context);

  /// Liquid 口径低不透明度透底色（含轻微主题色调，支持 [accentTint] 染色玻璃）。
  Color liquidTintColor(
    ColorScheme cs,
    GlassTier tier, {
    Color? accentTint,
  }) {
    final spec = GlassTierSpec.of(tier);
    if (accentTint != null) {
      final baseFill = Color.alphaBlend(
        accentTint.withValues(alpha: isDark ? 0.44 : 0.56),
        (isDark ? cs.surfaceContainerHigh : Colors.white)
            .withValues(alpha: isDark ? 0.28 : 0.24),
      );
      return baseFill.withValues(alpha: isDark ? 0.54 : 0.62);
    }
    final neutral = isDark ? cs.surfaceContainerHigh : Colors.white;
    final tintedNeutral = Color.alphaBlend(
      cs.primary.withValues(alpha: isDark ? 0.06 : 0.04),
      neutral,
    );
    return tintedNeutral.withValues(
      alpha: isDark ? spec.darkFillAlpha : spec.lightFillAlpha,
    );
  }

  /// 兼容旧接口：转发到 [liquidTintColor]。
  Color tintColor(ColorScheme cs, GlassTier tier) =>
      liquidTintColor(cs, tier);

  /// Material 口径静态实体分档底色（Thin < Regular < Thick 透明度、色调浓度肉眼可辨）。
  Color materialFillColor(ColorScheme cs, GlassTier tier) {
    final spec = GlassTierSpec.of(tier);
    final base = isDark ? cs.surfaceContainerHigh : cs.surface;
    final tint = isDark ? cs.primaryContainer : cs.primary;
    final tinted = Color.alphaBlend(
      tint.withValues(alpha: spec.materialTintStrength),
      base,
    );
    return tinted.withValues(
      alpha: isDark ? spec.materialDarkAlpha : spec.materialLightAlpha,
    );
  }

  /// 高不透明度降级底色（开启透明降级或高对比度时关闭透底与模糊）。
  Color fallbackColor(
    ColorScheme cs,
    GlassTier tier, {
    Color? accentTint,
  }) {
    final spec = GlassTierSpec.of(tier);
    if (accentTint != null) {
      return accentTint.withValues(alpha: 0.96);
    }
    final base = isDark ? cs.surfaceContainerHigh : cs.surface;
    return base.withValues(alpha: spec.fallbackAlpha);
  }

  /// 顶缘为主光的液态/材质镜面高光渐变（topCenter -> 中上部渐隐）。
  LinearGradient topSpecularSheen(
    GlassTier tier, {
    bool isLiquid = true,
  }) {
    final spec = GlassTierSpec.of(tier);
    final peak = isDark ? spec.specularTopDarkAlpha : spec.specularTopLightAlpha;
    final alpha = isLiquid ? (peak * 0.42).clamp(0.08, 0.42) : (peak * 0.26).clamp(0.05, 0.28);
    return LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: const <double>[0.0, 0.16, 0.48],
      colors: <Color>[
        Colors.white.withValues(alpha: alpha),
        Colors.white.withValues(alpha: alpha * 0.35),
        Colors.white.withValues(alpha: 0),
      ],
    );
  }

  /// 3D 边缘折射亮线渐变（顶部高亮 -> 两侧微主题色折射 -> 底部轻微反光）。
  LinearGradient rimRefractionGradient(
    ColorScheme cs,
    GlassTier tier, {
    bool isLiquid = true,
  }) {
    final spec = GlassTierSpec.of(tier);
    final peak = isDark ? spec.refractionRimDarkAlpha : spec.refractionRimLightAlpha;
    final topAlpha = isLiquid ? (peak * 1.35).clamp(0.18, 0.90) : (peak * 0.90).clamp(0.12, 0.64);
    final midTint = Color.alphaBlend(
      cs.primary.withValues(alpha: isLiquid ? 0.28 : 0.16),
      Colors.white,
    ).withValues(alpha: topAlpha * (isDark ? 0.42 : 0.48));
    final bottomAlpha = topAlpha * (isDark ? 0.24 : 0.32);
    return LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      stops: const <double>[0.0, 0.45, 1.0],
      colors: <Color>[
        Colors.white.withValues(alpha: topAlpha),
        midTint,
        Colors.white.withValues(alpha: bottomAlpha),
      ],
    );
  }

  /// 自适应精细描边色（向后兼容静态 Border.all 调用点）。
  Color borderColor(ColorScheme cs) {
    if (isDark) {
      return Colors.white.withValues(alpha: GlassStrokeTokens.darkBorderAlpha);
    }
    return Color.alphaBlend(
      Colors.white.withValues(alpha: GlassStrokeTokens.lightBorderAlpha),
      cs.outlineVariant.withValues(alpha: GlassStrokeTokens.sheetBorderLightAlpha),
    );
  }

  /// 对角线镜面高光渐变（保留兼容）。
  LinearGradient specularGradient() {
    final startAlpha = isDark
        ? GlassStrokeTokens.specularStartDarkAlpha
        : GlassStrokeTokens.specularStartLightAlpha;
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[
        Colors.white.withValues(alpha: startAlpha),
        Colors.white.withValues(alpha: 0),
      ],
    );
  }

  /// 按材质层级分档的环境影与接触影（可选染色光晕）。
  List<BoxShadow> glassShadows(
    GlassTier tier, {
    bool elevated = false,
    Color? glowColor,
  }) {
    final factor = switch (tier) {
      GlassTier.clear => 0.72,
      GlassTier.ultraThin => 0.80,
      GlassTier.thin => 0.90,
      GlassTier.regular => 1.05,
      GlassTier.thick => 1.28,
    };
    final mult = elevated ? factor * 1.2 : factor;
    return <BoxShadow>[
      BoxShadow(
        color: Colors.black.withValues(alpha: (isDark ? 0.34 : 0.055) * mult),
        blurRadius: 6 * mult,
        offset: const Offset(0, 1.5),
      ),
      BoxShadow(
        color: Colors.black.withValues(alpha: (isDark ? 0.42 : 0.095) * mult),
        blurRadius: 22 * mult,
        spreadRadius: -4,
        offset: Offset(0, 8 * mult),
      ),
      if (glowColor != null)
        BoxShadow(
          color: glowColor.withValues(alpha: isDark ? 0.28 : 0.22),
          blurRadius: 18,
          spreadRadius: -3,
          offset: const Offset(0, 6),
        ),
    ];
  }

  @override
  GlassThemeExtension copyWith({
    Brightness? brightness,
    bool? reduceTransparency,
    bool? reduceMotion,
    double? toastFallbackAlpha,
  }) {
    return GlassThemeExtension(
      brightness: brightness ?? this.brightness,
      reduceTransparency: reduceTransparency ?? this.reduceTransparency,
      reduceMotion: reduceMotion ?? this.reduceMotion,
      toastFallbackAlpha: toastFallbackAlpha ?? this.toastFallbackAlpha,
    );
  }

  @override
  GlassThemeExtension lerp(
    covariant ThemeExtension<GlassThemeExtension>? other,
    double t,
  ) {
    if (other is! GlassThemeExtension) return this;
    return GlassThemeExtension(
      brightness: t < 0.5 ? brightness : other.brightness,
      reduceTransparency: t < 0.5 ? reduceTransparency : other.reduceTransparency,
      reduceMotion: t < 0.5 ? reduceMotion : other.reduceMotion,
      toastFallbackAlpha:
          lerpDouble(toastFallbackAlpha, other.toastFallbackAlpha, t) ??
              toastFallbackAlpha,
    );
  }
}
