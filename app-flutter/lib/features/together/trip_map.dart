import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/together/trip.dart';

class TripMap extends StatefulWidget {
  const TripMap({
    super.key,
    required this.points,
    required this.route,
    this.lines = const [],
  });
  final List<TripData> lines;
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
      final ok = await const MethodChannel(
        'cn.iepose.lovespace/amap_config',
      ).invokeMethod<bool>('hasApiKey');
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
                    ...widget.lines,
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
                          painter: _Sketch(
                            pts,
                            widget.route,
                            color,
                            widget.lines,
                          ),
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
  _Sketch(this.rows, this.line, this.color, this.paths);
  final List<TripData> paths;
  final List<TripData> rows;
  final bool line;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final all = [
      ...rows,
      for (final path in paths) ...(path['points'] as List).cast<TripData>(),
    ];
    if (all.isEmpty) return;
    final xs = all.map<double>((p) => p['lng'].toDouble()),
        ys = all.map<double>((p) => p['lat'].toDouble());
    final left = xs.reduce(math.min),
        right = xs.reduce(math.max),
        top = ys.reduce(math.max),
        bottom = ys.reduce(math.min);
    final factor = math.cos((top + bottom) * math.pi / 360);
    final scale = math.min(
      (size.width - 44) / math.max(.00001, (right - left) * factor),
      (size.height - 44) / math.max(.00001, top - bottom),
    );
    Offset position(TripData p) => Offset(
      size.width / 2 + (p['lng'] - (left + right) / 2) * scale * factor,
      size.height / 2 + ((top + bottom) / 2 - p['lat']) * scale,
    );
    final dots = rows.map(position).toList();
    final brush = Paint()
      ..color = color
      ..strokeWidth = 2;
    void draw(List<Offset> pts, bool dash) {
      for (var i = 1; i < pts.length; i++) {
        final a = pts[i - 1], b = pts[i];
        if (!dash) {
          canvas.drawLine(a, b, brush);
          continue;
        }
        final length = (b - a).distance;
        for (double d = 0; d < length; d += 8) {
          canvas.drawLine(
            Offset.lerp(a, b, d / length)!,
            Offset.lerp(a, b, math.min(1.0, (d + 4) / length))!,
            brush,
          );
        }
      }
    }

    if (line) draw(dots, true);
    for (final path in paths) {
      brush.color = Color((path['color'] as int).toUnsigned(32));
      draw(
        (path['points'] as List).cast<TripData>().map(position).toList(),
        path['dashed'] == true,
      );
    }
    brush.color = color;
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
      old.paths != paths ||
      old.rows != rows ||
      old.line != line ||
      old.color != color;
}
