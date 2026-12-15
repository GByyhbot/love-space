/// 共享玻璃页面/弹窗过渡动画（3.0.0 A2）：基于 Motion 令牌，自动响应减弱动效降级。
library;

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/motion.dart';

/// 玻璃轻缩放淡入过渡：开启减弱动效时直接返回 [child]（零过渡动画）。
class GlassTransition extends StatelessWidget {
  const GlassTransition({
    super.key,
    required this.animation,
    required this.child,
    this.beginScale = 0.91,
    this.beginOffset = const Offset(0, 0.03),
  });

  final Animation<double> animation;
  final Widget child;
  final double beginScale;
  final Offset beginOffset;

  @override
  Widget build(BuildContext context) {
    if (GlassThemeExtension.of(context).effectiveReduceMotion(context)) {
      return child;
    }
    final fadeAnim = animation.drive(
      CurveTween(curve: Curves.easeOutCubic),
    );
    final slideAnim = animation.drive(
      Tween<Offset>(begin: beginOffset, end: Offset.zero).chain(
        CurveTween(curve: Curves.easeOutCubic),
      ),
    );
    final scaleAnim = animation.drive(
      Tween<double>(begin: beginScale, end: 1.0).chain(
        CurveTween(curve: Curves.easeOutBack),
      ),
    );
    return FadeTransition(
      opacity: fadeAnim,
      child: SlideTransition(
        position: slideAnim,
        child: ScaleTransition(
          scale: scaleAnim,
          child: child,
        ),
      ),
    );
  }
}

/// 供 GoRouter 使用的玻璃模态/子页转场页构建器。
CustomTransitionPage<T> buildGlassTransitionPage<T>({
  required LocalKey key,
  required Widget child,
  Duration? duration,
  Duration? reverseDuration,
}) {
  return CustomTransitionPage<T>(
    key: key,
    child: child,
    transitionDuration: duration ?? Motion.medium,
    reverseTransitionDuration: reverseDuration ?? Motion.fast,
    transitionsBuilder: (context, animation, _, pageChild) =>
        GlassTransition(animation: animation, child: pageChild),
  );
}
