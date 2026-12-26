import '../../../features/shell/glass_page_scaffold.dart';
import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/album/album_data.dart';
import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider, mediaUrl;
import '../../core/theme/glass_tokens.dart' show glassModalBarrier;
import '../../core/theme/motion.dart';
import '../../core/together/trip.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/apple_ui.dart' show AppleSheetContainer;
import 'album_privacy_gate.dart';
import 'album_controller.dart' show albumPhotoRevisionProvider;

/// B1 照片地图（合并补令一裁定：小米相册式缩略图标记 + 真实坐标锚定 + 缩放联动）。
///
/// · 入口：相册顶栏「地图」→ `context.push('/album/map')`（二级页，系统返回回相册）；
/// · 数据：`GET /api/photos/map` 服务端网格聚合（坐标已在服务端转 GCJ-02，端上零转换）；
/// · 缩放：监听原生 `onCameraIdle` 按实时视野与 `zoom` 重载聚合，告别固定 `zoom=4`；
/// · 簇弹层：`PhotoClusterSheet` 展示真实 `.preview.jpg` 缩略图，点图直接 `context.push`
///   打开查看器并保留弹层上下文（返回链：查看器 → 簇弹层 → 地图 → 相册）。
const kPhotoMapViewType = 'cn.iepose.lovespace/amap_photo_map_view';

/// 簇模型（服务端返回结构的 Dart 侧投影）。
class PhotoCluster {
  const PhotoCluster({
    required this.id,
    required this.lat,
    required this.lng,
    required this.count,
    required this.coverId,
    required this.photoIds,
  });

  final String id;
  final double lat;
  final double lng;
  final int count;
  final String coverId;
  final List<String> photoIds;

  factory PhotoCluster.fromJson(Map j) => PhotoCluster(
        id: (j['id'] ?? '').toString(),
        lat: (j['lat'] as num?)?.toDouble() ?? 0,
        lng: (j['lng'] as num?)?.toDouble() ?? 0,
        count: (j['count'] as num?)?.toInt() ?? 1,
        coverId: (j['cover_id'] ?? '').toString(),
        photoIds: (j['photo_ids'] as List?)?.map((e) => e.toString()).toList() ??
            const [],
      );
}

/// 地图响应投影。
class PhotoMapData {
  const PhotoMapData({
    this.totalWithGps = 0,
    this.bounds,
    this.clusters = const [],
  });

  final int totalWithGps;
  final Map<String, double>? bounds;
  final List<PhotoCluster> clusters;

  factory PhotoMapData.fromJson(Map j) {
    final b = j['bounds'];
    return PhotoMapData(
      totalWithGps: (j['total_with_gps'] as num?)?.toInt() ?? 0,
      bounds: b is Map
          ? {
              for (final k in ['min_lat', 'max_lat', 'min_lng', 'max_lng'])
                if (b[k] is num) k: (b[k] as num).toDouble(),
            }
          : null,
      clusters: (j['clusters'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => PhotoCluster.fromJson(e))
          .toList(),
    );
  }
}

class TravelPins {
  TravelPins(List<Trip> trips) {
    for (final trip in trips) {
      for (final stop in trip.ofType('stop')) {
        final lat = stop['lat'], lng = stop['lng'];
        if (stop['done'] != true || lat is! num || lng is! num ||
            !lat.isFinite || !lng.isFinite || lat.abs() > 90 || lng.abs() > 180) {
          continue;
        }
        final key = 'stop:${lat.toDouble()}:${lng.toDouble()}';
        (visits[key] ??= []).add({
          'key': key, 'lat': lat, 'lng': lng, 'name': stop['name'],
          'tripId': trip.id, 'trip': trip.title,
          'date': tripDate(trip.date(stop['day'])),
        });
      }
    }
  }

  final visits = <String, List<TripData>>{};

