/// 液态玻璃形变悬浮菜单（参考「液态玻璃形变菜单实验台」+ Impeller 单 Pass `uRect` 着色器）。
///
/// 替代默认不透明扁平 Material `PopupMenuButton`：
/// · 从触发按钮精确锚点位置以欠阻尼弹簧（`easeOutBack`）自然涌出，无 `OpacityLayer` 包裹背景滤镜层；
/// · 内容项在形变后段（30%–100%）柔顺显现，避免形变中文字被挤压；
/// · 单 Pass 真液态玻璃折射（`LiquidGlassOptics.menu`）+ 7 色谱色散 + 菲涅尔高光描边；
/// · 支持深色沉浸页 `forceDark: true`、危险操作红字标示、选中勾标、外部点击与系统返回键关闭；
/// · 自动遵守「降低透明度」与「减弱动效」系统/应用内开关。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/liquid_glass_shader.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/liquid_glass.dart';

/// 菜单条目基类（选项或分隔线）。
sealed class LiquidGlassMenuEntry<T> {
  const LiquidGlassMenuEntry();
}

/// 单个可点击菜单选项。
final class LiquidGlassMenuItem<T> extends LiquidGlassMenuEntry<T> {
  const LiquidGlassMenuItem({
    required this.value,
    required this.label,
    this.icon,
    this.destructive = false,
    this.selected = false,
    this.enabled = true,
  });

  final T value;
  final String label;
  final IconData? icon;
  final bool destructive;
  final bool selected;
  final bool enabled;
}

/// 菜单分组细分隔线。
final class LiquidGlassMenuDivider<T> extends LiquidGlassMenuEntry<T> {
  const LiquidGlassMenuDivider();
}

/// 在 [anchorRect] 附近弹出液态玻璃形变菜单，选中后返回对应值，取消返回 null。
Future<T?> showLiquidGlassMenu<T>({
  required BuildContext context,
  required Rect anchorRect,
  required List<LiquidGlassMenuEntry<T>> items,
  T? initialValue,
  bool forceDark = false,
}) {
  final glass = GlassThemeExtension.of(context);
  final reduceMotion = glass.effectiveReduceMotion(context);
  return Navigator.of(context, rootNavigator: false).push<T>(
    _LiquidGlassMenuRoute<T>(
      anchorRect: anchorRect,
      items: items,
      initialValue: initialValue,
      forceDark: forceDark,
      reduceMotion: reduceMotion,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    ),
  );
}

/// 可直接替代 `PopupMenuButton<T>` 的液态玻璃菜单按钮。
class LiquidGlassPopupMenuButton<T> extends StatefulWidget {
  const LiquidGlassPopupMenuButton({
    super.key,
    required this.itemBuilder,
    required this.onSelected,
    this.initialValue,
    this.tooltip,
    this.icon,
    this.child,
    this.padding = const EdgeInsets.all(8.0),
    this.iconSize,
    this.constraints,
    this.forceDark = false,
    this.enabled = true,
  });

  final List<LiquidGlassMenuEntry<T>> Function(BuildContext context) itemBuilder;
  final ValueChanged<T> onSelected;
  final T? initialValue;
  final String? tooltip;
  final Widget? icon;
  final Widget? child;
  final EdgeInsetsGeometry padding;
  final double? iconSize;
  final BoxConstraints? constraints;
  final bool forceDark;
  final bool enabled;

  @override
  State<LiquidGlassPopupMenuButton<T>> createState() =>
      _LiquidGlassPopupMenuButtonState<T>();
}

