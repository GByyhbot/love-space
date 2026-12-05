import 'dart:math' as math;

import 'package:flutter/material.dart';

class CheckinConfetti extends StatefulWidget {
  const CheckinConfetti({
    super.key,
    required this.origin,
    required this.onFinished,
  });

  final Offset origin;
  final VoidCallback onFinished;

  @override
  State<CheckinConfetti> createState() => _CheckinConfettiState();
}

class _CheckinConfettiState extends State<CheckinConfetti>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation;
  late final List<_Piece> _pieces;

  @override
  void initState() {
    super.initState();
    final random = math.Random();
    _pieces = List.generate(96, (index) {
      final angle = (random.nextDouble() * 70 - 35) * math.pi / 180;
      final speed = 260 + random.nextDouble() * 330;
      return _Piece(
        velocity: Offset(math.sin(angle) * speed, -math.cos(angle) * speed),
        index: index,
        phase: random.nextDouble() * math.pi * 2,
        size: 3 + random.nextDouble() * 4,
        life: 0.68 + random.nextDouble() * 0.32,
      );
    });
    _animation =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 2500),
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed) widget.onFinished();
        });
    _animation.forward();
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Positioned.fill(
      child: IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _ConfettiPainter(_animation, widget.origin, _pieces, [
              colors.primary,
              colors.secondary,
              colors.tertiary,
              colors.primaryContainer,
              colors.tertiaryContainer,
            ]),
          ),
        ),
      ),
    );
  }
}

class _Piece {
  const _Piece({
    required this.velocity,
    required this.index,
    required this.phase,
    required this.size,
    required this.life,
  });

  final Offset velocity;
  final int index;
  final double phase;
  final double size;
  final double life;
}

class _ConfettiPainter extends CustomPainter {
  _ConfettiPainter(this.animation, this.origin, this.pieces, this.colors)
    : super(repaint: animation);

  final Animation<double> animation;
  final Offset origin;
  final List<_Piece> pieces;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final progress = animation.value;
    final seconds = progress * 2.5;
    const drag = 1.8;
    final travel = (1 - math.exp(-drag * seconds)) / drag;
    final fall = 550 / drag * (seconds - travel);
    final paint = Paint();
    for (final piece in pieces) {
      if (progress >= piece.life) continue;
      final flip = math.cos(seconds * 9 + piece.phase);
      final alpha = ((piece.life - progress) / 0.24).clamp(0.0, 1.0);
      final color = colors[piece.index % colors.length];
      paint.color = (flip < 0 ? Color.lerp(color, Colors.black, 0.2)! : color)
          .withValues(alpha: alpha);
      final point =
          origin +
          piece.velocity * travel +
          Offset(math.sin(seconds * 5 + piece.phase) * seconds * 8, fall);
      canvas.save();
      canvas.translate(point.dx, point.dy);
      canvas.rotate(piece.phase + seconds * 2);
      canvas.scale(1, flip.abs().clamp(0.1, 1.0));
      final shape = piece.index % 3;
      if (shape == 0) {
        canvas.drawCircle(Offset.zero, piece.size / 2, paint);
      } else {
        canvas.drawRect(
          Rect.fromCenter(
            center: Offset.zero,
            width: piece.size,
            height: piece.size * (shape == 1 ? 0.45 : 1),
          ),
          paint,
        );
      }
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _ConfettiPainter oldDelegate) =>
      oldDelegate.origin != origin ||
      oldDelegate.animation != animation ||
      oldDelegate.pieces != pieces ||
      oldDelegate.colors != colors;
}
