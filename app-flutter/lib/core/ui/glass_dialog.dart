/// 共享玻璃弹窗。常规高度固定操作区，键盘挤压时允许整窗内容滚动。
library;

import 'package:flutter/material.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/liquid_glass_shader.dart';
import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/glass_transition.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'glass_form.dart';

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
    final modalDepth = GlassModalDepthScope.depthOf(context);
    final isNested = modalDepth >= 1;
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
    final useBackdrop = glass.shouldUseBackdrop(context, GlassRole.sheet);
    final baseGrad = !useBackdrop
        ? null
        : glass.roleSurfaceGradient(context, cs, GlassRole.sheet);
    // 二级嵌套弹窗在一级抽屉/弹窗之上适度增强可读底色与立体纵深，层次分明不糊成一片。
    final surfaceGrad = (baseGrad != null && isNested && LiquidGlassShader.isReady)
        ? LinearGradient(
            begin: baseGrad.begin,
            end: baseGrad.end,
            stops: baseGrad.stops,
            colors: baseGrad.colors
                .map((c) => c.withValues(alpha: (c.a + 0.10).clamp(0.0, 0.92)))
                .toList(growable: false),
          )
        : baseGrad;
    final body = Builder(
      builder: (dialogCtx) => _dialogBody(
        dialogCtx,
        theme,
        cs,
        br,
        fill,
        surfaceGrad,
        rimColor,
        enableSpecular,
        reduceTransparency,
        isNested,
        padding,
      ),
    );
    final shadows = isNested
        ? <BoxShadow>[
            ...glass.glassShadows(tier, elevated: true),
            BoxShadow(
              color: Colors.black.withValues(alpha: dark ? 0.42 : 0.14),
              blurRadius: 34,
              spreadRadius: -2,
              offset: const Offset(0, 14),
            ),
          ]
        : glass.glassShadows(tier, elevated: true);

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
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: br,
            boxShadow: shadows,
          ),
          child: ClipRRect(
            borderRadius: br,
            child: !useBackdrop
                ? GlassModalDepthScope(depth: modalDepth + 1, child: body)
                : LiquidGlassBackdrop(
                    role: GlassRole.sheet,
                    radius: AppRadius.xl,
                    glass: glass,
                    opticsOverride: LiquidGlassOptics.dialog,
                    surfaceOverlayColor: Color.alphaBlend(
                      (surfaceGrad?.colors[1] ?? fill),
                      glassModalBarrier(theme.brightness),
                    ),
                    child: GlassBackdropScope(
                      sampled: true,
                      child: GlassModalDepthScope(
                        depth: modalDepth + 1,
                        child: body,
                      ),
                    ),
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
    bool isNested,
    EdgeInsetsGeometry padding,
  ) {
    final glass = GlassThemeExtension.of(context);
    final dark = theme.brightness == Brightness.dark;
    final liveGlass = LiquidGlassShader.isReady && !reduceTransparency;
    final overDark = liveGlass ? glass.adaptiveIsOverDark(context) : dark;
    final titleColor = liveGlass
        ? glass.adaptiveGlassForeground(cs, darkOverride: overDark)
        : cs.onSurface;
    final titleShadows = liveGlass
        ? glass.adaptiveGlassTextShadows(context, darkOverride: overDark)
        : null;
    final bodyColor = liveGlass
        ? glass.adaptiveGlassForeground(
            cs,
            emphasis: false,
            darkOverride: overDark,
          )
        : cs.onSurfaceVariant;
    return Container(
      decoration: BoxDecoration(
        color: surfaceGrad == null ? fill : null,
        gradient: surfaceGrad,
        borderRadius: br,
      ),
      foregroundDecoration: (enableSpecular && !reduceTransparency)
          ? BoxDecoration(
              borderRadius: br,
              gradient: glass.topSpecularSheen(tier, isLiquid: isNested),
            )
          : null,
      child: CustomPaint(
        foregroundPainter: LiquidGlassRimPainter(
          borderRadius: br,
          gradient: reduceTransparency
              ? null
              : glass.roleRimGradient(
                  cs,
                  isNested ? GlassRole.chromeTop : GlassRole.sheet,
                ),
          solidColor: reduceTransparency ? rimColor : null,
          contrastAlpha: dark
              ? GlassStrokeTokens.outerContrastDarkAlpha
              : GlassStrokeTokens.outerContrastLightAlpha,
          strokeWidth: isNested
              ? GlassStrokeTokens.liquidRimWidth + 0.25
              : GlassStrokeTokens.liquidRimWidth,
        ),
        child: Padding(
          padding: padding,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final details = Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (icon != null) ...[
                    Center(child: icon!),
                    const SizedBox(height: Spacing.md),
                  ],
                  if (title != null)
                    DefaultTextStyle.merge(
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: titleColor,
                        shadows: titleShadows,
                      ),
                      child: title!,
                    ),
                  if (title != null && content != null)
                    const SizedBox(height: Spacing.sm),
                  if (content != null)
                    DefaultTextStyle.merge(
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: bodyColor,
                        height: 1.45,
                      ),
                      child: GlassForm(child: content!),
                    ),
                ],
              );
              final buttons = [
                if (actions.isNotEmpty) ...[
                  const SizedBox(height: Spacing.lg),
                  OverflowBar(
                    alignment: MainAxisAlignment.end,
                    spacing: Spacing.sm,
                    overflowSpacing: Spacing.sm,
                    children: actions,
                  ),
                ],
              ];
              final cramped =
                  constraints.maxHeight <
                  100 +
                      actions.length *
                          (40 + MediaQuery.textScalerOf(context).scale(16));
              if (cramped) {
                return SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [details, ...buttons],
                  ),
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Flexible(child: SingleChildScrollView(child: details)),
                  ...buttons,
                ],
              );
            },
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
  final reduceMotion = GlassThemeExtension.of(context)
      .effectiveReduceMotion(context);
  final parentDepth = GlassModalDepthScope.depthOf(context);
  final brightness = Theme.of(context).brightness;
  final baseBarrier = barrierColor ?? glassModalBarrier(brightness);
  // 二级弹窗压暗稍深，让一级抽屉/弹窗自然退后一层。
  final effectiveBarrier = (barrierColor == null && parentDepth >= 1)
      ? baseBarrier.withValues(alpha: (baseBarrier.a + 0.10).clamp(0.0, 0.72))
      : baseBarrier;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel:
        barrierLabel ??
        MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: effectiveBarrier,
    transitionDuration: reduceMotion ? Duration.zero : Motion.medium,
    pageBuilder: (dialogContext, _, _) => GlassModalDepthScope(
      depth: parentDepth,
      child: SafeArea(child: Builder(builder: builder)),
    ),
    transitionBuilder: (dialogContext, animation, _, child) =>
        GlassTransition(animation: animation, child: child),
  );
}
