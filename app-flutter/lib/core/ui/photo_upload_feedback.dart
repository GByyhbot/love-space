import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;

class PhotoUploadFeedback extends StatelessWidget {
  const PhotoUploadFeedback({
    super.key,
    required this.progress,
    required this.complete,
  });

  final double progress;
  final bool complete;

  @override
  Widget build(BuildContext context) {
    final motion = context.motionOn;
    final colors = Theme.of(context).colorScheme;
    if (complete) {
      const check = Icon(
        Icons.check_circle_rounded,
        color: Colors.white,
        size: 23,
      );
      return IgnorePointer(
        child: Center(
          child: motion
              ? TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: const Duration(milliseconds: 420),
                  child: check,
                  builder: (_, value, child) => Opacity(
                    opacity: (1 - (value - 0.55).clamp(0.0, 0.45) / 0.45),
                    child: Transform.scale(
                      scale:
                          0.72 +
                          0.28 *
                              Curves.easeOutBack.transform(
                                (value * 2).clamp(0.0, 1.0),
                              ),
                      child: child,
                    ),
                  ),
                )
              : check,
        ),
      );
    }
    return IgnorePointer(
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: progress.clamp(0.0, 1.0)),
        duration: motion ? const Duration(milliseconds: 110) : Duration.zero,
        builder: (_, value, _) => Stack(
          fit: StackFit.expand,
          children: [
            Align(
              alignment: Alignment.topCenter,
              child: FractionallySizedBox(
                heightFactor: 1 - value,
                widthFactor: 1,
                child: const ColoredBox(color: Colors.black54),
              ),
            ),
            Center(
              child: SizedBox.square(
                dimension: 26,
                child: CircularProgressIndicator(
                  value: value,
                  strokeWidth: 2,
                  backgroundColor: Colors.white24,
                  color: colors.onPrimaryContainer,
                  semanticsLabel: '照片上传进度',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
