import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;

class SkeletonSweep extends StatelessWidget {
  const SkeletonSweep({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!context.motionOn) return child;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 1500),
      child: child,
      builder: (_, value, child) => CustomPaint(
        foregroundPainter: value == 1 ? null : _SweepPainter(value, dark),
        child: child,
      ),
    );
  }
}

class _SweepPainter extends CustomPainter {
  const _SweepPainter(this.progress, this.dark);

  final double progress;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final edge = size.width * (progress * 1.8 - 0.4);
    final band = Rect.fromLTWH(
      edge - size.width * 0.22,
      0,
      size.width * 0.44,
      size.height,
    );
    final shader = LinearGradient(
      begin: const Alignment(-1, -0.4),
      end: const Alignment(1, 0.4),
      colors: [
        Colors.white.withValues(alpha: 0),
        Colors.white.withValues(alpha: dark ? 0.07 : 0.20),
        Colors.white.withValues(alpha: 0),
      ],
    ).createShader(band);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.drawRect(band, Paint()..shader = shader);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _SweepPainter old) =>
      old.progress != progress || old.dark != dark;
}