class _LiquidGlassPopupMenuButtonState<T>
    extends State<LiquidGlassPopupMenuButton<T>> {
  bool _opening = false;

  Future<void> _openMenu() async {
    if (!widget.enabled || _opening || !mounted) return;
    final items = widget.itemBuilder(context);
    if (items.isEmpty) return;
    final ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return;
    final origin = ro.localToGlobal(Offset.zero);
    final anchorRect = origin & ro.size;

    _opening = true;
    HapticFeedback.selectionClick();
    try {
      final result = await showLiquidGlassMenu<T>(
        context: context,
        anchorRect: anchorRect,
        items: items,
        initialValue: widget.initialValue,
        forceDark: widget.forceDark,
      );
      if (mounted && result != null) {
        widget.onSelected(result);
      }
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final Widget trigger;
    if (widget.child != null) {
      trigger = InkWell(
        onTap: widget.enabled ? _openMenu : null,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: widget.child,
      );
    } else {
      trigger = IconButton(
        onPressed: widget.enabled ? _openMenu : null,
        icon: widget.icon ?? const Icon(Icons.more_horiz_rounded),
        iconSize: widget.iconSize,
        padding: widget.padding,
        constraints: widget.constraints,
        tooltip: widget.tooltip,
      );
    }

    if (widget.child != null && (widget.tooltip ?? '').isNotEmpty) {
      return Tooltip(message: widget.tooltip!, child: trigger);
    }
    return trigger;
  }
}

class _LiquidGlassMenuRoute<T> extends PopupRoute<T> {
  _LiquidGlassMenuRoute({
    required this.anchorRect,
    required this.items,
    required this.initialValue,
    required this.forceDark,
    required this.reduceMotion,
    required this.barrierLabel,
  });

  final Rect anchorRect;
  final List<LiquidGlassMenuEntry<T>> items;
  final T? initialValue;
  final bool forceDark;
  final bool reduceMotion;

  @override
  final String barrierLabel;

  @override
  Color? get barrierColor => Colors.transparent;

  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration =>
      reduceMotion ? Duration.zero : const Duration(milliseconds: 280);

  @override
  Duration get reverseTransitionDuration =>
      reduceMotion ? Duration.zero : const Duration(milliseconds: 180);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final mq = MediaQuery.of(context);
    final screen = mq.size;
    final safe = mq.padding;
    final alignRight = anchorRect.center.dx >= screen.width * 0.5;
    final openBelow =
        anchorRect.bottom + 180.0 <= screen.height - safe.bottom - 12.0 ||
            anchorRect.top < screen.height * 0.38;
    final morphAlignment = Alignment(
      alignRight ? 0.85 : -0.85,
      openBelow ? -0.92 : 0.92,
    );

    final panel = _LiquidGlassMenuPanel<T>(
      items: items,
      initialValue: initialValue,
      forceDark: forceDark,
      animation: animation,
      reduceMotion: reduceMotion,
      onPick: (value) {
        HapticFeedback.selectionClick();
        Navigator.of(context).pop(value);
      },
    );

    final Widget animatedPanel;
    if (reduceMotion) {
      animatedPanel = panel;
    } else {
      final scaleAnim = animation.drive(
        Tween<double>(begin: 0.68, end: 1.0).chain(
          CurveTween(curve: Curves.easeOutBack),
        ),
      );
      animatedPanel = ScaleTransition(
        alignment: morphAlignment,
        scale: scaleAnim,
        child: panel,
      );
    }

    return CustomSingleChildLayout(
      delegate: _LiquidGlassMenuLayoutDelegate(
        anchorRect: anchorRect,
        safePadding: safe,
      ),
      child: animatedPanel,
    );
  }
}

class _LiquidGlassMenuLayoutDelegate extends SingleChildLayoutDelegate {
  const _LiquidGlassMenuLayoutDelegate({
    required this.anchorRect,
    required this.safePadding,
  });

  final Rect anchorRect;
  final EdgeInsets safePadding;
  static const double _margin = 12.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxW = math.min(
      252.0,
      math.max(156.0, constraints.maxWidth - safePadding.horizontal - _margin * 2),
    );
    final maxH = math.max(
      120.0,
      constraints.maxHeight - safePadding.vertical - _margin * 2,
    );
    return BoxConstraints(
      minWidth: math.min(148.0, maxW),
      maxWidth: maxW,
      maxHeight: maxH,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = safePadding.left + _margin;
    final maxX = math.max(minX, size.width - safePadding.right - _margin - childSize.width);
    final preferRight = anchorRect.center.dx >= size.width * 0.5;
    final rawX = preferRight
        ? (anchorRect.right - childSize.width)
        : anchorRect.left;
    final x = rawX.clamp(minX, maxX);

    final minY = safePadding.top + _margin;
    final maxY = math.max(minY, size.height - safePadding.bottom - _margin - childSize.height);
    final belowY = anchorRect.bottom + 6.0;
    final aboveY = anchorRect.top - childSize.height - 6.0;
    final fitsBelow = belowY + childSize.height <= size.height - safePadding.bottom - _margin;
    final rawY = fitsBelow ? belowY : (aboveY >= minY ? aboveY : belowY);
    final y = rawY.clamp(minY, maxY);

    return Offset(x, y);
  }

