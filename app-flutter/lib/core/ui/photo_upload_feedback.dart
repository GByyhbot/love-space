import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;

/// 每张图片上传进度动画的最低可见时长（不低于 800ms：900ms 进度扫完 + 360ms 完成勾）。
const Duration kUploadMinProgressDuration = Duration(milliseconds: 900);
const Duration kUploadCheckHoldDuration = Duration(milliseconds: 360);

/// 真实上传与最小可见动画解耦执行器：
/// - 网络极快时按 [minProgressDuration] 平滑走完 0→1 进度并打出完成勾（[checkHoldDuration]）；
/// - 网络慢时跟随真实进度（封顶 0.96），绝不伪造完成；
/// - 上传失败立即中止动画、重置状态并原样上抛错误（绝不被动画掩盖成成功）；
/// - 多张图通过 `Future.wait` 并行调用，互不等待，全部走完后调用方才可关层。
Future<T> runUploadWithMinAnimation<T>({
  required Future<T> Function(void Function(double progress) onRealProgress)
      upload,
  required void Function(double displayProgress, bool complete) onVisualUpdate,
  required bool motionOn,
  Duration minProgressDuration = kUploadMinProgressDuration,
  Duration checkHoldDuration = kUploadCheckHoldDuration,
}) async {
  if (!motionOn) {
    final result = await upload((p) => onVisualUpdate(p.clamp(0.0, 1.0), false));
    onVisualUpdate(1.0, true);
    return result;
  }

  var realProgress = 0.0;
  var uploadDone = false;
  Object? uploadError;
  StackTrace? uploadStack;
  T? result;
  final sw = Stopwatch()..start();

  onVisualUpdate(0.0, false);

  final uploadFuture = upload((p) {
    realProgress = p.clamp(0.0, 1.0);
  }).then((value) {
    result = value;
    uploadDone = true;
  }).catchError((Object err, StackTrace st) {
    uploadError = err;
    uploadStack = st;
    uploadDone = true;
  });

  final minMs = minProgressDuration.inMilliseconds;
  while (true) {
    if (uploadError != null) {
      onVisualUpdate(0.0, false);
      Error.throwWithStackTrace(uploadError!, uploadStack ?? StackTrace.current);
    }
    final timeRatio =
        minMs <= 0 ? 1.0 : (sw.elapsedMilliseconds / minMs).clamp(0.0, 1.0);
    final easedTime = Curves.easeOutCubic.transform(timeRatio);
    if (uploadDone && timeRatio >= 1.0) {
      break;
    }
    final display = uploadDone
        ? easedTime
        : (realProgress <= 0.0
              ? 0.0
              : math.min(easedTime, realProgress.clamp(0.0, 0.96)));
    onVisualUpdate(display, false);
    await Future<void>.delayed(const Duration(milliseconds: 33));
  }

  await uploadFuture;
  if (uploadError != null) {
    onVisualUpdate(0.0, false);
    Error.throwWithStackTrace(uploadError!, uploadStack ?? StackTrace.current);
  }
  onVisualUpdate(1.0, true);
  if (checkHoldDuration > Duration.zero) {
    await Future<void>.delayed(checkHoldDuration);
  }
  return result as T;
}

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
