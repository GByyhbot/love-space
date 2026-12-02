import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/album/album_data.dart';
import '../../core/api/api_client.dart' as api;
import 'album_controller.dart' show albumPhotoRevisionProvider;
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';

/// 2.9.2 照片地图（规格 §3.2）。
///
/// · 入口：相册顶栏「地图」→ `context.push('/album/map')`（二级页，系统返回回相册）；
/// · 数据：`GET /api/photos/map` 服务端网格聚合（坐标已在服务端转 GCJ-02，端上零转换）；
/// · 空态文案照规格原句：「还没有带拍摄位置的照片」+ 说明只读 EXIF、不用轨迹代替；
/// · 点簇（count>1）→ 底部半屏网格（拍摄时间新→旧）→ 点图进现有查看器；
///   单点（count==1）→ 直进查看器；返回链 查看器 → 地图（簇列表保持）→ 相册。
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

class PhotoMapPage extends ConsumerStatefulWidget {
  const PhotoMapPage({super.key, this.album = ''});

  /// 进入时的主题相册（空 = 全部照片）。
  final String album;

  @override
  ConsumerState<PhotoMapPage> createState() => _PhotoMapPageState();
}

class _PhotoMapPageState extends ConsumerState<PhotoMapPage> {
  PhotoMapData? _data;
  String? _error;
  bool _loading = true;
  bool _nativeReady = false;
  String? _nativeError;
  MethodChannel? _channel;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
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
      final data = r.data is Map ? PhotoMapData.fromJson(r.data as Map) : const PhotoMapData();
      if (!mounted) return;
      setState(() {
        _data = data;
        _loading = false;
      });
      _pushClusters(data);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = api.errorDetail(e);
        _loading = false;
      });
    }
  }

  void _pushClusters(PhotoMapData data) {
    final ch = _channel;
    if (ch == null || !_nativeReady || data.clusters.isEmpty) return;
    ch.invokeMethod('setClusters', {
      'clusters': [
        for (final c in data.clusters)
          {
            'id': c.id,
            'lat': c.lat,
            'lng': c.lng,
            'count': c.count,
            'cover_id': c.coverId,
            'photo_ids': c.photoIds,
          },
      ],
      'fitBounds': data.bounds,
    });
  }

  /// 簇点击：单点直进查看器；多点先开底部网格。
  Future<void> _onClusterTap(String clusterId, List<String> photoIds) async {
    final photos = await _fetchPhotos(photoIds);
    if (!mounted) return;
    if (photos.isEmpty) return;
    if (photos.length == 1) {
      await _openViewer(photos, 0);
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _ClusterSheet(
        photos: photos,
        onTap: (i) {
          Navigator.of(context).pop();
          _openViewer(photos, i);
        },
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
    final total = _data?.totalWithGps ?? 0;
    return Scaffold(
      appBar: AppBar(
        title: Text('照片地图${total > 0 ? ' · $total 张' : ''}'),
        leading: const BackButton(),
      ),
      body: _loading
          ? Center(child: CircularProgressIndicator(color: cs.primary))
          : (_error != null && _data == null)
              ? _errorState(cs, theme)
              : (total == 0 ? _emptyState(cs, theme) : _mapBody(cs)),
    );
  }

  Widget _mapBody(ColorScheme cs) {
    // 无 Key / 原生不可用 → 友好提示，不白屏（规格 §3.2）
    if (_nativeError != null) {
      return _fallbackNote(cs);
    }
    if (!Platform.isAndroid) {
      return _fallbackNote(cs);
    }
    return Stack(children: [
      AndroidView(
        viewType: kPhotoMapViewType,
        creationParams: const <String, dynamic>{},
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: (id) {
          final ch = MethodChannel('${kPhotoMapViewType}_$id');
          ch.setMethodCallHandler((call) async {
            if (call.method == 'onMapReady') {
              setState(() => _nativeReady = true);
              final d = _data;
              if (d != null) _pushClusters(d);
            } else if (call.method == 'onClusterTap') {
              final args = (call.arguments as Map?) ?? const {};
              final cid = (args['clusterId'] ?? '').toString();
              final ids = (args['photoIds'] as List?)?.map((e) => e.toString()).toList() ??
                  const <String>[];
              _onClusterTap(cid, ids);
            } else if (call.method == 'onMapError') {
              setState(() => _nativeError = (call.arguments as Map?)?['code']?.toString() ?? 'error');
            }
            return null;
          });
          _channel = ch;
        },
      ),
      Positioned(
        right: 12,
        bottom: 12,
        child: FloatingActionButton.small(
          heroTag: 'photo-map-reload',
          tooltip: '重新加载',
          onPressed: _load,
          child: const Icon(Icons.refresh_rounded, size: 18),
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
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline),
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

/// 簇内照片半屏网格（拍摄时间新→旧，服务端已排序）。
class _ClusterSheet extends StatelessWidget {
  const _ClusterSheet({required this.photos, required this.onTap});

  final List<PhotoItem> photos;
  final void Function(int index) onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final h = MediaQuery.of(context).size.height;
    return Container(
      height: h * 0.5,
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
      ),
      child: Column(children: [
        const SizedBox(height: 10),
        Container(
          width: 36, height: 4,
          decoration: BoxDecoration(
              color: cs.outlineVariant, borderRadius: BorderRadius.circular(2)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: Row(children: [
            Text('这个位置有 ${photos.length} 张',
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
            const Spacer(),
            Text('按拍摄时间', style: theme.textTheme.labelSmall
                ?.copyWith(color: cs.outline)),
          ]),
        ),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, Spacing.pageBottom),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3, mainAxisSpacing: 6, crossAxisSpacing: 6),
            itemCount: photos.length,
            itemBuilder: (_, i) => GestureDetector(
              onTap: () => onTap(i),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  color: cs.surfaceContainerHighest,
                  child: Center(
                    child: Icon(Icons.image_outlined, size: 22, color: cs.outline),
                  ),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

/// 无位置照片空态（规格原句，不许改写；抽成独立 widget 便于 widget 测试）。
class PhotoMapEmptyState extends StatelessWidget {
  const PhotoMapEmptyState({super.key});

  static const title = '还没有带拍摄位置的照片';
  static const hint = '这里只用照片自身 EXIF 里的位置，不用定位轨迹代替。'
      '用「原图（保留位置）」上传相机照片，就会出现在地图上。';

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
