/// Apple iOS 26 / Liquid Glass 设计基元（主要页面真改版式令 · 框架层）。
///
/// 提供全 App 统一使用的四大视觉底座：
/// 1. [AppleIconBadge] / [AppleIconTone]：圆角方形色底 + 白色圆润矢量图标，
///    用于设置项、功能入口、卡片头标（替代所有装饰性 emoji）。
/// 2. [AppleGroupedSection] / [AppleGroupedRow]：Apple 分组列表容器，
///    组内统一大圆角底 + 细分割线（带左侧图标缩进）+ 双层柔和阴影。
/// 3. [ApplePageBackground] / [appleCardShadows]：微 tinted 纵深背景 + 双层浮起阴影，
///    让白色/高亮卡片在浅色与深色模式下都明显「浮」于底面之上。
/// 4. [AppleGlassAppBar] / [ShellChromeScope]：真毛玻璃固定顶栏（含大标题滚收过渡）
///    与内容顶距作用域，让页面滚过顶栏和底栏时呈现真实的磨砂模糊透出。
///
/// 性能护栏：`BackdropFilter` 仅存在于固定壳层 [AppleGlassAppBar]，
/// 滚动列表组件 [AppleGroupedSection] 零 `BackdropFilter`。
library;

import 'dart:ui' as ui show Gradient;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:love_space/core/theme/glass_luminance.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/liquid_glass_shader.dart';
import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/core/ui/pressable_scale.dart';
import 'glass_form.dart';

/// 双层柔和卡片阴影（近处清晰托底 + 远处环境浮起感）。
List<BoxShadow> appleCardShadows(bool dark, {bool elevated = false}) {
  if (dark) {
    return <BoxShadow>[
      BoxShadow(
        color: Colors.black.withValues(alpha: elevated ? 0.36 : 0.26),
        blurRadius: elevated ? 6 : 3,
        offset: const Offset(0, 1),
      ),
      BoxShadow(
        color: Colors.black.withValues(alpha: elevated ? 0.46 : 0.34),
        blurRadius: elevated ? 28 : 20,
        spreadRadius: -4,
        offset: Offset(0, elevated ? 10 : 7),
      ),
    ];
  }
  return <BoxShadow>[
    BoxShadow(
      color: Colors.black.withValues(alpha: elevated ? 0.06 : 0.04),
      blurRadius: elevated ? 6 : 3,
      offset: const Offset(0, 1),
    ),
    BoxShadow(
      color: Colors.black.withValues(alpha: elevated ? 0.11 : 0.075),
      blurRadius: elevated ? 26 : 18,
      spreadRadius: -4,
      offset: Offset(0, elevated ? 10 : 7),
    ),
  ];
}

/// 微 tinted 纵深页底色（随当前 ThemeData / ColorScheme 派生，浅深自适应）。
Color appleCanvasColor(ThemeData theme) {
  final cs = theme.colorScheme;
  final dark = theme.brightness == Brightness.dark;
  if (dark) {
    return Color.alphaBlend(
      cs.primary.withValues(alpha: 0.03),
      cs.surface,
    );
  }
  return Color.alphaBlend(
    cs.primary.withValues(alpha: 0.035),
    cs.surfaceContainerLow,
  );
}

/// 纵深流彩页底容器：多点柔和径向光晕（浅色蜜桃暖光 + 晴空主题光 + 淡紫/薄荷柔晕），
/// 让前景的透明液态玻璃顶栏、卡片与 Dock 都能清晰透出柔和流动的色彩光影。
class ApplePageBackground extends StatelessWidget {
  const ApplePageBackground({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final reduced =
        GlassThemeExtension.of(context).effectiveReduceTransparency(context);
    final base = appleCanvasColor(theme);
    final topWash = Color.alphaBlend(
      cs.primary.withValues(alpha: dark ? 0.22 : 0.16),
      base,
    );
    final midWash = Color.alphaBlend(
      cs.secondary.withValues(alpha: dark ? 0.10 : 0.10),
      base,
    );
    final bottomWash = Color.alphaBlend(
      cs.tertiary.withValues(alpha: dark ? 0.08 : 0.10),
      base,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          stops: const <double>[0.0, 0.45, 1.0],
          colors: <Color>[topWash, midWash, bottomWash],
        ),
      ),
      child: reduced
          ? child
          : CustomPaint(
              painter: _AmbientOrbsPainter(dark: dark, cs: cs),
              child: child,
            ),
    );
  }
}

class _AmbientOrbsPainter extends CustomPainter {
  const _AmbientOrbsPainter({required this.dark, required this.cs});

