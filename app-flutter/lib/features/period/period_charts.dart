/// 生理数据分析图表件（条目 8 · 段 C）：把 [PaSvg] 的 Web 等价几何用
/// `CustomPaint` 画出来，**不引 Chart.js / 第三方图表库**（对齐 `period.js:524`
/// 「离线 PWA 不能把核心页面挂在 CDN 上」的口径）。
///
/// `PaSvg` 由 `period_analysis.dart` 的 `paGrouped/paVBars/paLine` 产出，
/// 坐标逐项与 Web 实跑 SVG 全等（见 `period_c_portrait_test.dart`）；本文件
/// 只负责把 `rect / line / path / circle / text` 映射到 Canvas，不改任何数字。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import 'period_analysis.dart';

/// 折线画入时长（`ui-motion` #29 Line Draw + Scrub：~1200ms ease-out）。
const Duration kLineDrawDuration = Duration(milliseconds: 1200);

/// 折线画完后末点呼吸脉冲单周期时长（有限 2 周期，不阻塞 `pumpAndSettle`）。
const Duration kLinePulseCycleDuration = Duration(milliseconds: 1400);
const int kLinePulseCycles = 2;

/// 松手后竖向细线与浮窗淡出时长（~200ms）。
const Duration kLineScrubFadeDuration = Duration(milliseconds: 200);

/// Scrub 插值采样结果（viewBox 坐标系 `0..320`）。
class PaScrubSample {
  const PaScrubSample({
    required this.x,
    required this.y,
    required this.value,
    required this.label,
    required this.unitSuffix,
    required this.decimals,
  });

  final double x;
  final double y;
  final double value;
  final String label;
  final String unitSuffix;
  final int decimals;

  String formatValue(double v) {
    final safe = v.isFinite ? v : 0.0;
    return '${decimals > 0 ? safe.toStringAsFixed(decimals) : safe.round()}$unitSuffix';
  }
}

/// 在 [points] 折线上按 viewBox `viewX` 做线性插值，返回紧贴曲线的点位与数值。
PaScrubSample? interpolateLineScrub(List<PaLinePointMeta> points, double viewX) {
  if (points.length < 2 || !viewX.isFinite) return null;
  final loX = math.min(points.first.x, points.last.x);
  final hiX = math.max(points.first.x, points.last.x);
  final clampedX = viewX.clamp(loX, hiX).toDouble();

  var segIdx = points.length - 2;
  for (var i = 0; i < points.length - 1; i++) {
    if (clampedX <= points[i + 1].x) {
      segIdx = i;
      break;
    }
  }
  final a = points[segIdx];
  final b = points[segIdx + 1];
  final span = b.x - a.x;
  final t = span <= 0 ? 0.0 : ((clampedX - a.x) / span).clamp(0.0, 1.0);
  final nearest = t < 0.5 ? a : b;

  // 提取单位后缀与小数位数（如 `36.5°` -> suffix `°`, decimals 1；`52kg` -> `kg`, 0）。
  final m = RegExp(r'^-?\d+(?:\.(\d+))?(.*)$').firstMatch(nearest.formatted);
  final decimals = m == null ? 1 : (m.group(1)?.length ?? 0);
  final suffix = m?.group(2) ?? '';
  final interpVal = a.value + (b.value - a.value) * t;

  return PaScrubSample(
    x: clampedX,
    y: a.y + (b.y - a.y) * t,
    value: interpVal.isFinite ? interpVal : 0.0,
    label: nearest.label,
    unitSuffix: suffix,
    decimals: decimals,
  );
}

/// 把 Web CSS 变量名映射成 Material 颜色；六位十六进制原样解析。
Color _colorOf(String? raw, ColorScheme cs, {bool stroke = false}) {
  final v = raw ?? '';
  switch (v) {
    case 'var(--primary)':
      return cs.primary;
    case 'var(--soft-strong)':
      return cs.primaryContainer;
    case 'var(--line)':
      return cs.outlineVariant;
    case 'var(--surface)':
      return cs.surface;
    case 'none':
    case '':
      return Colors.transparent;
  }
  if (v.startsWith('#') && v.length == 7) {
    final n = int.tryParse(v.substring(1), radix: 16);
    if (n != null) return Color(0xFF000000 | n);
  }
  return stroke ? cs.outlineVariant : cs.primary;
}

