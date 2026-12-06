import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;

class GrowingBar extends StatelessWidget {
  const GrowingBar({super.key, required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!context.motionOn) return child;
    final delay = index.clamp(0, 8) * 80;
    const grow = 360;
    final duration = delay + grow;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: duration),
      child: child,
      builder: (_, progress, child) {
        final t = ((progress * duration - delay) / grow).clamp(0.0, 1.0);
        final scale = t <= 0.8
            ? 1.06 * Curves.easeOutCubic.transform(t / 0.8)
            : 1.06 - 0.06 * Curves.easeInOut.transform((t - 0.8) / 0.2);
        return Transform.scale(
          scaleY: scale,
          alignment: Alignment.bottomCenter,
          child: child,
        );
      },
    );
  }
}


class GrowingBarCount extends StatelessWidget {
  const GrowingBarCount(this.value, {super.key, this.style});

  final int value;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: value.toDouble()),
      duration: context.motionOn
          ? const Duration(milliseconds: 500)
          : Duration.zero,
      curve: Curves.easeOutCubic,
      builder: (_, count, _) => FittedBox(
        fit: BoxFit.scaleDown,
        child: Text('${count.round()}', style: style),
      ),
    );
  }
}
