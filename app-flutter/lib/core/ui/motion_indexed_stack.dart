import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;
import 'package:love_space/core/theme/motion.dart';
import 'liquid_glass.dart' show GlassMotionScope;

class MotionIndexedStack extends StatefulWidget {
  const MotionIndexedStack({
    super.key,
    required this.index,
    required this.children,
    this.motion = true,
    this.lazy = false,
  });

  final int index;
  final List<Widget> children;
  final bool motion;

  /// 仅推迟尚未访问的页，访问过的页仍由 IndexedStack 保持挂载。
  final bool lazy;

  @override
  State<MotionIndexedStack> createState() => _MotionIndexedStackState();
}

class _MotionIndexedStackState extends State<MotionIndexedStack>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: Motion.reverse,
    value: 1,
  );
  double _direction = 1;
  final _visited = <int>{};

  @override
  void initState() {
    super.initState();
    _visited.add(widget.index);
  }

  @override
  void didUpdateWidget(covariant MotionIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visited.removeWhere((i) => i >= widget.children.length);
    _visited.add(widget.index);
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
            if (widget.lazy && !_visited.contains(index))
              const SizedBox.shrink()
            else
              AnimatedBuilder(
                animation: index == widget.index ? _animation : kAlwaysCompleteAnimation,
                // 不在子页外包 RepaintBoundary：子页顶栏含真液态玻璃滤镜，
                // 包裹会隔离外层背景折射采样并违反玻璃隔离红线。
                child: TickerMode(enabled: index == widget.index, child: page),
                builder: (_, child) {
                  final progress = motion && index == widget.index
                      ? Motion.springCurve.transform(_animation.value)
                      : 1.0;
                  return Transform.translate(
                    offset: Offset((1 - progress) * 8 * _direction, 0),
                    child: child,
                  );
                },
              ),
        ],
      ),
    );
  }
}
