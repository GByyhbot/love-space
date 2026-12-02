/// Liquid Glass 主题扩展（3.0.0 A1）：明暗材质、描边高光与无障碍降级开关。
library;

import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import 'glass_tokens.dart';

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

  /// 材质填充底色（用于真模糊层叠加）。
  Color tintColor(ColorScheme cs, GlassTier tier) {
    final spec = GlassTierSpec.of(tier);
    final base = isDark ? cs.surfaceContainerHigh : cs.surface;
    return base.withValues(alpha: isDark ? spec.darkFillAlpha : spec.lightFillAlpha);
  }

  /// 高不透明度降级底色（用于关闭透明效果或滚动列表卡片）。
  Color fallbackColor(ColorScheme cs, GlassTier tier) {
    final spec = GlassTierSpec.of(tier);
    final base = isDark ? cs.surfaceContainerHigh : cs.surface;
    return base.withValues(alpha: spec.fallbackAlpha);
  }

  /// 自适应精细描边色。
  Color borderColor(ColorScheme cs) {
    if (isDark) {
      return Colors.white.withValues(alpha: GlassStrokeTokens.darkBorderAlpha);
    }
    return Color.alphaBlend(
      Colors.white.withValues(alpha: GlassStrokeTokens.lightBorderAlpha),
      cs.outlineVariant.withValues(alpha: GlassStrokeTokens.sheetBorderLightAlpha),
    );
  }

  /// 对角线镜面折射高光渐变（topLeft -> bottomRight）。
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