  final bool dark;
  final ColorScheme cs;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    void drawOrb(Offset center, double radius, Color color) {
      final paint = Paint()
        ..shader = ui.Gradient.radial(
          center,
          radius,
          <Color>[color, color.withValues(alpha: 0.0)],
          const <double>[0.0, 1.0],
        );
      canvas.drawCircle(center, radius, paint);
    }

    final w = size.width;
    final h = size.height;
    if (dark) {
      drawOrb(Offset(w * 0.15, h * 0.10), w * 0.65,
          const Color(0xFF9C4D72).withValues(alpha: 0.26));
      drawOrb(Offset(w * 0.88, h * 0.22), w * 0.68,
          cs.primary.withValues(alpha: 0.28));
      drawOrb(Offset(w * 0.20, h * 0.62), w * 0.62,
          const Color(0xFF5D4EA6).withValues(alpha: 0.22));
      drawOrb(Offset(w * 0.85, h * 0.84), w * 0.65,
          const Color(0xFF287C86).withValues(alpha: 0.22));
    } else {
      // 浅色流光：柔和蜜桃暖光 + 冰蓝主题光 + 柔紫 + 清薄荷，通透高雅不抢正文
      drawOrb(Offset(w * 0.12, h * 0.09), w * 0.68,
          const Color(0xFFFFBFA8).withValues(alpha: 0.42));
      drawOrb(Offset(w * 0.88, h * 0.18), w * 0.72,
          Color.alphaBlend(cs.primary.withValues(alpha: 0.35), const Color(0xFF8CC8FF))
              .withValues(alpha: 0.40));
      drawOrb(Offset(w * 0.18, h * 0.58), w * 0.66,
          const Color(0xFFC9B8FF).withValues(alpha: 0.34));
      drawOrb(Offset(w * 0.86, h * 0.82), w * 0.70,
          const Color(0xFF8EE2DC).withValues(alpha: 0.36));
    }
  }

  @override
  bool shouldRepaint(_AmbientOrbsPainter oldDelegate) =>
      oldDelegate.dark != dark || oldDelegate.cs != cs;
}

/// 图标语义色系（Apple HIG 系统色族，浅深模式高对比度、低刺眼）。
enum AppleIconTone {
  rose,
  coral,
  amber,
  emerald,
  teal,
  sky,
  blue,
  indigo,
  purple,
  pink,
  slate,
}

extension AppleIconToneColor on AppleIconTone {
  Color resolve(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    return switch (this) {
      AppleIconTone.rose => dark ? const Color(0xFFE56B84) : const Color(0xFFE04868),
      AppleIconTone.coral => dark ? const Color(0xFFEA7C64) : const Color(0xFFE66248),
      AppleIconTone.amber => dark ? const Color(0xFFE8A446) : const Color(0xFFEA9322),
      AppleIconTone.emerald => dark ? const Color(0xFF4BB879) : const Color(0xFF2EA962),
      AppleIconTone.teal => dark ? const Color(0xFF44B3B0) : const Color(0xFF229A97),
      AppleIconTone.sky => dark ? const Color(0xFF55A9EA) : const Color(0xFF2B8FE0),
      AppleIconTone.blue => dark ? const Color(0xFF5B8FF2) : const Color(0xFF3470E4),
      AppleIconTone.indigo => dark ? const Color(0xFF7C7AE8) : const Color(0xFF5B58D6),
      AppleIconTone.purple => dark ? const Color(0xFFA778E5) : const Color(0xFF8C54D0),
      AppleIconTone.pink => dark ? const Color(0xFFE472A8) : const Color(0xFFD95393),
      AppleIconTone.slate => dark ? const Color(0xFF7B8494) : const Color(0xFF646E7D),
    };
  }
}

/// Apple 风格圆角方形图标徽章（色底 + 柔渐变 + 白色圆润矢量图标）。
class AppleIconBadge extends StatelessWidget {
  const AppleIconBadge({
    super.key,
    required this.icon,
    this.tone = AppleIconTone.blue,
    this.color,
    this.size = 32,
    this.iconSize,
  });

  final IconData icon;
  final AppleIconTone tone;

  /// 可选覆盖色（例如直接使用 `Theme.of(context).colorScheme.primary`）。
  final Color? color;
  final double size;
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final base = color ?? tone.resolve(brightness);
    final radius = size * 0.27;
    final resolvedIconSize = iconSize ?? size * 0.56;
    final lighter = Color.lerp(base, Colors.white, 0.16) ?? base;

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[lighter, base],
        ),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: base.withValues(alpha: brightness == Brightness.dark ? 0.30 : 0.24),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      alignment: Alignment.center,
      child: Icon(
        icon,
        size: resolvedIconSize,
        color: Colors.white,
      ),
    );
  }
}

