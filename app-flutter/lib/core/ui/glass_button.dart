/// 共享液态玻璃按钮（3.0.0 A2）：支持 primary / secondary / pill 三态、0.8px 镜面描边与双无障碍降级。
library;

import 'package:flutter/material.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/core/ui/pressable_scale.dart';

enum GlassButtonVariant { primary, secondary, pill }

class GlassButton extends StatelessWidget {
  const GlassButton({
    super.key,
    this.label,
    this.child,
    this.icon,
    required this.onPressed,
    this.variant = GlassButtonVariant.secondary,
    this.tier = GlassTier.thin,
    this.loading = false,
    this.minHeight = AppTouch.minTarget,
    this.padding,
    this.borderRadius,
    this.enableBlur = false,
    this.expanded = false,
    this.forceDark = false,
  }) : assert(label != null || child != null, 'label 或 child 至少传其一');

  final String? label;
  final Widget? child;
  final IconData? icon;
  final VoidCallback? onPressed;
  final GlassButtonVariant variant;
  final GlassTier tier;
  final bool loading;
  final double minHeight;
  final EdgeInsetsGeometry? padding;
  final double? borderRadius;
  final bool enableBlur;
  final bool expanded;
  final bool forceDark;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = forceDark || theme.brightness == Brightness.dark;
    final cs = forceDark
        ? ColorScheme.dark(primary: theme.colorScheme.primary)
        : theme.colorScheme;
    final inheritedGlass = GlassThemeExtension.of(context);
    final glass = forceDark
        ? GlassThemeExtension.fromBrightness(
            Brightness.dark,
            reduceTransparency: inheritedGlass.reduceTransparency,
            reduceMotion: inheritedGlass.reduceMotion,
            autoContrast: inheritedGlass.autoContrast,
          )
        : inheritedGlass;
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final reduceMotion = glass.effectiveReduceMotion(context);
    final spec = GlassTierSpec.of(tier);

    final enabled = onPressed != null && !loading;
    final effectiveTap = enabled ? onPressed : null;
    final radius = borderRadius ??
        (variant == GlassButtonVariant.pill
            ? AppRadius.pill
            : AppRadius.medium);
    final br = BorderRadius.circular(radius);
    final contentPad = padding ??
        EdgeInsets.symmetric(
          horizontal: Spacing.lg,
          vertical: Spacing.sm,
        );

    final Color fg = switch (variant) {
      GlassButtonVariant.primary =>
        enabled || loading ? cs.onPrimary : cs.onSurfaceVariant,
      GlassButtonVariant.secondary || GlassButtonVariant.pill =>
        enabled || loading ? cs.onSurface : cs.onSurfaceVariant,
    };

    final Color bg = switch (variant) {
      GlassButtonVariant.primary => !enabled && !loading
          ? cs.surfaceContainerHighest
          : cs.primary.withValues(alpha: reduceTransparency ? 1 : 0.96),
      GlassButtonVariant.secondary || GlassButtonVariant.pill =>
        !enabled || reduceTransparency
            ? cs.surfaceContainerHighest
            : (enableBlur
                ? glass.liquidTintColor(cs, tier)
                : glass.materialFillColor(cs, tier)),
    };

    final Color border = variant == GlassButtonVariant.primary
        ? Colors.white.withValues(alpha: dark ? 0.24 : 0.42)
        : glass.borderColor(cs);

    final Widget innerChild = ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: expanded ? double.infinity : AppTouch.minTarget,
        minHeight: minHeight,
      ),
      child: Center(
        widthFactor: expanded ? null : 1.0,
        child: Padding(
          padding: contentPad,
          child: Row(
            mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              if (loading) ...<Widget>[
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: fg,
                  ),
                ),
                const SizedBox(width: Spacing.sm),
              ] else if (icon != null) ...<Widget>[
                Icon(icon, size: 18, color: fg),
                const SizedBox(width: Spacing.sm),
              ],
              Flexible(
                child: DefaultTextStyle.merge(
                style: theme.textTheme.labelLarge?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
                child: child ?? Text(
                  label!,
                  maxLines: MediaQuery.textScalerOf(context).scale(14) > 18 ? 2 : 1,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    final innerBr = radius >= AppRadius.pill
        ? br
        : BorderRadius.circular(
            AppRadius.concentric(radius, GlassStrokeTokens.borderWidth),
          );
    final Widget tappable = Material(
      type: MaterialType.transparency,
      borderRadius: enableBlur ? br : innerBr,
      child: InkWell(
        borderRadius: enableBlur ? br : innerBr,
        onTap: effectiveTap,
        child: innerChild,
      ),
    );

    final Color? tintedAccent =
        variant == GlassButtonVariant.primary ? cs.primary : null;

    final Widget surface = enableBlur && enabled && !reduceTransparency
        ? LiquidGlassSurface(
            tier: tier,
            sigma: spec.liquidSigma,
            tint: variant == GlassButtonVariant.primary ? null : bg,
            accentTint: tintedAccent,
            borderRadius: br,
            enableSpecular: enabled,
            child: tappable,
          )
        : AnimatedContainer(
            duration: reduceMotion ? Duration.zero : Motion.fast,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: br,
              border: Border.all(
                color: border,
                width: GlassStrokeTokens.borderWidth,
              ),
              boxShadow: enabled
                  ? glass.glassShadows(
                      tier,
                      glowColor: tintedAccent,
                    )
                  : null,
            ),
            foregroundDecoration: enabled && !reduceTransparency
                ? BoxDecoration(
                    borderRadius: br,
                    gradient: glass.topSpecularSheen(tier, isLiquid: false),
                  )
                : null,
            child: tappable,
          );

    return Semantics(
      button: true,
      enabled: enabled,
      liveRegion: loading,
      value: loading ? '处理中' : null,
      child: GlassTapScale(
        enabled: enabled,
        pressedScale: 0.97,
        child: surface,
      ),
    );
  }
}
