/// C2 足迹点位页高德 3D 地图封装：
/// · 有高德 Key → 内嵌原生 `TextureMapView`（足迹序号 Marker + 停留点气泡 + 双指缩放/拖拽）；
/// · 通道不可用/高德初始化失败/Web 端 → 自动降级为 `fallbackBuilder`（自绘足迹点位画布）；
/// · 已退役连续折线与回放光点标记。
library;

import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/peer/map_cluster_motion.dart' show MapZoomScaleScope;
import '../../core/peer/peer_track_data.dart';
import '../../core/peer/peer_report_data.dart' show haversineMeters;
import '../../core/theme/tokens.dart';
import 'track_replay.dart';

class AmapTrackMapWidget extends StatefulWidget {
  const AmapTrackMapWidget({
    super.key,
    required this.side,
    this.focusedPoint,
    this.replayPosition,
    required this.pathColor,
    required this.fallbackBuilder,
    this.bottomOverlayInset = 8.0,
    this.onSnappedDistanceChanged,
    this.forceAndroidForTest,
  });

  final PeerTrackSide side;
  final ({double lat, double lng})? focusedPoint;
  final Color pathColor;
  final ReplayPoint? replayPosition;
  final WidgetBuilder fallbackBuilder;

  final double bottomOverlayInset;

  /// 原生高德轨迹贴合道路后回调重算后的路程（米）。
  final ValueChanged<double>? onSnappedDistanceChanged;

  @visibleForTesting
  final bool? forceAndroidForTest;

  @visibleForTesting
  static void resetKeyCacheForTest() =>
      _AmapTrackMapWidgetState._hasKeyFuture = null;

  @override
  State<AmapTrackMapWidget> createState() => _AmapTrackMapWidgetState();
}

class _AmapTrackMapWidgetState extends State<AmapTrackMapWidget> {
  static const MethodChannel _configChannel = MethodChannel(
    'cn.iepose.lovespace/amap_config',
  );
  static const String _viewType = 'cn.iepose.lovespace/amap_track_view';
  static Future<bool>? _hasKeyFuture;

  bool _useNativeMap = false;
  bool _mapFailed = false;
  bool _freeBrowse = false;
  MethodChannel? _viewChannel;
  final TransformationController _fallbackTransform =
      TransformationController();

  @override
  void initState() {
    super.initState();
    _checkNativeAvailability();
  }

  @override
  void dispose() {
    _viewChannel?.setMethodCallHandler(null);
    _fallbackTransform.dispose();
    super.dispose();
  }

  Future<void> _checkNativeAvailability() async {
    final isAndroid =
        widget.forceAndroidForTest ?? (!kIsWeb && Platform.isAndroid);
    if (!isAndroid) return;
    try {
      _hasKeyFuture ??= _configChannel
          .invokeMethod<bool>('hasApiKey')
          .then((v) => v == true)
          .catchError((_) => false);
      final ok = await _hasKeyFuture!;
      if (!mounted) return;
      if (ok && !_mapFailed) {
        setState(() => _useNativeMap = true);
      }
    } catch (_) {}
  }

