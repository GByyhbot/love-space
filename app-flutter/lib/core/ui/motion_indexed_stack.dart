import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;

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
    duration: const Duration(milliseconds: 240),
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
    return IndexedStack(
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
                offset: Offset((1 - progress) * 12 * _direction, 0),
                child: Opacity(opacity: 0.82 + progress * 0.18, child: child),
              );
            },
          ),
      ],
    );
  }
}
