import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;
import 'liquid_glass.dart' show GlassMotionScope;

class MotionIndexedStack extends StatefulWidget {
  const MotionIndexedStack({
    super.key,
    required this.index,
    required this.children,
    this.motion = true,
  });

  final int index;
  final List<Widget> children;
  final bool motion;

  @override
  State<MotionIndexedStack> createState() => _MotionIndexedStackState();
}

class _MotionIndexedStackState extends State<MotionIndexedStack>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
    value: 1,
  );
  double _direction = 1;

  @override
  void didUpdateWidget(covariant MotionIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.motion || !context.motionOn) {
      _animation.value = 1;
    } else if (oldWidget.index != widget.index) {
      _direction = widget.index > oldWidget.index ? 1 : -1;
      _animation.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final motion = widget.motion && context.motionOn;
    // 不在外层包裹 Opacity（Impeller 下非 1.0 OpacityLayer 会截断子页内真液态玻璃的
    // 背景折射取样，导致切入「角落」瞬间顶栏闪出黑环与实心白底）；改用纯粹水平轻滑，
    // 始终保持 Transform.translate 树结构稳定以保留子页状态，并通过 GlassMotionScope
    // 通知子页内 LiquidGlassBackdrop 逐帧同步 uRect。
    return GlassMotionScope(
      animation: _animation,
      child: IndexedStack(
        index: widget.index,
        children: [
          for (final (index, page) in widget.children.indexed)
            AnimatedBuilder(
              animation: _animation,
              child: TickerMode(enabled: index == widget.index, child: page),
              builder: (_, child) {
                final progress = motion && index == widget.index
                    ? Curves.easeOutCubic.transform(_animation.value)
                    : 1.0;
                return Transform.translate(
                  offset: Offset((1 - progress) * 10 * _direction, 0),
                  child: child,
                );
              },
            ),
        ],
      ),
    );
  }
}
