import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class PlacePoint {
  const PlacePoint(this.lat, this.lng);

  final double lat;
  final double lng;

  static PlacePoint? parse(Object? value) {
    if (value == null) return null;
    if (value is Map) {
      final lat = value['lat'];
      final lng = value['lng'];
      if (lat is num && lng is num && lat.abs() <= 85 && lng.abs() <= 180 &&
          (lat != 0 || lng != 0)) {
        return PlacePoint(lat.toDouble(), lng.toDouble());
      }
    }
    throw const FormatException('无效地点');
  }

  Map<String, double> toJson() => {'lat': lat, 'lng': lng};
}

class PeerPlacePicker extends StatefulWidget {
  const PeerPlacePicker({super.key, required this.label, this.saved, this.center});

  final String label;
  final PlacePoint? saved;
  final PlacePoint? center;

  @override
  State<PeerPlacePicker> createState() => _PeerPlacePickerState();
}

class _PeerPlacePickerState extends State<PeerPlacePicker> {
  static const _view = 'cn.iepose.lovespace/amap_track_view';
  static const _config = MethodChannel('cn.iepose.lovespace/amap_config');
  MethodChannel? _channel;
  Timer? _timeout;
  bool _available = false;
  bool _ready = false;
  bool _failed = false;
  PlacePoint? _picked;

  @override
  void initState() {
    super.initState();
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    try {
      final ok = await _config.invokeMethod<bool>('hasApiKey')
          .timeout(const Duration(seconds: 5));
      if (!mounted) return;
      if (ok != true) return _fail();
      setState(() => _available = true);
      _timeout = Timer(const Duration(seconds: 12), _fail);
    } catch (_) {
      _fail();
    }
  }

  void _fail() {
    if (!mounted) return;
    _timeout?.cancel();
    _channel?.setMethodCallHandler(null);
    _channel = null;
    setState(() {
      _failed = true;
      _ready = false;
      _picked = null;
      _available = false;
    });
  }

  Future<void> _created(int id) async {
    if (!mounted || _failed) return;
    final channel = _channel = MethodChannel('${_view}_$id');
    void ready() {
      if (!mounted || channel != _channel) return;
      _timeout?.cancel();
      setState(() => _ready = true);
    }
    channel.setMethodCallHandler((call) async {
      if (!mounted || channel != _channel) return;
      if (call.method == 'onMapError') _fail();
      if (call.method == 'onPickerReady') ready();
      if (call.method == 'onPlacePicked' && _ready) {
        try {
          final point = PlacePoint.parse(call.arguments);
          setState(() => _picked = point);
        } on FormatException {
          setState(() => _picked = null);
        }
      }
    });
    try {
      if (await channel.invokeMethod<bool>('pickerReady') == true) ready();
    } catch (_) {
      if (channel == _channel) _fail();
    }
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final start = widget.saved ?? widget.center;
    final supported = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    return Scaffold(
      appBar: AppBar(title: Text('选择${widget.label}的位置')),
      body: !supported
          ? const Center(child: Text('请在安卓端使用地图选点'))
          : _failed
              ? Center(child: TextButton(
                  onPressed: () {
                    setState(() => _failed = false);
                    unawaited(_prepare());
                  },
                  child: const Text('地图加载失败，点此重试'),
                ))
              : Stack(alignment: Alignment.center, children: [
                  if (_available)
                    Positioned.fill(child: AndroidView(
                      viewType: _view,
                      creationParamsCodec: const StandardMessageCodec(),
                      creationParams: {
                        'pickPlace': true,
                        'saved': widget.saved != null,
                        ...?start?.toJson(),
                      },
                      onPlatformViewCreated: _created,
                      gestureRecognizers: const {
                        Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
                      },
                    )),
                  if (!_ready) const CircularProgressIndicator(),
                ]),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.all(16),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(_picked == null
              ? '拖动并缩放地图，轻点${widget.label}所在的位置'
              : '红色标记为所选位置，轻点地图可调整'),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _picked == null ? null : () => Navigator.pop(context, _picked),
            child: Text('保存为${widget.label}'),
          ),
        ]),
      ),
    );
  }
}