double _num(String? raw, [double fallback = 0]) =>
    double.tryParse(raw ?? '') ?? fallback;

/// 虚线段（Web `stroke-dasharray="3 3"` / `"2 4"` 等价）。
void _dashLine(Canvas canvas, Offset a, Offset b, Paint paint, double dash,
    double gap) {
  final dx = b.dx - a.dx;
  final dy = b.dy - a.dy;
  final len = math.sqrt(dx * dx + dy * dy);
  if (len == 0 || dash <= 0) return;
  final ux = dx / len;
  final uy = dy / len;
  var t = 0.0;
  while (t < len) {
    final end = math.min(t + dash, len);
    canvas.drawLine(
      Offset(a.dx + ux * t, a.dy + uy * t),
      Offset(a.dx + ux * end, a.dy + uy * end),
      paint,
    );
    t = end + gap;
  }
}

/// 解析 `paLine` 的 `M x y L x y …` 路径。
List<Offset> _pathPoints(String d) {
  final out = <Offset>[];
  final re = RegExp(r'([ML])\s*(-?[\d.]+)\s+(-?[\d.]+)');
  for (final m in re.allMatches(d)) {
    out.add(Offset(
      double.tryParse(m.group(2) ?? '') ?? 0,
      double.tryParse(m.group(3) ?? '') ?? 0,
    ));
  }
  return out;
}

/// [PaSvg] → Canvas。X 按 `width/320`、Y 按 `height/h` 缩放（卡片宽度
/// 随屏幕变化，逻辑坐标系仍是 Web 的 `viewBox="0 0 320 h"`）。
class PaChartPainter extends CustomPainter {
  const PaChartPainter(
    this.svg,
    this.scheme, {
    this.lineProgress = 1.0,
    this.pulsePhase = 0.0,
    this.scrubSample,
    this.scrubOpacity = 0.0,
  });

  final PaSvg svg;
  final ColorScheme scheme;

  /// 折线画入进度 `0.0..1.0`（仅对 `path` 折线图生效）。
  final double lineProgress;

  /// 末点呼吸脉冲单周期相位 `0.0..1.0`（`0` 表示静止）。
  final double pulsePhase;

  /// 当前手势擦洗采样点（`null` 表示未擦洗）。
  final PaScrubSample? scrubSample;