  Map<String, double>? bounds(Map<String, double>? photos) {
    final box = <String, double>{...?photos};
    for (final group in visits.values) {
      for (final axis in ['lat', 'lng']) {
        final n = (group.first[axis] as num).toDouble();
        if (n < (box['min_$axis'] ?? double.infinity)) box['min_$axis'] = n;
        if (n > (box['max_$axis'] ?? double.negativeInfinity)) box['max_$axis'] = n;
      }
    }
    return box.isEmpty ? null : box;
  }
}

class PhotoMapPage extends ConsumerStatefulWidget {
  const PhotoMapPage({super.key, this.album = '', this.showTrips = false});

  final bool showTrips;

  /// 进入时的主题相册（空 = 全部照片）。
  final String album;

  @override
  ConsumerState<PhotoMapPage> createState() => _PhotoMapPageState();
}

class _PhotoMapPageState extends ConsumerState<PhotoMapPage> {
  PhotoMapData? _data;
  int _overviewTotal = 0;
  String? _error;
  bool _loading = true;
  bool _nativeReady = false;
  String? _nativeError;
  MethodChannel? _channel;
  String _lastViewportKey = '';
  int _vpSeq = 0;
  int _pushSeq = 0;
  int _viewId = 0;
  Map<String, double>? _overviewBounds;
  ProviderSubscription<AsyncValue<List<Trip>>>? _subscription;
  TravelPins _pins = TravelPins(const []);
  bool _showTrips = false;
  bool _waiting = false;
  bool _tripError = false;

  void _toggleTrips(bool enabled) {
    _subscription?.close();
    _subscription = null;
    setState(() {
      _showTrips = enabled;
      _waiting = enabled;
      _tripError = false;
      _pins = TravelPins(const []);
    });
    if (!enabled) {
      _refit();
      return;
    }
    _subscription = ref.listenManual(tripsProvider, (_, next) {
      if (!mounted || !_showTrips) return;
      setState(() {
        _waiting = next.isLoading;
        _tripError = next.hasError;
        _pins = TravelPins(next.asData?.value ?? const []);
      });
      _refit();
    }, fireImmediately: true);
  }

  void _detachMap() {
    _pushSeq++;
    _viewId++;
    _channel?.setMethodCallHandler(null);
    _channel = null;
    _nativeReady = false;
  }

  void _refit() {
    if (!_loading && _overviewTotal == 0 && _pins.visits.isEmpty) {
      _vpSeq++;
      _detachMap();
      return;
    }
    final data = _data;
    if (!_loading && data != null) unawaited(_pushClusters(data, fitCamera: true));
  }