  @override
  void didUpdateWidget(covariant AmapTrackMapWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_viewChannel != null) {
      if (oldWidget.side != widget.side) {
        _syncTrackData();
      }
      if (oldWidget.replayPosition != widget.replayPosition) _syncReplay();
      if (oldWidget.focusedPoint != widget.focusedPoint &&
          widget.focusedPoint != null) {
        _syncFocusPoint(widget.focusedPoint!);
      }
    }
  }

  (PeerTrackSide, Color, bool)? _trackPayloadKey;
  Map<String, Object?>? _trackPayload;

  Map<String, Object?> _buildTrackPayload(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final key = (widget.side, widget.pathColor, dark);
    if (_trackPayloadKey == key) return _trackPayload!;
    final markers = trackMapMarkers(widget.side);
    final spans = trackPolylineSpans(widget.side);
    // 今日多为稀疏触发点位（trigger 非空）时，连续段 spans 为空；
    // 非街区档且足迹 ≥2 时补绘按时间串联的虚线轨迹，让今日对象动线一目了然，
    // 同时保持连续段（实线）与稀疏段（虚线）的诚实语义区分。
    final sparseChrono = (!widget.side.isStreet &&
            spans.isEmpty &&
            markers.length >= 2)
        ? ([...markers]..sort((a, b) => a.point.ts.compareTo(b.point.ts)))
        : const <({PeerTrackPoint point, String label})>[];
    final latestTs = markers.isEmpty
        ? null
        : markers
            .map((m) => m.point.ts)
            .reduce((a, b) => a >= b ? a : b);
    _trackPayloadKey = key;
    return _trackPayload = <String, Object?>{
      'isStreet': widget.side.isStreet,
      'snapped': widget.side.snapped,
      'dark': dark,
      'pathColor': widget.pathColor.toARGB32(),
      'lines': [
        for (final line in spans)
          {
            'color': line.color(widget.pathColor).toARGB32().toSigned(32),
            'dashed': false,
            'points': [
              for (final p in line.points)
                {
                  'lat': p.lat,
                  'lng': p.lng,
                  'ts': p.ts,
                  'speed': p.speed ?? 0.0,
                },
            ],
          },
        if (sparseChrono.length >= 2)
          {
            'color': widget.pathColor
                .withValues(alpha: 0.78)
                .toARGB32()
                .toSigned(32),
            'dashed': true,
            'points': [
              for (final m in sparseChrono)
                {
                  'lat': m.point.lat,
                  'lng': m.point.lng,
                  'ts': m.point.ts,
                  'speed': m.point.speed ?? 0.0,
                },
            ],
          },
      ],
      'markers': [
        for (final marker in markers)
          <String, Object?>{
            'lat': marker.point.lat,
            'lng': marker.point.lng,
            'title': marker.label,
            'snippet': _hhmm(marker.point.ts),
            'isLatest': latestTs != null && marker.point.ts == latestTs,
          },
      ],
      'stays': [
        for (final s in widget.side.stays)
          <String, Object?>{
            'lat': s.lat,
            'lng': s.lng,
            'title': s.displayName,
            'snippet': _staySnippet(s),
          },
      ],
    };
  }

  String _staySnippet(PeerTrackStay s) {
    final mins = (s.durationSec / 60).round();
    final dur = mins >= 60
        ? '${mins ~/ 60}小时${mins % 60}分'
        : (mins > 0 ? '$mins分钟' : '短暂经过');
    final start = _hhmm(s.arrivedAt);
    final end = s.leftAt == null ? '至今' : _hhmm(s.leftAt!);
    return '停留 $dur · $start – $end';
  }

  String _hhmm(double ts) {
    final dt = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    return '${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}';
  }

  String? _lastSyncedPayloadJson;

  Future<void> _syncTrackData() async {
    final ch = _viewChannel;
    if (ch == null || !mounted) return;
    final payload = _buildTrackPayload(context);
    final sig = jsonEncode(payload);
    if (sig == _lastSyncedPayloadJson) return;
    try {
      await ch.invokeMethod('setTrackData', payload);
      _lastSyncedPayloadJson = sig;
      await _syncReplay();
    } catch (_) {}
  }

  Future<void> _syncReplay() async {
    final ch = _viewChannel;
    if (!mounted || ch == null) return;
    final p = widget.replayPosition;
    try {
      await ch.invokeMethod(
        'setReplayPosition',
        p == null ? null : {'lat': p.lat, 'lng': p.lng},
      );
    } catch (_) {}
  }

  Future<void> _syncFocusPoint(({double lat, double lng}) pt) async {
    final ch = _viewChannel;
    if (ch == null) return;
    try {
      await ch.invokeMethod('focusPoint', {'lat': pt.lat, 'lng': pt.lng});
    } catch (_) {}
  }

  Future<void> _recenter() async {
    setState(() => _freeBrowse = false);
    if (_useNativeMap && !_mapFailed && _viewChannel != null) {
      try {
        await _viewChannel!.invokeMethod('recenter');
      } catch (_) {}
    } else {
      _fallbackTransform.value = Matrix4.identity();
    }
  }

  void _onPlatformViewCreated(int viewId) {
    _lastSyncedPayloadJson = null;
    final ch = MethodChannel('${_viewType}_$viewId');
    _viewChannel = ch;
    ch.setMethodCallHandler((call) async {
      if (!mounted) return;
      switch (call.method) {
        case 'onUserDrag':
          if (!_freeBrowse) setState(() => _freeBrowse = true);
        case 'onTrackSnapped':
          final args = call.arguments;
          if (args is Map) {
            final dist = args['distanceM'];
            if (dist is num && dist.isFinite && dist > 0) {
              widget.onSnappedDistanceChanged?.call(dist.toDouble());
            }
          }
        case 'onMapError':
          String code = '';
          String callback = '';
          String message = '';
          final args = call.arguments;
          if (args is Map) {
            code = (args['code'] ?? '').toString();
            callback = (args['callback'] ?? '').toString();
            message = (args['message'] ?? '').toString();
          } else if (args != null) {
            message = args.toString();
          }
          debugPrint(
            '[amap-track] native map error (code=$code callback=$callback): $message -> fallback canvas',
          );
          setState(() {
            _mapFailed = true;
            _useNativeMap = false;
          });
      }
    });
    _syncTrackData();
    if (widget.focusedPoint != null) {
      _syncFocusPoint(widget.focusedPoint!);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final showNative = _useNativeMap && !_mapFailed;

    return Stack(
      children: [
        Positioned.fill(
          child: showNative
              ? AndroidView(
                  key: const Key('track-amap-view'),
                  viewType: _viewType,
                  creationParams: _buildTrackPayload(context),
                  creationParamsCodec: const StandardMessageCodec(),
                  gestureRecognizers:
                      const <Factory<OneSequenceGestureRecognizer>>{
                        Factory<OneSequenceGestureRecognizer>(
                          EagerGestureRecognizer.new,
                        ),
                      },
                  onPlatformViewCreated: _onPlatformViewCreated,
                )
              : InteractiveViewer(
                  transformationController: _fallbackTransform,
                  minScale: 1.0,
                  maxScale: 3.5,
                  onInteractionUpdate: (_) {
                    if (!_freeBrowse) setState(() => _freeBrowse = true);
                  },
                  child: ValueListenableBuilder<Matrix4>(
                    valueListenable: _fallbackTransform,
                    builder: (context, matrix, _) => MapZoomScaleScope(
                      scale: matrix.getMaxScaleOnAxis().clamp(1.0, 3.5),
                      child: widget.fallbackBuilder(context),
                    ),
                  ),
                ),
        ),
        if (_freeBrowse)
          Positioned(
            right: 8,
            bottom: widget.bottomOverlayInset,
            child: Container(
              decoration: BoxDecoration(
                color: theme.brightness == Brightness.dark
                    ? cs.surfaceContainerHigh.withValues(alpha: 0.94)
                    : cs.surface.withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(AppRadius.pill),
                border: Border.all(
                  color: cs.outline.withValues(alpha: 0.30),
                  width: 0.9,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.14),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Material(
                type: MaterialType.transparency,
                borderRadius: BorderRadius.circular(AppRadius.pill),
                child: InkWell(
                  key: const Key('track-recenter-btn'),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                  onTap: _recenter,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 7,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.my_location_rounded,
                          size: 14,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '回到足迹',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class TrackPolylineSpan {
  const TrackPolylineSpan(this.points, this.mode);

  final List<PeerTrackPoint> points;
  final String? mode;

  Color color(Color fallback) => switch (mode) {
    'walk' => const Color(0xff187663),
    'bike' => const Color(0xff8a5b13),
    'car' => const Color(0xff335ec4),
    _ => fallback,
  };
}

final _trackLines = Expando<List<TrackPolylineSpan>>();

List<TrackPolylineSpan> trackPolylineSpans(PeerTrackSide side) =>
    _trackLines[side] ??= _buildTrackPolylineSpans(side)
        .toList(growable: false);

Iterable<TrackPolylineSpan> _buildTrackPolylineSpans(PeerTrackSide side) sync* {
  final segments = side.transportSegments;
  String? modeBetween(PeerTrackPoint a, PeerTrackPoint b) {
    final mid = (a.ts + b.ts) / 2;
    for (final segment in segments) {
      if (segment.startTs <= mid && mid <= segment.endTs) {
        return segment.transport;
      }
    }
    return null;
  }

  for (final run in trackPresentation(side).runs) {
    if (run.length < 2) continue;
    var mode = modeBetween(run[0], run[1]);
    var points = [run.first];
    for (var i = 1; i < run.length - 1; i++) {
      final next = modeBetween(run[i], run[i + 1]);
      final corner = _roundCorner(run[i - 1], run[i], run[i + 1]).toList();
      if (next == mode) {
        points.addAll(corner);
      } else {
        final middle = corner.length ~/ 2;
        points.addAll(corner.take(middle + 1));
        yield TrackPolylineSpan(points, mode);
        points = corner.sublist(middle);
        mode = next;
      }
    }
    points.add(run.last);
    yield TrackPolylineSpan(points, mode);
  }
}

typedef TrackPresentation = ({
  List<List<PeerTrackPoint>> runs,
  List<PeerTrackPoint> singles,
});

final _trackPresentations = Expando<TrackPresentation>();

TrackPresentation trackPresentation(PeerTrackSide side) =>
    _trackPresentations[side] ??= _buildTrackPresentation(side);

TrackPresentation _buildTrackPresentation(PeerTrackSide side) {
  final runs = <List<PeerTrackPoint>>[];
  final singles = <PeerTrackPoint>[];
  if (side.hidden || side.isStreet || side.level == 'off') {
    return (runs: runs, singles: singles);
  }
  final geometry = side.continuousRuns;
  final raw = [...(side.points.isEmpty ? side.effectivePoints : side.points)]
    ..sort((a, b) => a.ts.compareTo(b.ts));
  var nextRaw = 0;
  for (final run in geometry) {
    while (nextRaw < raw.length && raw[nextRaw].ts < run.first.ts) {
      singles.add(raw[nextRaw++]);
    }
    final start = nextRaw;
    while (nextRaw < raw.length && raw[nextRaw].ts <= run.last.ts) {
      nextRaw++;
    }
    final samples = nextRaw == start ? run : raw.sublist(start, nextRaw);
    var group = <PeerTrackPoint>[];
    var displayIndex = 0;
    void finishGroup() {
      if (group.isEmpty) return;
      if (group.length == 1) {
        singles.add(group.single);
      } else {
        while (displayIndex < run.length &&
            run[displayIndex].ts < group.first.ts) {
          displayIndex++;
        }
        final from = displayIndex;
        while (displayIndex < run.length &&
            run[displayIndex].ts <= group.last.ts) {
          displayIndex++;
        }
        final display = run.sublist(from, displayIndex);
        runs.add([
          if (display.isEmpty || display.first.ts > group.first.ts) group.first,
          ...display,
          if (display.isEmpty || display.last.ts < group.last.ts) group.last,
        ]);
      }
      group = [];
    }

    for (var i = 0; i < samples.length; i++) {
      final point = samples[i];
      // 同一时刻的多个位置无法确定先后，全部保留为单点。
      final ambiguous = (i > 0 && samples[i - 1].ts == point.ts) ||
          (i + 1 < samples.length && samples[i + 1].ts == point.ts);
      if (ambiguous || point.trigger.isNotEmpty) {
        finishGroup();
        singles.add(point);
        continue;
      }
      if (group.isNotEmpty && _hasTrackGap(group.last, point, side.stays)) {
        finishGroup();
      }
      group.add(point);
    }
    finishGroup();
  }
  singles.addAll(raw.skip(nextRaw));
  return (runs: runs, singles: singles);
}

// Display-only gap rule. The data layer already breaks at trigger (C2) points
// and at gaps over 30 minutes; this decides only where the drawn line pauses.
const double _fastSpeedMps = 2.5;
const double _dataGapSec = 1800;
// Slow-context override: a sample that arrives late (stationary heartbeat,
// unlock lag) but whose straight-line speed from the previous sample is still
// within walking / slow movement is treated as "still moving".
const double _lateSampleMaxMps = 2.5;
const double _lateSampleMinMoveM = 50;

bool _hasTrackGap(
  PeerTrackPoint a,
  PeerTrackPoint b,
  List<PeerTrackStay> stays,
) {
  final gap = b.ts - a.ts;
  final aSpeed = a.speed;
  final bSpeed = b.speed;
  final fast =
      aSpeed != null &&
      bSpeed != null &&
      aSpeed >= _fastSpeedMps &&
      bSpeed >= _fastSpeedMps;
  // At least 30 s between normal moving uploads, even on the 15 s fix band.
  final movingLimit = fast ? 90 : 150;
  if (gap <= movingLimit) return false;
  if (gap > _dataGapSec) return true;
  if (!fast && aSpeed != null && bSpeed != null) {
    final moved = haversineMeters(a.lat, a.lng, b.lat, b.lng);
    final noise = math.max(
      _lateSampleMinMoveM,
      (a.acc ?? 0).abs() + (b.acc ?? 0).abs(),
    );
    if (moved >= noise && moved / gap <= _lateSampleMaxMps) return false;
  }
  if (aSpeed == null ||
      bSpeed == null ||
      aSpeed.abs() > 0.5 ||
      bSpeed.abs() > 0.5) {
    return true;
  }
  // Near-zero displacement: only a heartbeat inside one stay window keeps the
  // line; stationary heartbeats arrive every ~15.5 min, so the window is the
  // data-layer limit rather than exactly 15 min.
  return !stays.any(
    (stay) =>
        a.ts >= stay.arrivedAt &&
        (stay.leftAt == null || b.ts <= stay.leftAt!) &&
        haversineMeters(a.lat, a.lng, stay.lat, stay.lng) <= 80 &&
        haversineMeters(b.lat, b.lng, stay.lat, stay.lng) <= 80,
  );
}

typedef TrackMapMarker = ({PeerTrackPoint point, String label});

Iterable<TrackMapMarker> trackMapMarkers(PeerTrackSide side) sync* {
  final display = trackPresentation(side);
  for (final run in display.runs) {
    yield (point: run.first, label: '起点');
    yield (point: run.last, label: '终点');
  }
  for (final point in display.singles) {
    yield (
      point: point,
      label: point.trigger.isEmpty ? '定位点' : triggerLabelZh(point.trigger),
    );
  }
}

// Trim at most 10 m from each side of the corner. The quadratic lies
// inside the resulting control triangle, within 10 m of the original vertex.
Iterable<PeerTrackPoint> _roundCorner(
  PeerTrackPoint before,
  PeerTrackPoint corner,
  PeerTrackPoint after,
) sync* {
  final incoming = haversineMeters(
    before.lat,
    before.lng,
    corner.lat,
    corner.lng,
  );
  final outgoing = haversineMeters(
    corner.lat,
    corner.lng,
    after.lat,
    after.lng,
  );
  final latIn = corner.lat - before.lat;
  final lngIn = corner.lng - before.lng;
  final latOut = after.lat - corner.lat;
  final lngOut = after.lng - corner.lng;
  final straight =
      (latIn * lngOut - lngIn * latOut).abs() < 1e-14 &&
      latIn * latOut + lngIn * lngOut > 0;
  if (incoming < 0.1 || outgoing < 0.1 || straight) {
    yield corner;
    return;
  }
  final left = math.min(0.25, 10 / incoming);
  final right = math.min(0.25, 10 / outgoing);
  for (var step = 0; step <= 8; step++) {
    final t = step / 8;
    final a = (1 - t) * (1 - t) * left;
    final b = t * t * right;
    yield PeerTrackPoint(
      ts: corner.ts,
      lat:
          corner.lat +
          a * (before.lat - corner.lat) +
          b * (after.lat - corner.lat),
      lng:
          corner.lng +
          a * (before.lng - corner.lng) +
          b * (after.lng - corner.lng),
    );
  }
}