  /// 擦洗叠层透明度 `0.0..1.0`（松手后 200ms 淡出）。
  final double scrubOpacity;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || svg.height <= 0) return;
    final sx = size.width / 320.0;
    final sy = size.height / svg.height.toDouble();
    Offset p(double x, double y) => Offset(x * sx, y * sy);

    final isLineChart = svg.linePoints.isNotEmpty;
    final clampedProgress = lineProgress.clamp(0.0, 1.0);
    final baseY = (svg.height - 22.0) * sy;

    // 计算当前画笔尖端的画布 X，用于渐变填充裁剪与点位/标注跟随显现。
    var penTipX = size.width;
    Color? lineAccent;
    if (isLineChart) {
      final firstX = svg.linePoints.first.x * sx;
      final lastX = svg.linePoints.last.x * sx;
      penTipX = firstX + (lastX - firstX) * clampedProgress;
    }

    var circleIdx = 0;
    final totalCircles =
        isLineChart ? svg.els.where((e) => e.tag == 'circle').length : 0;

    for (final e in svg.els) {
      final a = e.attrs;
      switch (e.tag) {
        case 'line':
          final paint = Paint()
            ..color = _colorOf(a['stroke'], scheme, stroke: true)
            ..strokeWidth = 1;
          final x1 = _num(a['x1']);
          final y1 = _num(a['y1']);
          final x2 = _num(a['x2']);
          final y2 = _num(a['y2']);
          final dash = a['stroke-dasharray'];
          if (dash != null) {
            final bits = dash.split(RegExp(r'\s+'));
            _dashLine(canvas, p(x1, y1), p(x2, y2), paint,
                double.tryParse(bits.first) ?? 3,
                bits.length > 1 ? double.tryParse(bits[1]) ?? 3 : 3);
          } else {
            canvas.drawLine(p(x1, y1), p(x2, y2), paint);
          }
          break;

        case 'rect':
          final x = _num(a['x']);
          final y = _num(a['y']);
          final w = _num(a['width']);
          final h = _num(a['height']);
          final r = Radius.circular(_num(a['rx'], 3));
          final rect = RRect.fromRectAndCorners(
            Rect.fromLTWH(x * sx, y * sy, w * sx, h * sy),
            topLeft: r,
            topRight: r,
            bottomLeft: r,
            bottomRight: r,
          );
          final fill = a['fill'];
          if (fill != null && fill != 'none') {
            canvas.drawRRect(
                rect, Paint()..color = _colorOf(fill, scheme));
          }
          final stroke = a['stroke'];
          if (stroke != null) {
            final paint = Paint()
              ..color = _colorOf(stroke, scheme, stroke: true)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1;
            final dash = a['stroke-dasharray'];
            if (dash != null) {
              // 虚线空框：四条边分别画虚线（Web `fill=none stroke-dasharray`）。
              final bits = dash.split(RegExp(r'\s+'));
              final on = double.tryParse(bits.first) ?? 3;
              final off = bits.length > 1 ? double.tryParse(bits[1]) ?? 3 : 3;
              final tl = Offset(rect.left, rect.top);
              final tr = Offset(rect.right, rect.top);
              final br = Offset(rect.right, rect.bottom);
              final bl = Offset(rect.left, rect.bottom);
              _dashLine(canvas, tl, tr, paint, on * sx, off * sx);
              _dashLine(canvas, tr, br, paint, on * sy, off * sy);
              _dashLine(canvas, br, bl, paint, on * sx, off * sx);
              _dashLine(canvas, bl, tl, paint, on * sy, off * sy);
            } else {
              canvas.drawRRect(rect, paint);
            }
          }
          break;

        case 'path':
          final pts = _pathPoints(a['d'] ?? '');
          if (pts.isEmpty) break;
          final strokeColor = _colorOf(a['stroke'], scheme, stroke: true);
          lineAccent = strokeColor;
          final fullPath = Path();
          for (var i = 0; i < pts.length; i++) {
            final q = p(pts[i].dx, pts[i].dy);
            if (i == 0) {
              fullPath.moveTo(q.dx, q.dy);
            } else {
              fullPath.lineTo(q.dx, q.dy);
            }
          }

          Path drawnPath = fullPath;
          if (clampedProgress < 1.0) {
            final extracted = Path();
            for (final metric in fullPath.computeMetrics()) {
              final len = metric.length * clampedProgress;
              if (len > 0) {
                extracted.addPath(metric.extractPath(0, len), Offset.zero);
                final tan = metric.getTangentForOffset(len);
                if (tan != null) {
                  penTipX = tan.position.dx;
                }
              }
            }
            drawnPath = extracted;
          }

          // 折线下方跟随画笔铺开的竖向渐变填充。
          if (pts.length >= 2 && clampedProgress > 0.0) {
            final firstPt = p(pts.first.dx, pts.first.dy);
            final lastPt = p(pts.last.dx, pts.last.dy);
            final fillPath = Path.from(fullPath)
              ..lineTo(lastPt.dx, baseY)
              ..lineTo(firstPt.dx, baseY)
              ..close();
            final topY = pts.map((pt) => pt.dy * sy).reduce(math.min);
            final gradPaint = Paint()
              ..shader = LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  strokeColor.withValues(alpha: 0.18),
                  strokeColor.withValues(alpha: 0.0),
                ],
              ).createShader(Rect.fromLTRB(0, topY, size.width, baseY));
            canvas.save();
            canvas.clipRect(Rect.fromLTRB(0, 0, penTipX, baseY));
            canvas.drawPath(fillPath, gradPaint);
            canvas.restore();
          }

          canvas.drawPath(
            drawnPath,
            Paint()
              ..color = strokeColor
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2
              ..strokeJoin = StrokeJoin.round
              ..strokeCap = StrokeCap.round,
          );
          break;

        case 'circle':
          final idx = circleIdx++;
          final isEndpoint = isLineChart && idx == totalCircles - 1;
          final c = p(_num(a['cx']), _num(a['cy']));
          var reveal = 1.0;
          if (isLineChart && clampedProgress < 1.0) {
            reveal = ((penTipX - c.dx + 10) / 14).clamp(0.0, 1.0);
          }
          if (reveal <= 0.0) break;

          var r = _num(a['r'], 3.5) * ((sx + sy) / 2);
          final strokeColor = _colorOf(a['stroke'], scheme, stroke: true);
          if (isEndpoint && clampedProgress >= 1.0 && pulsePhase > 0.0) {
            final wave = math.sin(pulsePhase * math.pi);
            // 末点扩散光环 + 柔和呼吸缩放（≤ 1.22×）。
            canvas.drawCircle(
              c,
              r * (1.0 + 1.25 * pulsePhase),
              Paint()
                ..color = strokeColor.withValues(
                  alpha: ((1.0 - pulsePhase) * 0.34).clamp(0.0, 1.0),
                )
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.5,
            );
            r *= 1.0 + 0.22 * wave;
          }

          final fill = a['fill'];
          if (fill != null && fill != 'none') {
            canvas.drawCircle(
              c,
              r,
              Paint()
                ..color = _colorOf(fill, scheme).withValues(alpha: reveal),
            );
          }
          final stroke = a['stroke'];
          if (stroke != null) {
            canvas.drawCircle(
              c,
              r,
              Paint()
                ..color = strokeColor.withValues(alpha: reveal)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 2,
            );
          }
          break;

        case 'text':
          final text = e.text ?? '';
          if (text.isEmpty) break;
          final isValue = a['class'] == 'pa-val';
          final x = _num(a['x']) * sx;
          var alpha = 1.0;
          if (isLineChart && isValue) {
            if (clampedProgress < 1.0) {
              alpha *= ((penTipX - x + 12) / 18).clamp(0.0, 1.0);
            }
            if (scrubOpacity > 0.0) {
              alpha *= (1.0 - scrubOpacity * 0.78).clamp(0.0, 1.0);
            }
          }
          if (alpha <= 0.01) break;
          final baseColor = isValue ? scheme.onSurface : scheme.outline;
          final tp = TextPainter(
            text: TextSpan(
              text: text,
              style: TextStyle(
                fontSize: isValue ? 10 : 9,
                color: baseColor.withValues(alpha: alpha),
                fontWeight: isValue ? FontWeight.w600 : FontWeight.normal,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          final anchor = a['text-anchor'] ?? '';
          final y = _num(a['y']) * sy;
          final dx = anchor == 'middle'
              ? -tp.width / 2
              : anchor == 'end'
                  ? -tp.width
                  : 0.0;
          tp.paint(
            canvas,
            Offset(
              (x + dx).clamp(0.0, math.max(0.0, size.width - tp.width)),
              y - tp.height / 2,
            ),
          );
          break;
      }
    }

    // Scrub 竖向细线 + 曲线上的 1.3× 高亮定位点。
    if (isLineChart && scrubSample != null && scrubOpacity > 0.01) {
      final accent = lineAccent ?? scheme.primary;
      final dot = p(scrubSample!.x, scrubSample!.y);
      final topLineY = 10.0 * sy;
      canvas.drawLine(
        Offset(dot.dx, topLineY),
        Offset(dot.dx, baseY),
        Paint()
          ..color = accent.withValues(alpha: 0.48 * scrubOpacity)
          ..strokeWidth = 1.0,
      );
      final dotR = 3.5 * ((sx + sy) / 2) * 1.3;
      canvas.drawCircle(
        dot,
        dotR * 1.65,
        Paint()..color = accent.withValues(alpha: 0.20 * scrubOpacity),
      );
      canvas.drawCircle(
        dot,
        dotR,
        Paint()..color = scheme.surface.withValues(alpha: scrubOpacity),
      );
      canvas.drawCircle(
        dot,
        dotR,
        Paint()
          ..color = accent.withValues(alpha: scrubOpacity)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2,
      );
    }
  }

  @override
  bool shouldRepaint(PaChartPainter old) =>
      old.svg != svg ||
      old.scheme != scheme ||
      old.lineProgress != lineProgress ||
      old.pulsePhase != pulsePhase ||
      old.scrubSample?.x != scrubSample?.x ||
      old.scrubSample?.y != scrubSample?.y ||
      old.scrubOpacity != scrubOpacity;
}