/// Apple 分组列表容器：组标题 + 统一大圆角卡片 + 细分割线 + 双层浮起阴影。
///
/// 严格零 `BackdropFilter`（滚动列表安全）。
class AppleGroupedSection extends StatelessWidget {
  const AppleGroupedSection({
    super.key,
    this.title,
    this.footer,
    required this.children,
    this.dividerIndent = 60,
    this.margin = EdgeInsets.zero,
    this.radius = AppRadius.large,
    this.tier = GlassTier.regular,
  });

  final String? title;
  final String? footer;
  final List<Widget> children;
  final double dividerIndent;
  final EdgeInsetsGeometry margin;
  final double radius;
  final GlassTier tier;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final spec = GlassTierSpec.of(tier);
    final surface = reduceTransparency
        ? glass.fallbackColor(cs, tier)
        : glass.materialFillColor(cs, tier);
    final border = dark
        ? Colors.white.withValues(alpha: spec.refractionRimDarkAlpha)
        : cs.outlineVariant.withValues(alpha: 0.42 + spec.materialTintStrength);
    final dividerColor = cs.outlineVariant.withValues(alpha: dark ? 0.35 : 0.45);

    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      rows.add(children[i]);
      if (i != children.length - 1) {
        rows.add(
          Divider(
            height: 0.6,
            thickness: 0.6,
            indent: dividerIndent,
            endIndent: Spacing.lg,
            color: dividerColor,
          ),
        );
      }
    }

    return Padding(
      padding: margin,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (title != null && title!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(
                left: Spacing.lg,
                right: Spacing.lg,
                bottom: Spacing.sm,
              ),
              child: Text(
                title!,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: cs.outline,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.3,
                ),
              ),
            ),
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(radius),
              boxShadow: glass.glassShadows(tier),
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radius),
              gradient: reduceTransparency
                  ? null
                  : glass.topSpecularSheen(tier, isLiquid: false),
            ),
            child: CustomPaint(
              foregroundPainter: LiquidGlassRimPainter(
                borderRadius: BorderRadius.circular(radius),
                gradient: reduceTransparency
                    ? null
                    : glass.rimRefractionGradient(cs, tier, isLiquid: false),
                solidColor: reduceTransparency ? border : null,
                contrastAlpha: dark
                    ? GlassStrokeTokens.outerContrastDarkAlpha
                    : GlassStrokeTokens.outerContrastLightAlpha,
                strokeWidth: GlassStrokeTokens.cardRimWidth,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(
                  radius - GlassStrokeTokens.borderWidth,
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: rows,
                  ),
                ),
              ),
            ),
          ),
          if (footer != null && footer!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(
                left: Spacing.lg,
                right: Spacing.lg,
                top: Spacing.xs + 2,
              ),
              child: Text(
                footer!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.outline,
                  height: 1.4,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Apple 分组列表标准行：左图标徽章 + 标题/副标题 + 右侧值/箭头。
class AppleGroupedRow extends StatelessWidget {
  const AppleGroupedRow({
    super.key,
    this.leading,
    this.icon,
    this.tone = AppleIconTone.blue,
    this.iconColor,
    required this.title,
    this.subtitle,
    this.trailingText,
    this.trailing,
    this.showChevron = true,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(
      horizontal: Spacing.lg,
      vertical: Spacing.md,
    ),
  });

  final Widget? leading;
  final IconData? icon;
  final AppleIconTone tone;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final String? trailingText;
  final Widget? trailing;
  final bool showChevron;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final leadingWidget = leading ??
        (icon != null
            ? AppleIconBadge(icon: icon!, tone: tone, color: iconColor)
            : null);

    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: padding,
        child: Row(
          children: <Widget>[
            if (leadingWidget != null) ...<Widget>[
              leadingWidget,
              const SizedBox(width: Spacing.md),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: cs.onSurface,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.outline,
                        height: 1.3,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailingText != null && trailingText!.isNotEmpty) ...<Widget>[
              const SizedBox(width: Spacing.sm),
              Flexible(
                flex: 0,
                child: Text(
                  trailingText!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.outline,
                  ),
                ),
              ),
            ],
            if (trailing != null) ...<Widget>[
              const SizedBox(width: Spacing.sm),
              trailing!,
            ],
            if (showChevron && onTap != null) ...<Widget>[
              const SizedBox(width: Spacing.xs),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: cs.outline.withValues(alpha: 0.72),
              ),
            ],
          ],
        ),
      ),
    );

    if (onTap == null) return content;
    return InkWell(onTap: onTap, child: content);
  }
}

