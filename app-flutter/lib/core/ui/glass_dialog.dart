/// 共享弹窗容器（3.0.0 A2 / A3 返工二）：采用 Thick Material 静态实体质感（高可读底色 + 顶缘高光 + 折射描边），避免动画弹出阶段动态模糊重影。
library;

import 'package:flutter/material.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/glass_transition.dart';
import 'package:love_space/core/ui/liquid_glass.dart';

class GlassDialog extends StatelessWidget {
  const GlassDialog({
    super.key,
    this.title,
    this.content,
    this.actions = const <Widget>[],
    this.icon,
    this.tier = GlassTier.thick,
    this.maxWidth = 360,
    this.enableSpecular = true,
    this.padding = const EdgeInsets.all(Spacing.xl),
  });

  final Widget? title;
  final Widget? content;
  final List<Widget> actions;
  final Widget? icon;
  final GlassTier tier;
  final double maxWidth;
  final bool enableSpecular;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final br = BorderRadius.circular(AppRadius.xl);
    final fill = reduceTransparency
        ? glass.fallbackColor(cs, tier)
        : Color.alphaBlend(
            cs.primary.withValues(alpha: dark ? 0.04 : 0.025),
            dark ? cs.surfaceContainerHigh : Colors.white,
          ).withValues(alpha: dark ? 0.88 : 0.86);
    final rimColor = reduceTransparency
        ? glass.borderColor(cs)
        : Colors.white.withValues(alpha: dark ? 0.36 : 0.82);
    final surfaceGrad = glass.roleSurfaceGradient(context, cs, GlassRole.sheet);
    // 弹窗同步改真液态玻璃（2026-12-13 主人二次拍板）：实时背景滤镜，
    // 降透明 / 父级已取样时自动退回静态实心。
    final dialogFilter = glass.roleImageFilter(context, GlassRole.sheet);

    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: br),
      insetPadding: const EdgeInsets.symmetric(
        horizontal: Spacing.xl,
        vertical: Spacing.xl,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: ClipRRect(
          borderRadius: br,
          child: dialogFilter == null
              ? _dialogBody(context, theme, cs, br, fill, surfaceGrad, rimColor,
                  enableSpecular, reduceTransparency, padding)
              : BackdropFilter(
                  filter: dialogFilter,
                  child: GlassBackdropScope(
                    sampled: true,
                    child: _dialogBody(context, theme, cs, br, fill, surfaceGrad,
                        rimColor, enableSpecular, reduceTransparency, padding),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _dialogBody(
    BuildContext context,
    ThemeData theme,
    ColorScheme cs,
    BorderRadius br,
    Color fill,
    LinearGradient? surfaceGrad,
    Color rimColor,
    bool enableSpecular,
    bool reduceTransparency,
    EdgeInsetsGeometry padding,
  ) {
    final glass = GlassThemeExtension.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Container(
          decoration: BoxDecoration(
            color: surfaceGrad == null ? fill : null,
            gradient: surfaceGrad,
            borderRadius: br,
            boxShadow: glass.glassShadows(tier, elevated: true),
          ),
          foregroundDecoration: (enableSpecular && !reduceTransparency)
              ? BoxDecoration(
                  borderRadius: br,
                  gradient: glass.topSpecularSheen(tier, isLiquid: false),
                )
              : null,
          child: CustomPaint(
            foregroundPainter: LiquidGlassRimPainter(
              borderRadius: br,
              gradient: reduceTransparency
                  ? null
                  : glass.roleRimGradient(cs, GlassRole.sheet),
              solidColor: reduceTransparency ? rimColor : null,
              contrastAlpha: dark
                  ? GlassStrokeTokens.outerContrastDarkAlpha
                  : GlassStrokeTokens.outerContrastLightAlpha,
              strokeWidth: GlassStrokeTokens.liquidRimWidth,
            ),
            child: Padding(
              padding: padding,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (icon != null) ...<Widget>[
                    Center(child: icon!),
                    const SizedBox(height: Spacing.md),
                  ],
                  if (title != null)
                    DefaultTextStyle.merge(
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                      child: title!,
                    ),
                  if (title != null && content != null)
                    const SizedBox(height: Spacing.sm),
                  if (content != null)
                    Flexible(
                      child: SingleChildScrollView(
                        child: DefaultTextStyle.merge(
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: cs.onSurfaceVariant,
                            height: 1.45,
                          ),
                          child: content!,
                        ),
                      ),
                    ),
                  if (actions.isNotEmpty) ...<Widget>[
                    const SizedBox(height: Spacing.lg),
                    OverflowBar(
                      alignment: MainAxisAlignment.end,
                      spacing: Spacing.sm,
                      overflowSpacing: Spacing.sm,
                      children: actions,
                    ),
                  ],
                ],
              ),
            ),
          ),
      );
  }
}

/// 以统一玻璃淡入轻缩放转场弹出 [GlassDialog]；开启减弱动效时零动画直显。
Future<T?> showGlassDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
}) {
  final reduceMotion =
      GlassThemeExtension.of(context).effectiveReduceMotion(context);
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: barrierLabel ??
        MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: barrierColor ?? Colors.black.withValues(alpha: 0.42),
    transitionDuration: reduceMotion ? Duration.zero : Motion.medium,
    pageBuilder: (dialogContext, _, _) => builder(dialogContext),
    transitionBuilder: (dialogContext, animation, _, child) =>
        GlassTransition(animation: animation, child: child),
  );
}