/// 一张图（高度取自 Web `paGrouped/paVBars/paLine` 的 h）。
///
/// 对折线图（[PaSvg.linePoints] 非空）启用 `ui-motion` #29 Line Draw + Scrub：
/// 首次入场画入 + 末点柔和脉冲 + 手指沿曲线横向拖动擦洗。
class PaChart extends StatefulWidget {
  const PaChart({super.key, required this.svg});

  final PaSvg svg;

  @override
  State<PaChart> createState() => _PaChartState();
}

class _PaChartState extends State<PaChart> with TickerProviderStateMixin {
  AnimationController? _drawCtrl;
  AnimationController? _pulseCtrl;
  AnimationController? _scrubFadeCtrl;

  double? _scrubViewX;
  double? _releaseStartX;
  bool _startedDraw = false;

  bool get _isLineChart => widget.svg.linePoints.length >= 2;

  @override
  void initState() {
    super.initState();
    if (_isLineChart) {
      _initLineControllers();
    }
  }

  void _initLineControllers() {
    _drawCtrl = AnimationController(vsync: this, duration: kLineDrawDuration)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed &&
            mounted &&
            context.motionOn &&
            _scrubViewX == null) {
          _pulseCtrl?.forward(from: 0.0);
        }
      });
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: kLinePulseCycleDuration * kLinePulseCycles,
    );
    _scrubFadeCtrl = AnimationController(
      vsync: this,
      duration: kLineScrubFadeDuration,
    )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && mounted) {
          setState(() {
            _scrubViewX = null;
            _releaseStartX = null;
          });
        }
      });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_isLineChart) return;
    if (!context.motionOn) {
      _drawCtrl?.value = 1.0;
      _pulseCtrl?.stop();
      _pulseCtrl?.value = 0.0;
      _startedDraw = true;
    } else if (!_startedDraw) {
      _startedDraw = true;
      _drawCtrl?.forward(from: 0.0);
    }
  }

  bool _sameLineData(PaSvg a, PaSvg b) {
    if (identical(a, b)) return true;
    if (a.aria != b.aria || a.height != b.height) return false;
    final pa = a.linePoints;
    final pb = b.linePoints;
    if (pa.length != pb.length) return false;
    for (var i = 0; i < pa.length; i++) {
      if (pa[i].x != pb[i].x ||
          pa[i].y != pb[i].y ||
          pa[i].value != pb[i].value ||
          pa[i].label != pb[i].label) {
        return false;
      }
    }
    return true;
  }

  @override
  void didUpdateWidget(covariant PaChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_isLineChart && _drawCtrl == null) {
      _initLineControllers();
    }
    if (!_isLineChart) {
      _drawCtrl?.stop();
      _pulseCtrl?.stop();
      _scrubFadeCtrl?.stop();
      return;
    }
    if (!_sameLineData(oldWidget.svg, widget.svg)) {
      _startedDraw = true;
      _scrubViewX = null;
      _releaseStartX = null;
      _scrubFadeCtrl?.value = 0.0;
      if (context.motionOn) {
        _pulseCtrl?.stop();
        _pulseCtrl?.value = 0.0;
        _drawCtrl?.forward(from: 0.0);
      } else {
        _drawCtrl?.value = 1.0;
      }
    }
  }

  @override
  void dispose() {
    _drawCtrl?.dispose();
    _pulseCtrl?.dispose();
    _scrubFadeCtrl?.dispose();
    super.dispose();
  }

  void _updateScrubFromLocalX(double localDx, double width) {
    if (!_isLineChart || width <= 0) return;
    final viewX = (localDx / width) * 320.0;
    final pts = widget.svg.linePoints;
    final clamped = viewX.clamp(pts.first.x, pts.last.x);
    _pulseCtrl?.stop();
    _pulseCtrl?.value = 0.0;
    _releaseStartX = null;
    if ((_scrubFadeCtrl?.value ?? 0.0) < 1.0) {
      _scrubFadeCtrl?.value = 1.0;
    }
    setState(() => _scrubViewX = clamped);
  }

  void _endScrub() {
    if (!_isLineChart || _scrubViewX == null) return;
    if (!context.motionOn) {
      _scrubFadeCtrl?.value = 0.0;
      setState(() {
        _scrubViewX = null;
        _releaseStartX = null;
      });
      return;
    }
    _releaseStartX = _scrubViewX;
    _scrubFadeCtrl?.reverse();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!_isLineChart) {
      return Semantics(
        label: widget.svg.aria,
        child: SizedBox(
          width: double.infinity,
          height: widget.svg.height.toDouble(),
          child: CustomPaint(
            painter: PaChartPainter(widget.svg, cs),
          ),
        ),
      );
    }

    final pts = widget.svg.linePoints;
    final listenable = Listenable.merge([
      _drawCtrl!,
      _pulseCtrl!,
      _scrubFadeCtrl!,
    ]);

    return Semantics(
      label: widget.svg.aria,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : 320.0;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            // 仅在横向拖动胜出后再启动擦洗，避免页面纵向滚动或误触时闪烁浮窗。
            onHorizontalDragStart: (d) =>
                _updateScrubFromLocalX(d.localPosition.dx, width),
            onHorizontalDragUpdate: (d) =>
                _updateScrubFromLocalX(d.localPosition.dx, width),
            onHorizontalDragEnd: (_) => _endScrub(),
            onHorizontalDragCancel: _endScrub,
            child: AnimatedBuilder(
              animation: listenable,
              builder: (context, _) {
                final progress = context.motionOn
                    ? Curves.easeOutCubic.transform(_drawCtrl!.value)
                    : 1.0;
                final pulseRaw = _pulseCtrl!.value;
                final pulsePhase =
                    (_pulseCtrl!.isAnimating && context.motionOn)
                        ? (pulseRaw * kLinePulseCycles) % 1.0
                        : 0.0;
                final scrubOpacity = Curves.easeOut.transform(
                  _scrubFadeCtrl!.value,
                );
                // 松手后定位点沿曲线柔滑回到末点，同时竖线与浮窗 200ms 淡出。
                double? effectiveViewX = _scrubViewX;
                if (_releaseStartX != null && scrubOpacity < 1.0) {
                  effectiveViewX = pts.last.x +
                      (_releaseStartX! - pts.last.x) * scrubOpacity;
                }
                final sample = effectiveViewX == null
                    ? null
                    : interpolateLineScrub(pts, effectiveViewX);

                return SizedBox(
                  width: double.infinity,
                  height: widget.svg.height.toDouble(),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: PaChartPainter(
                            widget.svg,
                            cs,
                            lineProgress: progress,
                            pulsePhase: pulsePhase,
                            scrubSample: sample,
                            scrubOpacity: scrubOpacity,
                          ),
                        ),
                      ),
                      if (sample != null && scrubOpacity > 0.01)
                        _ScrubBubble(
                          sample: sample,
                          opacity: scrubOpacity,
                          chartWidth: width,
                          scheme: cs,
                        ),
                    ],
                  ),
                );
              },
            ),
          );
        },
      ),
    );
  }
}

