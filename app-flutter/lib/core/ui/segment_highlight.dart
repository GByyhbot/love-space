import 'package:flutter/material.dart';

import '../theme/glass_theme.dart';

/// 高亮的前缘先行，后缘跟进。快速改选时从当前绘制位置续接。
class _HighlightTween extends RectTween {
  _HighlightTween(Rect target) : super(end: target);

  @override
  Rect lerp(double t) {
    final a = begin!;
    final b = end!;
    final forward = b.center.dx > a.center.dx;
    final shift = (b.center.dx - a.center.dx).abs();
    final stretch = (shift * .16).clamp(0.0, 15.0) * 4 * t * (1 - t);
    final r = Rect.lerp(a, b, t)!;
    return Rect.fromLTRB(
      r.left - (forward ? 0 : stretch),
      r.top,
      r.right + (forward ? stretch : 0),
      r.bottom,
    );
  }
}

class SegmentHighlight extends StatelessWidget {
  const SegmentHighlight({
    super.key,
    required this.target,
    required this.child,
    this.radius = 14,
  });
  final Rect target;
  final Widget child;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final reduced = GlassThemeExtension.of(context)
        .effectiveReduceTransparency(context);
    return TweenAnimationBuilder<Rect?>(
      tween: _HighlightTween(target),
      duration: context.motionOn
          ? const Duration(milliseconds: 350)
          : Duration.zero,
      curve: Curves.easeOutCubic,
      child: child,
      builder: (context, rect, content) => Stack(
        children: [
          PositionedDirectional(
            start: rect!.left,
            width: rect.width,
            top: rect.top,
            bottom: rect.top,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(radius),
                  color: reduced
                      ? cs.primaryContainer
                      : Color.alphaBlend(
                          cs.primary.withValues(
                            alpha: cs.brightness == Brightness.dark ? .22 : .12,
                          ),
                          cs.surface,
                        ),
                  border: Border.all(color: cs.primary.withValues(alpha: .18)),
                  boxShadow: reduced
                      ? null
                      : [
                          BoxShadow(
                            color: cs.shadow.withValues(alpha: .09),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                ),
              ),
            ),
          ),
          content!,
        ],
      ),
    );
  }
}