/// 壳层顶距作用域：让五主 Tab 在嵌入 [ShellPage]（`extendBodyBehindAppBar: true`）
/// 时自动预留顶栏高度，独立在 widget 测试里渲染时默认回退 0。
class ShellChromeScope extends InheritedWidget {
  const ShellChromeScope({
    super.key,
    required this.topInset,
    required super.child,
  });

  final double topInset;

  static double topInsetOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ShellChromeScope>()?.topInset ??
      0;

  @override
  bool updateShouldNotify(ShellChromeScope oldWidget) =>
      oldWidget.topInset != topInset;
}

/// 固定真毛玻璃顶栏（仅用于主壳层与聊天页固定顶栏）。
///
/// 随 [collapseProgress]（0.0 = 页顶大标题展开；1.0 = 滚下收起）平滑淡入
/// 紧凑顶栏标题，并加深底部细高光线。
class AppleGlassAppBar extends StatelessWidget implements PreferredSizeWidget {
  const AppleGlassAppBar({
    super.key,
    this.collapsedTitle,
    this.collapseProgress = 0.0,
    this.collapseListenable,
    this.leading,
    this.actions = const <Widget>[],
    this.toolbarHeight = kToolbarHeight,
    this.sigma,
    this.title,
    this.forceDark = false,
    this.scrimColor,
  });

  final String? collapsedTitle;
  final double collapseProgress;
  final ValueListenable<double>? collapseListenable;
  final Widget? leading;
  final List<Widget> actions;
  final double toolbarHeight;
  final double? sigma;

  /// 顶栏统一化（2026-12-13）：自定义标题 Widget，**常显**、不受
  /// [collapseProgress] 透明度驱动——供二级页放副标题/计数等复合标题
  /// （如「照片地图 · 12 张」「一起看」+ 对方状态行）。与 [collapsedTitle]
  /// 同时给出时以本项为准。
  final Widget? title;

  /// 黑底沉浸页（视频/图片/音乐播放器）强制走深色玻璃档：玻璃扩展与
  /// ColorScheme 一并切到 dark，标题与图标取 onSurface（深色下即白），
  /// 状态栏图标转浅色。默认 false（跟随主题，壳层与常规二级页零变化）。
  ///
  /// 玻璃 α 仍取 [GlassRoleSpec] 常量（不从 fromSeed 派生），仅表面色取
  /// dark scheme——不违反 web_chrome.dart 的玻璃 α 显式取值纪律。
  final bool forceDark;

  /// 顶部状态栏柔光遮罩的底色。常规页默认取 [appleCanvasColor]；黑底沉浸页
  /// 传 `Colors.black`，避免浅色画布渐变压在纯黑背景上发灰。
  final Color? scrimColor;

  @override
  Size get preferredSize => Size.fromHeight(toolbarHeight);

  @override
  Widget build(BuildContext context) {
    final listenable = collapseListenable;
    if (listenable == null) {
      return _buildBar(context, collapseProgress);
    }
    return ValueListenableBuilder<double>(
      valueListenable: listenable,
      builder: (context, progress, _) => _buildBar(context, progress),
    );
  }