class _ScrubBubble extends StatelessWidget {
  const _ScrubBubble({
    required this.sample,
    required this.opacity,
    required this.chartWidth,
    required this.scheme,
  });

  final PaScrubSample sample;
  final double opacity;
  final double chartWidth;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    const bubbleW = 112.0;
    final rawLeft = (sample.x / 320.0) * chartWidth - bubbleW / 2;
    final maxLeft = math.max(0.0, chartWidth - bubbleW);
    final left = rawLeft.clamp(0.0, maxLeft).toDouble();
    return Positioned(
      key: const Key('pa_line_scrub_bubble'),
      left: left,
      top: -6,
      child: IgnorePointer(
        child: Opacity(
          opacity: opacity.clamp(0.0, 1.0),
          child: Container(
            width: bubbleW,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: scheme.inverseSurface,
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(end: sample.value),
              duration: context.motionOn
                  ? const Duration(milliseconds: 90)
                  : Duration.zero,
              curve: Curves.easeOutCubic,
              builder: (context, animatedVal, _) => Text(
                '${sample.label} · ${sample.formatValue(animatedVal)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: scheme.onInverseSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// `paDotRows` 点阵（颜色 / 白带逐日一个圆点）。
class PaDotMatrix extends StatelessWidget {
  const PaDotMatrix({super.key, required this.rows});

  final List<PaDotRow> rows;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final row in rows)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(children: [
              SizedBox(
                  width: 56,
                  child: Text(row.name,
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant))),
              Wrap(
                spacing: 5,
                children: [
                  for (final cell in row.cells)
                    Tooltip(
                      message: cell.tip,
                      child: Container(
                        width: 14,
                        height: 14,
                        decoration: BoxDecoration(
                          color: cell.hollow
                              ? Colors.transparent
                              : _colorOf(cell.color, cs),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: cell.hollow
                                ? cs.outlineVariant
                                : _colorOf(cell.color, cs),
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ]),
          ),
      ],
    );
  }
}
