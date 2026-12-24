/// 共享玻璃页面/弹窗过渡动画（3.0.0 A2）：基于 Motion 令牌，自动响应减弱动效降级。
library;

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import 'package:love_space/core/theme/glass_theme.dart';
import 'package:love_space/core/theme/motion.dart';

/// 玻璃轻缩放淡入过渡：开启减弱动效时直接返回 [child]（零过渡动画）。
///
/// 当子级包含真液态玻璃着色器 [LiquidGlassBackdrop]（如 [GlassDialog]、带顶栏的二级页）时，
/// 必须将 [enableOpacity] 设为 `false`：Impeller 下外层 `FadeTransition`（`OpacityLayer`）
/// 会分配离屏 `saveLayer`，截断背景折射滤镜取样并导致坐标系偏移（闪白底+双层顶边）。
class GlassTransition extends StatelessWidget {
  const GlassTransition({
    super.key,
    required this.animation,
    required this.child,
    this.beginScale = 0.91,
    this.beginOffset = const Offset(0, 0.03),
    this.enableOpacity = true,
    this.scaleCurve = Curves.easeOutBack,
  });

  final Animation<double> animation;
  final Widget child;
  final double beginScale;
  final Offset beginOffset;
  final bool enableOpacity;
  final Curve scaleCurve;

  @override
  Widget build(BuildContext context) {
    if (GlassThemeExtension.of(context).effectiveReduceMotion(context)) {
      return child;
    }
    final curvedSlide = CurvedAnimation(
      parent: animation,
      curve: Motion.springCurve,
      reverseCurve: Curves.easeInCubic,
    );
    final slideAnim = Tween<Offset>(
      begin: beginOffset,
      end: Offset.zero,
    ).animate(curvedSlide);
    final scaleAnim = Tween<double>(
      begin: beginScale,
      end: 1.0,
    ).animate(CurvedAnimation(
      parent: animation,
      curve: scaleCurve,
      reverseCurve: Curves.easeInCubic,
    ));
    final transformed = SlideTransition(
      position: slideAnim,
      child: ScaleTransition(
        scale: scaleAnim,
        child: child,
      ),
    );
    if (!enableOpacity) return transformed;
    return FadeTransition(
      opacity: curvedSlide,
      child: transformed,
    );
  }
}

/// 供 GoRouter 使用的玻璃模态/子页转场页构建器。
/// 禁用外层 `FadeTransition`（防 Impeller `OpacityLayer` 破坏页内顶栏液态玻璃折射）。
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
    reverseTransitionDuration: reverseDuration ?? Motion.reverse,
    transitionsBuilder: (context, animation, _, pageChild) => GlassTransition(
      animation: animation,
      enableOpacity: false,
      beginScale: 0.97,
      beginOffset: const Offset(0.05, 0),
      scaleCurve: Motion.springCurve,
      child: pageChild,
    ),
  );
}
