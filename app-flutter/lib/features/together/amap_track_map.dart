/// C2 足迹点位页高德 3D 地图封装：
/// · 有高德 Key → 内嵌原生 `TextureMapView`（足迹序号 Marker + 停留点气泡 + 双指缩放/拖拽）；
/// · 通道不可用/高德初始化失败/Web 端 → 自动降级为 `fallbackBuilder`（自绘足迹点位画布）；
/// · 已退役连续折线与回放光点标记。
library;

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/peer/peer_track_data.dart';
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
    this.forceAndroidForTest,
  });

  final PeerTrackSide side;
  final ({double lat, double lng})? focusedPoint;
  final Color pathColor;
  final ReplayPoint? replayPosition;
  final WidgetBuilder fallbackBuilder;

  final double bottomOverlayInset;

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

  Map<String, Object?> _buildTrackPayload(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final dark = brightness == Brightness.dark;
    final pts = widget.side.footprintPoints;
    final nodes = clusterFootprintPoints(
      pts,
      widget.side.stays,
    ).reversed.toList(growable: false);
    return <String, Object?>{
      'isStreet': widget.side.isStreet,
      'dark': dark,
      'pathColor': widget.pathColor.toARGB32(),
      'lines': [
        for (final line in trackPolylineSpans(widget.side))
          {
            'color': line.color(widget.pathColor).toARGB32().toSigned(32),
            'points': [
              for (final p in line.points) {'lat': p.lat, 'lng': p.lng},
            ],
          },
      ],
      'markers': [
        for (final n in nodes)
          <String, Object?>{
            'lat': n.lat,
            'lng': n.lng,
            'title': '#${n.orderIndex} ${n.displayPlace}',
            'snippet': '${_hhmm(n.startTs)} · ${triggerLabelZh(n.trigger)}',
          },
      ],
      'points': [
        for (final p in pts)
          <String, Object?>{'lat': p.lat, 'lng': p.lng, 'trigger': p.trigger},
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
                  child: widget.fallbackBuilder(context),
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

Iterable<TrackPolylineSpan> trackPolylineSpans(PeerTrackSide side) sync* {
  final segments = side.transportSegments;
  for (final run in side.continuousRuns) {
    var start = 0;
    String? mode;
    for (var i = 0; i < run.length - 1; i++) {
      final mid = (run[i].ts + run[i + 1].ts) / 2;
      String? next;
      for (final segment in segments) {
        if (segment.startTs <= mid && mid <= segment.endTs) {
          next = segment.transport;
          break;
        }
      }
      if (i > start && next != mode) {
        yield TrackPolylineSpan(run.sublist(start, i + 1), mode);
        start = i;
      }
      mode = next;
    }
    yield TrackPolylineSpan(run.sublist(start), mode);
  }
}