  Widget _buildBar(BuildContext context, double progress) {
    final baseTheme = Theme.of(context);
    final baseCs = baseTheme.colorScheme;
    // 顶栏统一化：forceDark 时玻璃与配色一并切深色档（沉浸页在浅色主题下
    // 也要深色玻璃，否则纯黑背景上玻璃发灰、图标看不清）。
    final cs = forceDark
        ? ColorScheme.dark(primary: baseCs.primary)
        : baseCs;
    final dark = forceDark || baseTheme.brightness == Brightness.dark;
    final inherited = GlassThemeExtension.of(context);
    final glass = forceDark
        ? GlassThemeExtension.fromBrightness(
            Brightness.dark,
            reduceTransparency: inherited.reduceTransparency,
            reduceMotion: inherited.reduceMotion,
            autoContrast: inherited.autoContrast,
          )
        : inherited;
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final reduceMotion = glass.effectiveReduceMotion(context);
    final t = progress.clamp(0.0, 1.0);
    final topPad = MediaQuery.paddingOf(context).top;

    // 悬浮厚晶透液态玻璃顶栏（使用独立的顶栏材质，给滚动文字留出对比度）。
    final bgColor = glass.roleFillColor(
      context,
      cs,
      GlassRole.chromeTop,
      scrollProgress: t,
    );
    final surfaceGrad = glass.roleSurfaceGradient(
      context,
      cs,
      GlassRole.chromeTop,
      scrollProgress: t,
    );
    final useBackdrop = glass.shouldUseBackdrop(context, GlassRole.chromeTop);
    final animDuration = reduceMotion ? Duration.zero : Motion.fast;
    final pillBr = BorderRadius.circular(999);

    Widget wrapGlassCapsule(
      Widget child, {
      EdgeInsetsGeometry? pad,
      double alphaScale = 1.0,
    }) {
      LinearGradient scaleGrad(LinearGradient g) => alphaScale >= 0.999
          ? g
          : LinearGradient(
              begin: g.begin,
              end: g.end,
              stops: g.stops,
              colors: [
                for (final c in g.colors)
                  c.withValues(alpha: c.a * alphaScale),
              ],
            );
      final padded = pad == null ? child : Padding(padding: pad, child: child);
      final scaledSurfaceGrad =
          surfaceGrad == null ? null : scaleGrad(surfaceGrad);
      final surface = Container(
        decoration: BoxDecoration(
          color: scaledSurfaceGrad == null
              ? bgColor.withValues(alpha: bgColor.a * alphaScale)
              : null,
          gradient: scaledSurfaceGrad,
          borderRadius: pillBr,
        ),
        foregroundDecoration: reduceTransparency
            ? null
            : BoxDecoration(
                borderRadius: pillBr,
                gradient: scaleGrad(
                  glass.topSpecularSheen(GlassTier.thin, isLiquid: true),
                ),
              ),
        child: CustomPaint(
          foregroundPainter: LiquidGlassRimPainter(
            borderRadius: pillBr,
            gradient: reduceTransparency
                ? null
                : scaleGrad(glass.roleRimGradient(cs, GlassRole.chromeTop)),
            solidColor: reduceTransparency
                ? glass.borderColor(cs).withValues(
                      alpha: glass.borderColor(cs).a * alphaScale,
                    )
                : null,
            contrastAlpha: (dark
                    ? GlassStrokeTokens.outerContrastDarkAlpha
                    : GlassStrokeTokens.outerContrastLightAlpha) *
                alphaScale,
            strokeWidth: GlassStrokeTokens.liquidRimWidth,
          ),
          child: useBackdrop
              ? GlassBackdropScope(sampled: true, child: padded)
              : padded,
        ),
      );
      return Container(
        decoration: BoxDecoration(
          borderRadius: pillBr,
          boxShadow: reduceTransparency
              ? null
              : <BoxShadow>[
                  BoxShadow(
                    blurStyle: BlurStyle.outer,
                    color: Colors.black.withValues(
                      alpha: (dark ? 0.28 : 0.06) * alphaScale,
                    ),
                    blurRadius: 4,
                    offset: const Offset(0, 1.5),
                  ),
                  BoxShadow(
                    blurStyle: BlurStyle.outer,
                    color: Colors.black.withValues(
                      alpha: (dark ? 0.36 : 0.10) * alphaScale,
                    ),
                    blurRadius: 18,
                    spreadRadius: -3,
                    offset: const Offset(0, 6),
                  ),
                ],
        ),
        child: ClipRRect(
          borderRadius: pillBr,
          child: useBackdrop
              ? LiquidGlassBackdrop(
                  role: GlassRole.chromeTop,
                  radius: 999.0,
                  sigmaOverride: sigma,
                  glass: glass,
                  lockTone: forceDark,
                  child: surface,
                )
              : surface,
        ),
      );
    }

    Widget buildTitle(BuildContext titleCtx) {
      final overDark = glass.adaptiveIsOverDark(titleCtx, forceDark: forceDark);
      final textShadows = glass.adaptiveGlassTextShadows(
        titleCtx,
        darkOverride: overDark,
      );
      final targetColor = glass.adaptiveGlassForeground(
        cs,
        darkOverride: overDark,
      );
      final colorDuration = reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 180);
      if (title != null) {
        // 自定义标题：常显（不受 collapseProgress 透明度驱动），按背后亮度自动切换前景色。
        return Align(
          alignment: Alignment.centerLeft,
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.15,
            child: TweenAnimationBuilder<Color?>(
              tween: ColorTween(end: targetColor),
              duration: colorDuration,
              curve: Curves.easeOutCubic,
              builder: (context, animatedColor, child) => DefaultTextStyle.merge(
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: animatedColor ?? targetColor,
                  shadows: textShadows,
                ),
                child: child!,
              ),
              child: title!,
            ),
          ),
        );
      }
      if (collapsedTitle == null) return const SizedBox.shrink();
      return AnimatedOpacity(
        duration: animDuration,
        opacity: t,
        child: AnimatedSlide(
          duration: animDuration,
          curve: Motion.springCurve,
          offset: Offset(0, (1 - t) * 0.25),
          child: TweenAnimationBuilder<Color?>(
            tween: ColorTween(end: targetColor),
            duration: colorDuration,
            curve: Curves.easeOutCubic,
            builder: (context, animatedColor, _) => Text(
              collapsedTitle!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: baseTheme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: -0.2,
                color: animatedColor ?? targetColor,
                shadows: textShadows,
              ),
            ),
          ),
        ),
      );
    }

    final Widget titleWidget = Builder(builder: buildTitle);

    // 主壳五页（actions 非空且无 leading）：右侧用液态透明玻璃胶囊包裹四个按钮；
    // 左侧标题随滚动在独立液态玻璃小胶囊内平滑浮现（彻底避免标题文字与下方滚动照片/图标撞车），
    // 页面顶部（t==0）时左侧完全清透留白。
    final safe = MediaQuery.paddingOf(context);
    final compact = MediaQuery.sizeOf(context).width - safe.horizontal < 360;
    final bool actionsCapsuleOnly = actions.isNotEmpty && leading == null;
    final Widget leftScrolledTitle;
    if (actionsCapsuleOnly && title == null && collapsedTitle != null) {
      // 不在 wrapGlassCapsule 外层包 AnimatedOpacity（防 Impeller OpacityLayer 破坏
      // LiquidGlassBackdrop 取样），改由 alphaScale 与内侧文字透明度驱动浮现。
      leftScrolledTitle = Align(
        alignment: Alignment.centerLeft,
        child: IgnorePointer(
          ignoring: t < 0.08,
          child: AnimatedSlide(
            duration: animDuration,
            curve: Motion.springCurve,
            offset: Offset(0, (1 - t) * 0.22),
            child: t <= 0.06
                ? const SizedBox.shrink()
                : wrapGlassCapsule(
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Center(
                        widthFactor: 1.0,
                        child: Builder(
                          builder: (pillCtx) {
                            final pillDark = glass.adaptiveIsOverDark(
                              pillCtx,
                              forceDark: forceDark,
                            );
                            final pillColor = glass.adaptiveGlassForeground(
                              cs,
                              darkOverride: pillDark,
                            );
                            final pillShadows = glass.adaptiveGlassTextShadows(
                              pillCtx,
                              darkOverride: pillDark,
                            );
                            return AnimatedOpacity(
                              duration: animDuration,
                              opacity: t,
                              child: Text(
                                collapsedTitle!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: baseTheme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.2,
                                  color: pillColor,
                                  shadows: pillShadows,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                    pad: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
                    alphaScale: t,
                  ),
          ),
        ),
      );
    } else {
      leftScrolledTitle = GlassAdaptiveToneProbe(
        defaultDark: dark,
        disabled: forceDark || reduceTransparency || !glass.autoContrast,
        child: titleWidget,
      );
    }
    final Widget barBody = actionsCapsuleOnly
        ? Padding(
            padding: EdgeInsets.fromLTRB(safe.left + 12, topPad + 2, safe.right + 10, 2),
            child: Row(
              children: <Widget>[
                Expanded(child: leftScrolledTitle),
                const SizedBox(width: 8),
                wrapGlassCapsule(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: actions,
                  ),
                  pad: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                ),
              ],
            ),
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(safe.left + 10, topPad + 2, safe.right + 10, 2),
            child: wrapGlassCapsule(
              Row(
                children: <Widget>[
                  if (leading != null)
                    Padding(
                      padding: EdgeInsets.only(right: compact ? 4 : 10),
                      child: leading!,
                    )
                  else
                    const SizedBox(width: Spacing.md),
                  Expanded(child: titleWidget),
                  if (actions.isNotEmpty) SizedBox(width: compact ? 4 : 8),
                  ...actions,
                ],
              ),
              pad: const EdgeInsets.symmetric(horizontal: 4),
            ),
          );

    final overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
      statusBarBrightness: dark ? Brightness.dark : Brightness.light,
    );

    final canvasBg = scrimColor ?? appleCanvasColor(baseTheme);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: SizedBox(
        height: topPad + toolbarHeight,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            // 顶部状态栏柔光渐变遮罩：仅护住状态栏时钟/信号区域（topPad + 6），绝不盖住工具栏透明玻璃，
            // 保证液态玻璃真实折射与 GlassBackdropSampler 背景亮度读数一致。
            IgnorePointer(
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  height: topPad + 8,
                  width: double.infinity,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const <double>[0.0, 0.75, 1.0],
                        colors: <Color>[
                          canvasBg.withValues(alpha: dark ? 0.96 : 0.98),
                          canvasBg.withValues(alpha: dark ? 0.80 : 0.84),
                          canvasBg.withValues(alpha: 0.0),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            barBody,
          ],
        ),
      ),
    );
  }
}

