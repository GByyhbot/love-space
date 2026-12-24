import 'package:flutter/material.dart';

import '../theme/glass_theme.dart' show MotionPolicyX;

/// 骨架屏扫光动效：默认连续扫光 [maxCycles] 轮（默认 6 轮 × 1400ms ≈ 8.4s），
/// 既解决弱网加载超过 1.5s 后骨架“僵死”的观感问题，又保证动画有明确终点
/// （不阻塞测试 `pumpAndSettle`，并在超时后自动停表省电）；同时自动响应
/// `context.motionOn`（减弱动效零 Ticker）与 `TickerMode`（离屏暂停）。
class SkeletonSweep extends StatefulWidget {
  const SkeletonSweep({
    super.key,
    required this.child,
    this.maxCycles = 6,
    this.cycleDuration = const Duration(milliseconds: 1400),
  });

  final Widget child;
  final int maxCycles;
  final Duration cycleDuration;

  @override
  State<SkeletonSweep> createState() => _SkeletonSweepState();
}

class _SkeletonSweepState extends State<SkeletonSweep>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.cycleDuration,
  );
  int _completedCycles = 0;
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed || !mounted) return;
    _completedCycles += 1;
    if (_completedCycles < widget.maxCycles) {
      _controller.forward(from: 0);
    } else {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!context.motionOn) {
      if (_controller.isAnimating) _controller.stop();
      return;
    }
    if (!_started && widget.maxCycles > 0) {
      _started = true;
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_onStatus);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!context.motionOn || _completedCycles >= widget.maxCycles) {
      return widget.child;
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        child: widget.child,
        builder: (_, child) => CustomPaint(
          foregroundPainter: _SweepPainter(_controller.value, dark),
          child: child,
        ),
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
        Colors.white.withValues(alpha: dark ? 0.08 : 0.22),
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
