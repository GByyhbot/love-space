/// 轨迹页签高德真地图封装（Android 接入高德 3D SDK PlatformView，
/// 缺 Key / 离线 / 加载失败 / 非 Android 自动优雅降级为既有自绘轨迹画布）。
///
/// 交互能力：
/// · 支持双指缩放与拖拽浏览；
/// · 手动拖拽进入自由浏览态，右下角浮出「回到轨迹」一键居中按钮；
/// · 精确模式画当日折线 + 可点停留点气泡（停留时长与到达–离开时间）；
/// · 仅街区模式只画停留点不画折线；
/// · 回放标记随时间轴 [replayPoint] 沿轨迹实时移动。
library;

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show Factory, kIsWeb;
import 'package:flutter/gestures.dart'
    show EagerGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/peer/peer_track_data.dart';
import '../../core/theme/tokens.dart';

/// 交通方式三档配色（深浅主题均清晰可读，且零背景模糊滤镜）。
Color transportModeColor(String mode, Brightness brightness) {
  final dark = brightness == Brightness.dark;
  return switch (mode) {
    'car' => dark ? const Color(0xFFFF7875) : const Color(0xFFD94E4E),
    'bike' => dark ? const Color(0xFFF0AD4E) : const Color(0xFFD98A1C),
    _ => dark ? const Color(0xFF52C98F) : const Color(0xFF2E9E6B),
  };
}

/// 按移动段索引或时间范围从展示线点列切片。
List<PeerTrackPoint> sliceSegmentPoints(
  List<PeerTrackPoint> pts,
  PeerTransportSegment seg,
) {
  if (pts.isEmpty) return const <PeerTrackPoint>[];
  final si = seg.pointStartIdx;
  final ei = seg.pointEndIdx;
  if (si != null && ei != null && pts.length >= 2) {
    final a = si.clamp(0, pts.length - 1);
    final b = ei.clamp(a, pts.length - 1);
    if (b > a) return pts.sublist(a, b + 1);
  }
  return [
    for (final p in pts)
      if (p.ts >= seg.startTs - 1e-3 && p.ts <= seg.endTs + 1e-3) p,
  ];
}

class AmapTrackMapWidget extends StatefulWidget {
  const AmapTrackMapWidget({
    super.key,
    required this.side,
    this.replayLat,
    this.replayLng,
    required this.pathColor,
    required this.fallbackBuilder,
    this.bottomOverlayInset = 8.0,
    this.forceAndroidForTest,
  });

  final PeerTrackSide side;
  final double? replayLat;
  final double? replayLng;
  final Color pathColor;
  final WidgetBuilder fallbackBuilder;

  /// 底部浮层占位（全屏态回放条在底下时，「回到轨迹」与图例要抬上去）。
  final double bottomOverlayInset;

  /// 测试覆盖：仅在 `flutter test`（Windows/Linux）绕过 `Platform.isAndroid` 判断。
  @visibleForTesting
  final bool? forceAndroidForTest;

  @visibleForTesting
  static void resetKeyCacheForTest() =>
      _AmapTrackMapWidgetState._hasKeyFuture = null;

  @override
  State<AmapTrackMapWidget> createState() => _AmapTrackMapWidgetState();
}

class _AmapTrackMapWidgetState extends State<AmapTrackMapWidget> {
  static const MethodChannel _configChannel =
      MethodChannel('cn.iepose.lovespace/amap_config');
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
    } catch (_) {
      // 通道不可用时保持自绘回退
    }
  }

  @override
  void didUpdateWidget(covariant AmapTrackMapWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_viewChannel != null) {
      if (oldWidget.side != widget.side) {
        _syncTrackData();
      }
      if (oldWidget.replayLat != widget.replayLat ||
          oldWidget.replayLng != widget.replayLng) {
        _syncReplayPosition();
      }
    }
  }

  Map<String, Object?> _buildTrackPayload(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final dark = brightness == Brightness.dark;
    final pts = widget.side.effectivePoints;
    final segs = widget.side.transportSegments;
    final polylines = <Map<String, Object?>>[];
    if (!widget.side.isStreet && segs.isNotEmpty && pts.length >= 2) {
      for (final s in segs) {
        final slice = sliceSegmentPoints(pts, s);
        if (slice.length < 2) continue;
        polylines.add(<String, Object?>{
          'color': transportModeColor(s.transport, brightness).toARGB32(),
          'points': [
            for (final p in slice)
              <String, Object?>{'lat': p.lat, 'lng': p.lng},
          ],
        });
      }
    }
    return <String, Object?>{
      'isStreet': widget.side.isStreet,
      'dark': dark,
      'pathColor': widget.pathColor.toARGB32(),
      if (polylines.isNotEmpty) 'polylines': polylines,
      'points': [
        for (final p in pts)
          <String, Object?>{
            'lat': p.lat,
            'lng': p.lng,
            'speed': p.speed,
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

  /// 上次下发给原生的 payload 签名：内容没变就绝不再 setTrackData。
  ///
  /// 原生的 setTrackData 里带 recenterCamera，重复下发会把用户拖/缩的视角
  /// 重置（进出全屏必踩的坑）。签名比对是治本的第一道闸。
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
    } catch (_) {}
  }

  Future<void> _syncReplayPosition() async {
    final ch = _viewChannel;
    if (ch == null) return;
    final lat = widget.replayLat;
    final lng = widget.replayLng;
    try {
      await ch.invokeMethod(
        'setReplayPosition',
        (lat == null || lng == null)
            ? null
            : <String, Object?>{'lat': lat, 'lng': lng},
      );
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
    _lastSyncedPayloadJson = null;   // 视图重建：必须重新下发一次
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
    _syncReplayPosition();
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
                  gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
                    Factory<OneSequenceGestureRecognizer>(
                        EagerGestureRecognizer.new),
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
        // 自由浏览态：右下角浮出「回到轨迹」一键居中按钮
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
                        horizontal: 12, vertical: 7),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.my_location_rounded,
                            size: 14, color: cs.primary),
                        const SizedBox(width: 4),
                        Text(
                          '回到轨迹',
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