/// 统一底部弹层容器（Thick Material 静态实体：零动态实时模糊，保留顶缘高光与描边，抓手 + 标题 + 关闭圆钮）。
class AppleSheetContainer extends StatelessWidget {
  const AppleSheetContainer({
    super.key,
    required this.child,
    this.title,
    this.subtitle,
    this.icon,
    this.iconTone = AppleIconTone.blue,
    this.onClose,
    this.showHandle = true,
    this.handleKey,
    this.padding = const EdgeInsets.fromLTRB(20, 0, 20, 16),
    this.maxHeightFactor,
  });

  final Widget child;
  final String? title;
  final String? subtitle;
  final IconData? icon;
  final AppleIconTone iconTone;
  final VoidCallback? onClose;
  final bool showHandle;
  final Key? handleKey;
  final EdgeInsetsGeometry padding;
  final double? maxHeightFactor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final surface = reduceTransparency
        ? (dark ? cs.surfaceContainerHigh : cs.surface)
        : Color.alphaBlend(
            cs.primary.withValues(alpha: dark ? 0.04 : 0.025),
            (dark ? cs.surfaceContainerHigh : Colors.white),
          ).withValues(alpha: dark ? 0.88 : 0.86);
    final rim = dark
        ? Colors.white.withValues(alpha: 0.36)
        : Colors.white.withValues(alpha: 0.84);
    final handleColor = dark
        ? Colors.white.withValues(alpha: 0.40)
        : cs.onSurface.withValues(alpha: 0.26);

