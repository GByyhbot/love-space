import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

class RecallDissolve extends StatefulWidget {
  const RecallDissolve({
    super.key,
    required this.image,
    required this.rect,
    required this.onFinished,
  });

  final ui.Image image;
  final Rect rect;
  final VoidCallback onFinished;

  @override
  State<RecallDissolve> createState() => _RecallDissolveState();
}

class _RecallDissolveState extends State<RecallDissolve>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation;
  late final ui.Image _image;
  List<_Grain> _grains = const [];

  @override
  void initState() {
    super.initState();
    _image = widget.image.clone();
    _animation =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 1680),
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed) widget.onFinished();
        });
    _sample();
  }

  Future<void> _sample() async {
    // Own the sampling handle while the overlay may be removed by navigation.
    final image = _image.clone();
    try {
      final width = image.width;
      final height = image.height;
      final rgba = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (!mounted) return;
      if (rgba != null) {
        final step = math.max(1, math.sqrt(width * height / 1500).ceil());
        final random = math.Random();
        final grains = <_Grain>[];
        for (var y = step ~/ 2; y < height; y += step) {
          for (var x = step ~/ 2; x < width; x += step) {
            final i = (y * width + x) * 4;
            final alpha = rgba.getUint8(i + 3);
            if (alpha < 32) continue;
            grains.add(
              _Grain(
                x / width,
                y / height,
                Color.fromARGB(
                  alpha,
                  rgba.getUint8(i),
                  rgba.getUint8(i + 1),
                  rgba.getUint8(i + 2),
                ),
                random.nextDouble(),
              ),
            );
          }
        }
        setState(() => _grains = grains);
      }
      _animation.forward();
    } catch (_) {
      if (mounted) widget.onFinished();
    } finally {
      image.dispose();
    }
  }

  @override
  void dispose() {
    _animation.dispose();
    _image.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _DissolvePainter(
              _animation,
              _image,
              widget.rect,
              _grains,
            ),
          ),
        ),
      ),
    );
  }
}

class _Grain {
  const _Grain(this.x, this.y, this.color, this.drift);
  final double x, y, drift;
  final Color color;
}

class _DissolvePainter extends CustomPainter {
  _DissolvePainter(this.animation, this.image, this.rect, this.grains)
    : super(repaint: animation);
  final Animation<double> animation;
  final ui.Image image;
  final Rect rect;
  final List<_Grain> grains;

  @override
  void paint(Canvas canvas, Size size) {
    final seconds = animation.value * 1.68;
    final edge = (seconds / 0.8).clamp(0.0, 1.0);
    final paint = Paint();
    if (edge < 1) {
      canvas.drawImageRect(
        image,
        Rect.fromLTRB(
          image.width * edge,
          0,
          image.width.toDouble(),
          image.height.toDouble(),
        ),
        Rect.fromLTRB(
          rect.left + rect.width * edge,
          rect.top,
          rect.right,
          rect.bottom,
        ),
        paint,
      );
    }

    for (final grain in grains) {
      final age = seconds - 0.8 * grain.x;
      if (age < 0 || age >= 0.88) continue;
      final t = age / 0.88;
      final drift = grain.drift;
      final x = rect.left + rect.width * grain.x + (30 + 52 * drift) * t;
      final y =
          rect.top +
          rect.height * grain.y -
          (18 + 33 * drift) * t +
          math.sin(t * 18 + drift * 6) * t * 3;
      paint.color = grain.color.withValues(alpha: grain.color.a * (1 - t));
      canvas.drawCircle(Offset(x, y), (1.2 + drift) * (1 - 0.72 * t), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _DissolvePainter oldDelegate) =>
      oldDelegate.grains != grains ||
      oldDelegate.rect != rect ||
      oldDelegate.image != image ||
      oldDelegate.animation != animation;
}