  Future<void> _openStops(String? key) async {
    final stops = key == null
        ? _pins.visits.values.expand((v) => v).toList()
        : _pins.visits[key] ?? const <TripData>[];
    if (stops.isEmpty) return;
    final id = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: Colors.transparent,
      barrierColor: glassModalBarrier(Theme.of(context).brightness),
      builder: (ctx) => AppleSheetContainer(
        title: key == null ? '共同旅行足迹' : '在这里的旅记',
        subtitle: '共 ${stops.length} 次到访',
        maxHeightFactor: 0.65,
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: stops.length,
          itemBuilder: (_, i) {
            final stop = stops[i];
            return ListTile(
              leading: const Icon(Icons.place, color: Colors.blue),
              title: Text(stop['name']),
              subtitle: Text("${stop['trip']} · ${stop['date']}"),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.pop(ctx, stop['tripId']),
            );
          },
        ),
      ),
    );
    if (mounted && id != null) await context.push('/together/trips/$id');
  }

  @override
  void initState() {
    super.initState();
    if (widget.showTrips && widget.album.isEmpty) _toggleTrips(true);
    _load();
  }

  Future<({String base, Map<String, String> headers})> _mediaContext() async {
    var base = '';
    var headers = const <String, String>{};
    try {
      base = await ref.read(chatBaseProvider.future);
    } catch (_) {}
    try {
      headers = await ref.read(mediaCookieHeadersProvider.future);
    } catch (_) {}
    return (base: base, headers: headers);
  }

  /// 首次加载 / 点击重整按钮：拉取全貌并自动 fitBounds 聚焦。
  Future<void> _load() async {
    final request = ++_vpSeq;
    _detachMap();
    _nativeError = null;
    _lastViewportKey = '';
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/photos/map', queryParameters: {
        if (widget.album.isNotEmpty) 'album': widget.album,
        'zoom': 4,
      });
      final data =
          r.data is Map ? PhotoMapData.fromJson(r.data as Map) : const PhotoMapData();
      if (!mounted || request != _vpSeq) return;
      setState(() {
        _overviewBounds = data.bounds;
        _data = data;
        _overviewTotal = data.totalWithGps;
        _loading = false;
      });
      await _pushClusters(data, fitCamera: true);
    } catch (e) {
      if (!mounted || request != _vpSeq) return;
      setState(() {
        _data = null;
        _overviewTotal = 0;
        _error = api.errorDetail(e);
        _loading = false;
      });
    }
  }

  /// 响应高德相机缩放/平移空闲回调，按实时视口与 zoom 重新请求聚类（不动相机）。
  Future<void> _onCameraIdle(Map args) async {
    final zoom = (args['zoom'] as num?)?.toDouble();
    final minLat = (args['minLat'] as num?)?.toDouble();
    final maxLat = (args['maxLat'] as num?)?.toDouble();
    final minLng = (args['minLng'] as num?)?.toDouble();
    final maxLng = (args['maxLng'] as num?)?.toDouble();
    if (zoom == null ||
        minLat == null ||
        maxLat == null ||
        minLng == null ||
        maxLng == null) {
      return;
    }
    final z = (zoom * 100).round() / 100;
    final key = '${z.toStringAsFixed(1)}:'
        '${minLat.toStringAsFixed(3)}:${maxLat.toStringAsFixed(3)}:'
        '${minLng.toStringAsFixed(3)}:${maxLng.toStringAsFixed(3)}';
    if (key == _lastViewportKey) return;
    _lastViewportKey = key;
    final seq = ++_vpSeq;

    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/photos/map', queryParameters: {
        if (widget.album.isNotEmpty) 'album': widget.album,
        'zoom': z,
        'min_lat': minLat,
        'max_lat': maxLat,
        'min_lng': minLng,
        'max_lng': maxLng,
      });
      if (!mounted || seq != _vpSeq) return;
      final data =
          r.data is Map ? PhotoMapData.fromJson(r.data as Map) : const PhotoMapData();
      setState(() {
        _data = data;
      });
      await _pushClusters(data, fitCamera: false);
    } catch (_) {
      // 视野刷新瞬断保留当前地图已有标记，不把整页推回错误态
    }
  }

  Future<void> _pushClusters(PhotoMapData data, {required bool fitCamera}) async {
    final ch = _channel;
    if (ch == null || !_nativeReady) return;
    final seq = ++_pushSeq;
    final ctx = await _mediaContext();
    if (!mounted || seq != _pushSeq || ch != _channel) return;
    final bounds = _pins.bounds(_overviewBounds);
    await ch.invokeMethod('setClusters', {
      'headers': ctx.headers,
      'clusters': [
        for (final c in data.clusters)
          {
            'id': c.id,
            'lat': c.lat,
            'lng': c.lng,
            'count': c.count,
            'cover_id': c.coverId,
            'thumb_url': c.coverId.isNotEmpty ? mediaUrl(ctx.base, c.coverId) : '',
            'photo_ids': c.photoIds,
          },
      ],
      'stops': [
        for (final group in _pins.visits.values)
          {for (final k in ['key', 'lat', 'lng']) k: group.first[k]},
      ],
      if (fitCamera && bounds != null) 'fitBounds': bounds,
    });
  }

  /// 簇点击：单点直进查看器；多点开底部缩略图网格并保持弹层不消失。
  Future<void> _onClusterTap(String clusterId, List<String> photoIds) async {
    final photos = await _fetchPhotos(photoIds);
    if (!mounted || photos.isEmpty) return;
    if (photos.length == 1) {
      await _openViewer(photos, 0);
      return;
    }
    final albumId = widget.album;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: Colors.transparent,
      barrierColor: glassModalBarrier(Theme.of(context).brightness),
      builder: (_) => AlbumPrivacyGate(
        albumId: albumId,
        child: PhotoClusterSheet(
          photos: photos,
          onTap: (i) => _openViewer(photos, i),
        ),
      ),
    );
  }

  /// 簇内取图：`POST /api/photos/by-ids`（服务端按拍摄时间新→旧返回）。
  Future<List<PhotoItem>> _fetchPhotos(List<String> ids) async {
    if (ids.isEmpty) return const [];
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.post('/api/photos/by-ids', data: {'ids': ids});
      final list = r.data;
      if (list is List) {
        return [
          for (final e in list)
            if (e is Map) PhotoItem.fromJson(e.cast<String, dynamic>()),
        ];
      }
    } catch (_) {}
    return const [];
  }

  Future<void> _openViewer(List<PhotoItem> photos, int index) async {
    await context.push('/album/viewer', extra: {
      'photos': photos,
      'index': index,
      'albumId': widget.album,
    });
  }

  @override
  Widget build(BuildContext context) {
    // 2.9.6 删除相册直传照片后即时重载地图点位（删了不许留点）
    ref.listen(albumPhotoRevisionProvider, (prev, next) {
      if (prev != null && prev != next && mounted) {
        _load();
      }
    });
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final shownTotal = _overviewTotal > 0 ? _overviewTotal : (_data?.totalWithGps ?? 0);
    return GlassPageScaffold(
      actions: [
        if (widget.album.isEmpty)
          IconButton(
            tooltip: _showTrips ? '隐藏旅行足迹' : '显示旅行足迹',
            icon: Icon(_showTrips ? Icons.place : Icons.place_outlined,
                color: _showTrips ? Colors.blue : null),
            onPressed: () => _toggleTrips(!_showTrips),
          ),
      ],
      title: '照片地图${shownTotal > 0 ? ' · $shownTotal 张' : ''}',
      body: _loading
          ? Padding(
              padding: EdgeInsets.only(top: glassPageTopInset(context)),
              child:
                  Center(child: CircularProgressIndicator(color: cs.primary)),
            )
          : (_error != null && _data == null)
              ? _errorState(cs, theme)
              : Stack(children: [
                  Positioned.fill(child: _overviewTotal == 0 && _pins.visits.isEmpty
                      ? _emptyState(cs, theme) : _mapBody(cs)),
                  if (_showTrips)
                    Positioned(
                      top: glassPageTopInset(context) + 8,
                      left: 12,
                      right: 12,
                      child: Center(child: ActionChip(
                        avatar: const Icon(Icons.place, color: Colors.blue),
                        label: Text(_waiting ? '正在读取足迹…'
                            : _tripError ? '足迹加载失败，点此重试'
                            : _pins.visits.isEmpty ? '暂无带坐标的已到访地点'
                            : '已到访 ${_pins.visits.length} 处 · 查看旅记'),
                        onPressed: _tripError ? () => ref.invalidate(tripsProvider)
                            : _pins.visits.isEmpty ? null : () => _openStops(null),
                      )),
                    ),
                ]),
    );
  }

  @override
  void dispose() {
    _subscription?.close();
    _channel?.setMethodCallHandler(null);
    _channel = null;
    super.dispose();
  }

  Widget _mapBody(ColorScheme cs) {
    if (_nativeError != null || !Platform.isAndroid) {
      return _fallbackNote(cs);
    }
    final viewId = _viewId;
    return Stack(children: [
      AndroidView(
        key: ValueKey(viewId),
        viewType: kPhotoMapViewType,
        creationParams: const <String, dynamic>{},
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: (id) {
          if (!mounted || viewId != _viewId) return;
          final ch = MethodChannel('${kPhotoMapViewType}_$id');
          ch.setMethodCallHandler((call) async {
            if (!mounted || ch != _channel) return null;
            if (call.method == 'onMapReady') {
              setState(() => _nativeReady = true);
              final d = _data;
              if (d != null) await _pushClusters(d, fitCamera: true);
            } else if (call.method == 'onCameraIdle') {
              final args = (call.arguments as Map?) ?? const {};
              unawaited(_onCameraIdle(args));
            } else if (call.method == 'onStopTap') {
              unawaited(_openStops(call.arguments as String));
            } else if (call.method == 'onClusterTap') {
              final args = (call.arguments as Map?) ?? const {};
              final cid = (args['clusterId'] ?? '').toString();
              final ids = (args['photoIds'] as List?)?.map((e) => e.toString()).toList() ??
                  const <String>[];
              unawaited(_onClusterTap(cid, ids));
            } else if (call.method == 'onMapError') {
              setState(() => _nativeError =
                  (call.arguments as Map?)?['code']?.toString() ?? 'error');
            }
            return null;
          });
          _channel = ch;
        },
      ),
      Positioned(
        right: 12,
        bottom: 12 + MediaQuery.paddingOf(context).bottom,
        child: FloatingActionButton.small(
          heroTag: 'photo-map-reload',
          tooltip: '全景并刷新',
          onPressed: _load,
          child: const Icon(Icons.my_location_rounded, size: 18),
        ),
      ),
    ]);
  }

  Widget _fallbackNote(ColorScheme cs) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.map_outlined, size: 40, color: cs.outline),
          const SizedBox(height: 12),
          Text('地图暂时打不开', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text('照片位置仍在，可在相册里按时间浏览。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              textAlign: TextAlign.center),
        ]),
      ),
    );
  }

  Widget _emptyState(ColorScheme cs, ThemeData theme) => const PhotoMapEmptyState();

  Widget _errorState(ColorScheme cs, ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.cloud_off_rounded, size: 40, color: cs.error),
          const SizedBox(height: 12),
          Text('照片位置没拉下来', style: AppType.title(theme)),
          const SizedBox(height: 6),
          Text(_error ?? '请稍后重试',
              style: AppType.caption(theme), textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton.tonal(onPressed: _load, child: const Text('重试')),
        ]),
      ),
    );
  }
}