    final media = MediaQuery.of(context);
    final compactHeader = media.size.height - media.viewInsets.bottom < 300;
    Widget body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (showHandle)
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 10),
            child: Center(
              child: Container(
                key: handleKey,
                width: 38,
                height: 4.5,
                decoration: BoxDecoration(
                  color: handleColor,
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
          )
        else
          const SizedBox(height: 14),
        if (title != null && title!.isNotEmpty) ...<Widget>[
          Row(
            children: <Widget>[
              if (icon != null) ...<Widget>[
                AppleIconBadge(icon: icon!, tone: iconTone, size: 34),
                const SizedBox(width: Spacing.md),
              ],
              Expanded(
                child: Builder(
                  builder: (headerCtx) {
                    final liveHeader =
                        LiquidGlassShader.isReady && !reduceTransparency;
                    final overDark = liveHeader
                        ? glass.adaptiveIsOverDark(headerCtx)
                        : dark;
                    final titleColor = liveHeader
                        ? glass.adaptiveGlassForeground(
                            cs,
                            darkOverride: overDark,
                          )
                        : cs.onSurface;
                    final subColor = liveHeader
                        ? glass.adaptiveGlassForeground(
                            cs,
                            emphasis: false,
                            darkOverride: overDark,
                          )
                        : cs.onSurfaceVariant;
                    final headerShadows = liveHeader
                        ? glass.adaptiveGlassTextShadows(
                            headerCtx,
                            darkOverride: overDark,
                          )
                        : null;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          title!,
                          maxLines: compactHeader ? 1 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: titleColor,
                            shadows: headerShadows,
                          ),
                        ),
                        if (!compactHeader &&
                            subtitle != null &&
                            subtitle!.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 2),
                          Text(
                            subtitle!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: subColor,
                              shadows: headerShadows,
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ),
              if (onClose != null) ...<Widget>[
                const SizedBox(width: Spacing.sm),
                AppleSheetCloseButton(onPressed: onClose!),
              ],
            ],
          ),
          const SizedBox(height: Spacing.md),
        ],
        Flexible(child: GlassForm(child: child)),
      ],
    );

    if (maxHeightFactor != null) {
      body = ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * maxHeightFactor!,
        ),
        child: body,
      );
    }

    const sheetBr = BorderRadius.vertical(top: Radius.circular(AppRadius.xl));
    final modalDepth = GlassModalDepthScope.depthOf(context);
    final liveMenuGlass = LiquidGlassShader.isReady && !reduceTransparency;
    // 真液态着色器就绪时统一采用与菜单完全一致的水晶液态玻璃材质（抽屉微提 0.12 / 嵌套 0.16 衬底，
    // 确保下方图文与底栏不穿透干扰表单输入）；单测环境回落原像素守卫 golden 0.00% diff。
    final sheetGrad = GlassBackdropScope.isSampledOf(context)
        ? null
        : (liveMenuGlass
            ? glass.menuGlassSurfaceGradient(
                cs,
                darkOverride: dark,
                alphaBoost: modalDepth > 0 ? 0.16 : 0.12,
              )
            : glass.roleSurfaceGradient(context, cs, GlassRole.sheet));
    final useBackdrop = glass.shouldUseBackdrop(context, GlassRole.sheet);
    final sheetBody = Container(
      decoration: BoxDecoration(
        color: sheetGrad == null ? surface : null,
        gradient: sheetGrad,
        borderRadius: sheetBr,
      ),
      foregroundDecoration: reduceTransparency
          ? null
          : BoxDecoration(
              borderRadius: sheetBr,
              gradient: glass.topSpecularSheen(
                liveMenuGlass ? GlassTier.thin : GlassTier.thick,
                isLiquid: liveMenuGlass,
              ),
            ),
      child: CustomPaint(
        foregroundPainter: LiquidGlassRimPainter(
          borderRadius: sheetBr,
          gradient: reduceTransparency
              ? null
              : glass.roleRimGradient(
                  cs,
                  liveMenuGlass ? GlassRole.chromeTop : GlassRole.sheet,
                ),
          solidColor: reduceTransparency ? rim : null,
          contrastAlpha: dark
              ? GlassStrokeTokens.outerContrastDarkAlpha
              : GlassStrokeTokens.outerContrastLightAlpha,
          strokeWidth: GlassStrokeTokens.liquidRimWidth,
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: Padding(
              padding: padding,
              child: body,
            ),
          ),
        ),
      ),
    );

    return Container(
      decoration: BoxDecoration(
        borderRadius: sheetBr,
        boxShadow: liveMenuGlass
            ? glass.menuGlassShadows(darkOverride: dark, reduced: false)
            : glass.glassShadows(GlassTier.thick, elevated: true),
      ),
      child: ClipRRect(
        borderRadius: sheetBr,
        child: !useBackdrop
            ? GlassModalDepthScope(depth: modalDepth + 1, child: sheetBody)
            : LiquidGlassBackdrop(
                role: GlassRole.sheet,
                radius: AppRadius.xl,
                glass: glass,
                opticsOverride: LiquidGlassOptics.menu,
                surfaceOverlayColor: Color.alphaBlend(
                  sheetGrad?.colors[1] ?? surface,
                  glassModalBarrier(theme.brightness),
                ),
                child: GlassBackdropScope(
                  sampled: true,
                  child: GlassModalDepthScope(
                    depth: modalDepth + 1,
                    child: sheetBody,
                  ),
                ),
              ),
      ),
    );
  }
}

