import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/together/trip.dart';

class TripMap extends StatefulWidget {
  const TripMap({super.key, required this.points, required this.route});
  final List<TripData> points;
  final bool route;
  @override
  State<TripMap> createState() => _TripMapState();
}

class _TripMapState extends State<TripMap> {
  bool native = false;
  @override
  void initState() {
    super.initState();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) _check();
  }

  Future<void> _check() async {
    try {
      final ok = await const MethodChannel('cn.iepose.lovespace/amap_config')
          .invokeMethod<bool>('hasApiKey');
      if (mounted && ok == true) setState(() => native = true);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final pts = widget.points;
    final color = Theme.of(context).colorScheme.primary;
    final markers = [
      for (final (i, p) in pts.indexed)
        {
          'lat': p['lat'],
          'lng': p['lng'],
          'title': '${i + 1} · ${p['name']}',
          'snippet': p['trip'] ?? p['time'] ?? '',
        },
    ];
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: SizedBox(
        height: 294,
        width: double.infinity,
        child: native
            ? AndroidView(
                viewType: 'cn.iepose.lovespace/amap_track_view',
                creationParamsCodec: const StandardMessageCodec(),
                creationParams: {
                  'isStreet': false,
                  'snapped': true,
                  'markers': markers,
                  'lines': [
                    if (widget.route && pts.length > 1)
                      {
                        'points': markers,
                        'color': color.toARGB32().toSigned(32),
                        'dashed': true,
                      },
                  ],
                },
                gestureRecognizers: const {
                  Factory<OneSequenceGestureRecognizer>(
                    EagerGestureRecognizer.new,
                  ),
                },
              )
            : ColoredBox(
                color: Theme.of(context).colorScheme.surface,
                child: Column(
                  children: [
                    Expanded(
                      child: InteractiveViewer(
                        maxScale: 10,
                        child: CustomPaint(
                          size: Size.infinite,
                          painter: _Sketch(pts, widget.route, color),
                        ),
                      ),
                    ),
                    const Text('坐标示意图 · 上北下南 · 可双指缩放'),
                    const SizedBox(height: 10),
                  ],
                ),
              ),
      ),
    );
  }
}

class _Sketch extends CustomPainter {
  _Sketch(this.rows, this.line, this.color);
  final List<TripData> rows;
  final bool line;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    if (rows.isEmpty) return;
    final xs = rows.map<double>((p) => p['lng'].toDouble()),
        ys = rows.map<double>((p) => p['lat'].toDouble());
    final left = xs.reduce(math.min),
        right = xs.reduce(math.max),
        top = ys.reduce(math.max),
        bottom = ys.reduce(math.min);
    final factor = math.cos((top + bottom) * math.pi / 360);
    final scale = math.min(
      (size.width - 44) / math.max(.00001, (right - left) * factor),
      (size.height - 44) / math.max(.00001, top - bottom),
    );
    final dots = [
      for (final p in rows)
        Offset(
          size.width / 2 + (p['lng'] - (left + right) / 2) * scale * factor,
          size.height / 2 + ((top + bottom) / 2 - p['lat']) * scale,
        ),
    ];
    final brush = Paint()
      ..color = color
      ..strokeWidth = 2;
    if (line) {
      for (var i = 1; i < dots.length; i++) {
        canvas.drawLine(dots[i - 1], dots[i], brush);
      }
    }
    for (final (i, pt) in dots.indexed) {
      canvas.drawCircle(pt, 12, brush);
      final label = TextPainter(
        text: TextSpan(
          text: '${i + 1}',
          style: TextStyle(
            color:
                ThemeData.estimateBrightnessForColor(color) == Brightness.dark
                ? Colors.white
                : Colors.black,
            fontSize: 11,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      label.paint(canvas, pt - Offset(label.width / 2, label.height / 2));
      label.dispose();
    }
  }

  @override
  bool shouldRepaint(_Sketch old) =>
      old.rows != rows || old.line != line || old.color != color;
}
