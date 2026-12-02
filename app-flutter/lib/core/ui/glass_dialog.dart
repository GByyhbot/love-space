/// 共享液态玻璃弹窗（3.0.0 A2）：模糊能力组合复用白名单内 LiquidGlassSurface，自动降级透明与动效。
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
    final spec = GlassTierSpec.of(tier);

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(
        horizontal: Spacing.xl,
        vertical: Spacing.xl,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: LiquidGlassSurface(
          tier: tier,
          sigma: spec.sigma,
          borderRadius: BorderRadius.circular(AppRadius.xl),
          enableSpecular: enableSpecular,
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
