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
    if (complete) {
      const check = DecoratedBox(
        decoration: BoxDecoration(
          color: Color(0xCC1B8A4C),
          shape: BoxShape.circle,
        ),
        child: Padding(
          padding: EdgeInsets.all(4),
          child: Icon(
            Icons.check_circle_rounded,
            color: Colors.white,
            size: 22,
          ),
        ),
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
    final clamped = progress.clamp(0.0, 1.0);
    return IgnorePointer(
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: clamped),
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
                  // 排队/刚起传（<=2%）给持续旋转态，避免 0 弧度静态死圈
                  value: clamped <= 0.02 ? null : value,
                  strokeWidth: 2.5,
                  backgroundColor: Colors.white24,
                  color: Colors.white,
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