  @override
  bool shouldRelayout(covariant _LiquidGlassMenuLayoutDelegate oldDelegate) =>
      anchorRect != oldDelegate.anchorRect ||
      safePadding != oldDelegate.safePadding;
}

class _LiquidGlassMenuPanel<T> extends StatelessWidget {
  const _LiquidGlassMenuPanel({
    required this.items,
    required this.initialValue,
    required this.forceDark,
    required this.animation,
    required this.reduceMotion,
    required this.onPick,
  });

  final List<LiquidGlassMenuEntry<T>> items;
  final T? initialValue;
  final bool forceDark;
  final Animation<double> animation;
  final bool reduceMotion;
  final ValueChanged<T> onPick;

  @override
  Widget build(BuildContext context) {
    final baseTheme = Theme.of(context);
    final dark = forceDark || baseTheme.brightness == Brightness.dark;
    final cs = forceDark
        ? ColorScheme.dark(primary: baseTheme.colorScheme.primary)
        : baseTheme.colorScheme;
    final inherited = GlassThemeExtension.of(context);
    final glass = forceDark
        ? GlassThemeExtension.fromBrightness(
            Brightness.dark,
            reduceTransparency: inherited.reduceTransparency,
            reduceMotion: inherited.reduceMotion,
            autoContrast: inherited.autoContrast,
          )
        : inherited;
    final reduced = glass.effectiveReduceTransparency(context);
    final useBackdrop = glass.shouldUseBackdrop(context, GlassRole.chromeTop);
    final br = BorderRadius.circular(AppRadius.large);

    // 清晰可读的极轻晶透底色（真着色器就绪时保持通透，降透明时高对比实体底）
    final surfaceGrad = reduced
        ? null
        : LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const <double>[0.0, 0.5, 1.0],
            colors: dark
                ? <Color>[
                    cs.surfaceContainerHigh.withValues(
                      alpha: LiquidGlassShader.isReady ? 0.56 : 0.80,
                    ),
                    cs.surfaceContainerLow.withValues(
                      alpha: LiquidGlassShader.isReady ? 0.46 : 0.74,
                    ),
                    cs.surfaceContainerHigh.withValues(
                      alpha: LiquidGlassShader.isReady ? 0.54 : 0.78,
                    ),
                  ]
                : <Color>[
                    Colors.white.withValues(
                      alpha: LiquidGlassShader.isReady ? 0.48 : 0.76,
                    ),
                    Colors.white.withValues(
                      alpha: LiquidGlassShader.isReady ? 0.34 : 0.68,
                    ),
                    Colors.white.withValues(
                      alpha: LiquidGlassShader.isReady ? 0.42 : 0.72,
                    ),
                  ],
          );

    final fallbackColor = dark
        ? cs.surfaceContainerHigh.withValues(alpha: 0.96)
        : cs.surface.withValues(alpha: 0.96);