/// 统一弹层右上角 34×34 圆形关闭按钮（外圈保留 44×44 触控热区）。
class AppleSheetCloseButton extends StatelessWidget {
  const AppleSheetCloseButton({
    super.key,
    required this.onPressed,
    this.tooltip = '关闭',
  });

  final VoidCallback onPressed;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final glass = GlassThemeExtension.of(context);
    final liveAdaptive =
        LiquidGlassShader.isReady && !glass.effectiveReduceTransparency(context);
    final dark = liveAdaptive
        ? glass.adaptiveIsOverDark(context)
        : theme.brightness == Brightness.dark;
    return Tooltip(
      message: tooltip,
      child: GlassTapScale(
        pressedScale: 0.90,
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: () {
              HapticFeedback.selectionClick();
              onPressed();
            },
            child: SizedBox(
              width: 36,
              height: 36,
              child: Center(
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: dark
                        ? Colors.white.withValues(alpha: 0.16)
                        : Colors.white.withValues(alpha: 0.58),
                    border: Border.all(
                      color: dark
                          ? Colors.white.withValues(alpha: 0.28)
                          : Colors.white.withValues(alpha: 0.78),
                      width: GlassStrokeTokens.cardRimWidth,
                    ),
                    boxShadow: <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(alpha: dark ? 0.24 : 0.06),
                        blurRadius: 6,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: liveAdaptive
                        ? glass.adaptiveGlassForeground(
                            cs,
                            emphasis: false,
                            darkOverride: dark,
                          )
                        : cs.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
