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
    final reduceMotion = glass.effectiveReduceMotion(context);
    final routeAnim = reduceMotion ? null : ModalRoute.of(context)?.animation;
    final modalDepth = GlassModalDepthScope.depthOf(context);
    final isNested = modalDepth >= 1;
    final largeText = MediaQuery.textScalerOf(context).scale(16) >= 22;
    final compact = MediaQuery.sizeOf(context).width < 360 || largeText;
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
    // 统一采用与菜单完全一致的液态水晶玻璃材质，弹窗增加 0.12（二级嵌套 0.16）晶面衬底，
    // 保留厚边折射的同时彻底避免底层照片/数字穿透影响表单与日历读数。
    final surfaceGrad = !useBackdrop
        ? null
        : (LiquidGlassShader.isReady
            ? glass.menuGlassSurfaceGradient(
                cs,
                darkOverride: dark,
                alphaBoost: (isNested ? 0.16 : 0.12) + (dark ? 0.06 : 0),
              )
            : glass.roleSurfaceGradient(context, cs, GlassRole.sheet));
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
        routeAnim,
      ),
    );
    final shadows = glass.menuGlassShadows(
      darkOverride: dark,
      reduced: reduceTransparency,
      elevated: isNested,
    );

    Widget buildShell(double shellAlpha) {
      final effectiveShadows = shellAlpha >= 0.999
          ? shadows
          : <BoxShadow>[
              for (final s in shadows)
                BoxShadow(
                  color: s.color.withValues(alpha: s.color.a * shellAlpha),
                  offset: s.offset,
                  blurRadius: s.blurRadius,
                  spreadRadius: s.spreadRadius,
                  blurStyle: s.blurStyle,
                ),
            ];
      return DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: br,
          boxShadow: effectiveShadows,
        ),
        child: ClipRRect(
          borderRadius: br,
          child: !useBackdrop
              ? GlassModalDepthScope(depth: modalDepth + 1, child: body)
              : LiquidGlassBackdrop(
                  role: GlassRole.sheet,
                  radius: AppRadius.xl,
                  glass: glass,
                  animation: routeAnim,
                  opticsOverride: LiquidGlassOptics.menu,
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
      );
    }

    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: br),
      insetPadding: EdgeInsets.symmetric(
        horizontal: compact ? Spacing.md : Spacing.xl,
        vertical: compact ? Spacing.md : Spacing.xl,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: routeAnim == null
            ? buildShell(1.0)
            : AnimatedBuilder(
                animation: routeAnim,
                builder: (_, _) => buildShell(
                  Curves.easeOut.transform(
                    (routeAnim.value / 0.72).clamp(0.0, 1.0),
                  ),
                ),
              ),
      ),
    );
  }

  static LinearGradient _scaleGradientAlpha(
    LinearGradient gradient,
    double factor,
  ) {
    if (factor >= 0.999) return gradient;
    return LinearGradient(
      begin: gradient.begin,
      end: gradient.end,
      stops: gradient.stops,
      tileMode: gradient.tileMode,
      transform: gradient.transform,
      colors: <Color>[
        for (final c in gradient.colors) c.withValues(alpha: c.a * factor),
      ],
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
    Animation<double>? routeAnim,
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
    final shellFactor = routeAnim == null
        ? 1.0
        : Curves.easeOut.transform((routeAnim.value / 0.72).clamp(0.0, 1.0));
    final scaledGrad = surfaceGrad == null
        ? null
        : _scaleGradientAlpha(surfaceGrad, shellFactor);
    final scaledFill = fill.withValues(alpha: fill.a * shellFactor);
    final scaledSheen = (enableSpecular && !reduceTransparency)
        ? _scaleGradientAlpha(
            glass.topSpecularSheen(GlassTier.thin, isLiquid: true),
            shellFactor,
          )
        : null;
    final scaledRimGrad = reduceTransparency
        ? null
        : _scaleGradientAlpha(
            glass.roleRimGradient(cs, GlassRole.chromeTop),
            shellFactor,
          );

    final innerContent = Padding(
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
                  child: Semantics(header: true, namesRoute: true, child: title!),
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
                overflowAlignment: OverflowBarAlignment.end,
                children: actions,
              ),
            ],
          ];
          final cramped =
              (actions.length > 1 && MediaQuery.textScalerOf(context).scale(16) >= 22) ||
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
    );

    // 内容淡入放在 LiquidGlassBackdrop 内侧，绝不包裹外层玻璃（防 Impeller OpacityLayer 闪白底）。
    final revealedInner = routeAnim == null
        ? innerContent
        : FadeTransition(
            opacity: routeAnim.drive(
              CurveTween(
                curve: const Interval(0.14, 1.0, curve: Curves.easeOut),
              ),
            ),
            child: innerContent,
          );

    return Container(
      decoration: BoxDecoration(
        color: scaledGrad == null ? scaledFill : null,
        gradient: scaledGrad,
        borderRadius: br,
      ),
      foregroundDecoration: scaledSheen != null
          ? BoxDecoration(
              borderRadius: br,
              gradient: scaledSheen,
            )
          : null,
      child: CustomPaint(
        foregroundPainter: LiquidGlassRimPainter(
          borderRadius: br,
          gradient: scaledRimGrad,
          solidColor: reduceTransparency
              ? rimColor.withValues(alpha: rimColor.a * shellFactor)
              : null,
          contrastAlpha: (dark
                  ? GlassStrokeTokens.outerContrastDarkAlpha
                  : GlassStrokeTokens.outerContrastLightAlpha) *
              shellFactor,
          strokeWidth: isNested
              ? GlassStrokeTokens.liquidRimWidth + 0.25
              : GlassStrokeTokens.liquidRimWidth,
        ),
        child: revealedInner,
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
    transitionBuilder: (dialogContext, animation, _, child) => GlassTransition(
      animation: animation,
      enableOpacity: false,
      beginScale: 0.94,
      beginOffset: const Offset(0, 0.015),
      scaleCurve: Curves.easeOutCubic,
      child: child,
    ),
  );
}
