/// 共享液态玻璃胶囊搜索栏（3.0.0 A2）：支持 0.8px 高光描边、沉浸底色覆盖与降透明降级。
library;

import 'package:flutter/material.dart';

import 'package:love_space/core/theme/app_icons.dart';
import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/tokens.dart';
import 'package:love_space/core/ui/liquid_glass.dart';

class GlassSearchBar extends StatelessWidget {
  const GlassSearchBar({
    super.key,
    required this.controller,
    this.hintText = '搜索…',
    this.onChanged,
    this.onSubmitted,
    this.onClose,
    this.onClear,
    this.autofocus = false,
    this.tier = GlassTier.thin,
    this.immersive = false,
    this.backgroundColor,
    this.enableBlur = false,
    this.capsuleKey,
    this.closeButtonKey,
    this.prefixIcon = AppIcons.search,
    this.closeTooltip = '关闭搜索',
    this.radius = 26,
    this.padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onClose;
  final VoidCallback? onClear;
  final bool autofocus;
  final GlassTier tier;
  final bool immersive;
  final Color? backgroundColor;
  final bool enableBlur;
  final Key? capsuleKey;
  final Key? closeButtonKey;
  final IconData prefixIcon;
  final String closeTooltip;
  final double radius;
  final EdgeInsetsGeometry padding;

  /// 构建与 [GlassSearchBar] 同源的胶囊装饰（供需要直接持有 [Container] 节点的历史测试链复用）。
  static BoxDecoration capsuleDecoration({
    required BuildContext context,
    required bool immersive,
    GlassTier tier = GlassTier.thin,
    Color? backgroundColor,
    bool enableBlur = false,
    double radius = 26,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final onDark = dark || immersive;
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final Color bg = reduceTransparency
        ? (immersive
            ? cs.surfaceContainerHighest
            : glass.fallbackColor(cs, tier))
        : (backgroundColor ??
            (enableBlur
                ? glass.tintColor(cs, tier)
                : glass.roleFillColor(context, cs, GlassRole.field)));
    final Color borderColor = immersive
        ? Colors.white.withValues(alpha: GlassStrokeTokens.darkBorderAlpha)
        : glass.borderColor(cs);
    return BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(radius),
      border: Border.all(
        color: borderColor,
        width: GlassStrokeTokens.cardRimWidth,
      ),
      boxShadow: onDark
          ? null
          : <BoxShadow>[
              BoxShadow(
                color: cs.shadow.withValues(alpha: 0.06),
                offset: const Offset(0, 2),
                blurRadius: 10,
              ),
            ],
    );
  }

  /// 构建对角线镜面高光前景装饰。
  static BoxDecoration capsuleForeground(
    BuildContext context, {
    double radius = 26,
  }) =>
      BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: GlassThemeExtension.of(context).specularGradient(),
      );

  /// 共享搜索栏内容行（输入域 + 右端 44dp 触控热区关闭圆钮）。
  static Widget buildInnerRow({
    required BuildContext context,
    required TextEditingController controller,
    required String hintText,
    required bool autofocus,
    required bool onDark,
    required IconData prefixIcon,
    required String closeTooltip,
    bool compact = false,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
    ValueChanged<String>? onChanged,
    ValueChanged<String>? onSubmitted,
    VoidCallback? trailingAction,
    Key? closeButtonKey,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: compact ? const EdgeInsets.symmetric(horizontal: 6) : padding,
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextField(
              controller: controller,
              autofocus: autofocus,
              onChanged: onChanged,
              onSubmitted: onSubmitted,
              textAlignVertical: compact ? TextAlignVertical.center : null,
              style: onDark
                  ? theme.textTheme.bodyMedium?.copyWith(color: Colors.white)
                  : theme.textTheme.bodyMedium,
              decoration: InputDecoration(
                hintText: hintText,
                hintStyle: onDark
                    ? theme.textTheme.bodyMedium?.copyWith(
                        color: Colors.white.withValues(alpha: 0.65),
                      )
                    : null,
                prefixIcon: Icon(
                  prefixIcon,
                  color: onDark ? Colors.white.withValues(alpha: 0.85) : null,
                ),
                prefixIconConstraints: compact
                    ? const BoxConstraints(minWidth: 48, minHeight: 46)
                    : null,
                contentPadding: compact ? EdgeInsets.zero : null,
                isDense: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
              ),
            ),
          ),
          if (trailingAction != null)
            Tooltip(
              message: closeTooltip,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minWidth: AppTouch.minTarget,
                  minHeight: AppTouch.minTarget,
                ),
                child: InkWell(
                  onTap: trailingAction,
                  customBorder: const CircleBorder(),
                  child: Center(
                    child: Container(
                      key: closeButtonKey,
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: onDark
                            ? Colors.white.withValues(alpha: 0.14)
                            : cs.surfaceContainerHighest,
                      ),
                      child: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: onDark ? Colors.white : cs.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final onDark = dark || immersive;
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final spec = GlassTierSpec.of(tier);
    final br = BorderRadius.circular(radius);

    final Color bg = reduceTransparency
        ? (immersive
            ? cs.surfaceContainerHighest
            : glass.fallbackColor(cs, tier))
        : (backgroundColor ??
            (enableBlur
                ? glass.tintColor(cs, tier)
                : glass.fallbackColor(cs, tier)));

    final row = buildInnerRow(
      context: context,
      controller: controller,
      hintText: hintText,
      autofocus: autofocus,
      onDark: onDark,
      prefixIcon: prefixIcon,
      closeTooltip: closeTooltip,
      padding: padding,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      trailingAction: onClose ?? onClear,
      closeButtonKey: closeButtonKey,
    );

    if (enableBlur) {
      return LiquidGlassSurface(
        key: capsuleKey,
        tier: tier,
        sigma: spec.sigma,
        tint: bg,
        borderRadius: br,
        child: row,
      );
    }

    return Container(
      key: capsuleKey,
      decoration: capsuleDecoration(
        context: context,
        immersive: immersive,
        tier: tier,
        backgroundColor: backgroundColor,
        enableBlur: enableBlur,
        radius: radius,
      ),
      foregroundDecoration: capsuleForeground(context, radius: radius),
      child: row,
    );
  }
}
