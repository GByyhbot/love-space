import 'package:flutter/material.dart';

import '../theme/glass_theme.dart';
import '../theme/liquid_glass_shader.dart';

/// 弹层内共用一层磨砂背景。输入框用薄色区分，不再次取样。
class GlassForm extends StatelessWidget {
  const GlassForm({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    final solid = GlassThemeExtension.of(context)
        .effectiveReduceTransparency(context);
    final live = LiquidGlassShader.isReady;
    final fill = Color.alphaBlend(
      cs.primary.withValues(alpha: dark ? .05 : .02),
      dark ? cs.surfaceContainerLow : Colors.white,
    );
    final shape = OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(
        color: solid
            ? cs.outline
            : (dark && live
                ? Colors.white.withValues(alpha: .22)
                : cs.onSurface.withValues(alpha: .16)),
      ),
    );
    return InputDecorationTheme(
      filled: true,
      fillColor: WidgetStateColor.resolveWith((states) {
        if (solid) return cs.surfaceContainerHigh;
        final focused = states.contains(WidgetState.focused);
        final base = dark ? (live ? .66 : .54) : (live ? .78 : .40);
        return fill.withValues(alpha: base + (focused ? .14 : 0));
      }),
      border: shape,
      enabledBorder: shape,
      focusedBorder: shape.copyWith(
        borderSide: BorderSide(color: cs.primary, width: 1.4),
      ),
      child: child,
    );
  }
}