    final listContent = SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
      child: IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final entry in items)
              switch (entry) {
                LiquidGlassMenuDivider<T>() => Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    child: Divider(
                      height: 1,
                      thickness: 0.7,
                      color: (dark ? Colors.white : Colors.black)
                          .withValues(alpha: dark ? 0.14 : 0.09),
                    ),
                  ),
                LiquidGlassMenuItem<T>() => _MenuRow<T>(
                    item: entry,
                    selected:
                        entry.selected || (initialValue != null && entry.value == initialValue),
                    forceDark: forceDark,
                    cs: cs,
                    glass: glass,
                    onTap: entry.enabled ? () => onPick(entry.value) : null,
                  ),
              },
          ],
        ),
      ),
    );

    // 内容在形变后段柔顺浮现（参考「液态玻璃形变菜单实验台」contentStyle，无状态 CurveTween 零监听泄漏）
    final revealedContent = reduceMotion
        ? listContent
        : FadeTransition(
            opacity: animation.drive(
              CurveTween(curve: const Interval(0.28, 1.0, curve: Curves.easeOut)),
            ),
            child: listContent,
          );

    final surface = Container(
      decoration: BoxDecoration(
        color: surfaceGrad == null ? fallbackColor : null,
        gradient: surfaceGrad,
        borderRadius: br,
      ),
      foregroundDecoration: reduced
          ? null
          : BoxDecoration(
              borderRadius: br,
              gradient: glass.topSpecularSheen(GlassTier.thin, isLiquid: true),
            ),
      child: CustomPaint(
        foregroundPainter: LiquidGlassRimPainter(
          borderRadius: br,
          gradient: reduced ? null : glass.roleRimGradient(cs, GlassRole.chromeTop),
          solidColor: reduced ? glass.borderColor(cs) : null,
          contrastAlpha: dark
              ? GlassStrokeTokens.outerContrastDarkAlpha
              : GlassStrokeTokens.outerContrastLightAlpha,
          strokeWidth: GlassStrokeTokens.liquidRimWidth,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: useBackdrop
              ? GlassBackdropScope(sampled: true, child: revealedContent)
              : revealedContent,
        ),
      ),
    );

    return Container(
      decoration: BoxDecoration(
        borderRadius: br,
        boxShadow: reduced
            ? <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.42 : 0.14),
                  blurRadius: 18,
                  offset: const Offset(0, 8),
                ),
              ]
            : <BoxShadow>[
                BoxShadow(
                  blurStyle: BlurStyle.outer,
                  color: Colors.black.withValues(alpha: dark ? 0.34 : 0.08),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
                BoxShadow(
                  blurStyle: BlurStyle.outer,
                  color: Colors.black.withValues(alpha: dark ? 0.46 : 0.14),
                  blurRadius: 24,
                  spreadRadius: -3,
                  offset: const Offset(0, 10),
                ),
              ],
      ),
      child: ClipRRect(
        borderRadius: br,
        child: useBackdrop
            ? LiquidGlassBackdrop(
                role: GlassRole.chromeTop,
                radius: AppRadius.large,
                glass: glass,
                animation: animation,
                opticsOverride: LiquidGlassOptics.menu,
                lockTone: forceDark,
                surfaceOverlayColor: surfaceGrad?.colors[1],
                child: surface,
              )
            : surface,
      ),
    );
  }
}

class _MenuRow<T> extends StatelessWidget {
  const _MenuRow({
    required this.item,
    required this.selected,
    required this.forceDark,
    required this.cs,
    required this.glass,
    required this.onTap,
  });

  final LiquidGlassMenuItem<T> item;
  final bool selected;
  final bool forceDark;
  final ColorScheme cs;
  final GlassThemeExtension glass;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final overDark = glass.adaptiveIsOverDark(context, forceDark: forceDark);
    final accent = glass.adaptiveGlassAccent(cs, darkOverride: overDark);
    final dangerColor = overDark ? const Color(0xFFFF8A80) : cs.error;
    final baseFg = item.destructive
        ? dangerColor
        : (selected
            ? accent
            : glass.adaptiveGlassForeground(cs, darkOverride: overDark));
    final fg = item.enabled ? baseFg : baseFg.withValues(alpha: 0.42);
    final textShadows = item.enabled
        ? glass.adaptiveGlassTextShadows(context, darkOverride: overDark)
        : const <Shadow>[];

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.small),
      splashColor: (item.destructive ? dangerColor : accent)
          .withValues(alpha: overDark ? 0.16 : 0.10),
      highlightColor: (overDark ? Colors.white : Colors.black)
          .withValues(alpha: overDark ? 0.08 : 0.05),
      child: Container(
        constraints: const BoxConstraints(minHeight: AppTouch.minTarget),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: selected
            ? BoxDecoration(
                color: accent.withValues(alpha: overDark ? 0.18 : 0.10),
                borderRadius: BorderRadius.circular(AppRadius.small),
              )
            : null,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (item.icon != null) ...[
              Icon(item.icon, size: 18, color: fg, shadows: textShadows),
              const SizedBox(width: 10),
            ],
            Flexible(
              child: Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: fg,
                  shadows: textShadows,
                ),
              ),
            ),
            if (selected) ...[
              const SizedBox(width: 12),
              Icon(
                Icons.check_rounded,
                size: 17,
                color: accent,
                shadows: textShadows,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