/// 簇内照片半屏网格（拍摄时间新→旧，服务端已排序；渲染真实 .preview.jpg 缩略图）。
class PhotoClusterSheet extends ConsumerWidget {
  const PhotoClusterSheet({
    super.key,
    required this.photos,
    required this.onTap,
  });

  final List<PhotoItem> photos;
  final void Function(int index) onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final base = ref.watch(chatBaseProvider).value ?? '';
    final headers = ref.watch(mediaCookieHeadersProvider).value ?? const <String, String>{};
    return AppleSheetContainer(
      maxHeightFactor: 0.52,
      title: '这个位置有 ${photos.length} 张',
      subtitle: '按拍摄时间',
      padding: const EdgeInsets.fromLTRB(12, 0, 12, Spacing.pageBottom),
      child: GridView.builder(
        padding: const EdgeInsets.only(top: 4),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3, mainAxisSpacing: 6, crossAxisSpacing: 6),
        itemCount: photos.length,
        itemBuilder: (_, i) {
          final item = photos[i];
          return GestureDetector(
            onTap: () => onTap(i),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: CachedNetworkImage(
                imageUrl: mediaUrl(base, item.id),
                httpHeaders: headers,
                memCacheWidth:
                    (MediaQuery.sizeOf(context).width / 3 *
                            MediaQuery.devicePixelRatioOf(context))
                        .round()
                        .clamp(180, 540),
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                fadeInDuration: Motion.base,
                placeholder: (_, _) => Container(color: cs.surfaceContainerHighest),
                errorWidget: (_, _, _) => Container(
                  color: cs.surfaceContainerHighest,
                  alignment: Alignment.center,
                  child: Icon(Icons.broken_image_outlined,
                      size: 22, color: cs.outline),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 无位置照片空态（保留既有 title / hint 前缀，同步 2.9.4+ MediaStore 口径）。
class PhotoMapEmptyState extends StatelessWidget {
  const PhotoMapEmptyState({super.key});

  static const title = '还没有带拍摄位置的照片';
  static const hint = '这里只用照片自身 EXIF 里的位置，不用定位轨迹代替。'
      '拍摄带位置信息的照片并从手机原相册上传，就会出现在地图上。';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.photo_camera_outlined, size: 44, color: cs.outline),
          const SizedBox(height: Spacing.md),
          Text(title, style: AppType.title(theme)),
          const SizedBox(height: Spacing.gap),
          Text(hint, style: AppType.caption(theme), textAlign: TextAlign.center),
        ]),
      ),
    );
  }
}
