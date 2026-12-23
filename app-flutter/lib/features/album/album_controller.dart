/// 相册页状态与控制器（条目 5 · 段 A）。
/// · 照片走 GET `/api/photos?album=<id>`（服务端筛选，避免整表 join）；
/// · 分类走 GET /api/records?kind=album&limit=200；
/// · 两视图（按相册分类 / 按时间月份分组）共用同一份 photos，切视图不重拉；
/// · 状态挂 keepAlive Notifier（IndexedStack 常驻，切 tab 不丢筛选）；
/// · SSE other 且相册 tab 激活 → reset 重拉（对齐 Web refresh）。
library;

import 'dart:async';
import '../../core/album/album_lock_service.dart';
import 'package:dio/dio.dart' show Response;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// 3.x：StateProvider 移到 legacy 入口（官方保留兼容，行为不变）
import 'package:flutter_riverpod/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/album/album_data.dart';
import '../auth/auth_state.dart';

/// 2.9.6 当前登录用户 id（供直传照片删除权限判定，测试可独立 override）。
final albumCurrentUserIdProvider = Provider<String>((ref) {
  ref.watch(authProvider);
  return ref.watch(authProvider.notifier).me?.user.id ?? '';
});

/// 2.9.6 照片删除版本号：删除成功后递增，通知照片地图页等订阅方即时刷新。
final albumPhotoRevisionProvider = StateProvider<int>((ref) => 0);

enum AlbumView { byAlbum, byTime }

const Object _unset = Object();

class AlbumState {
  const AlbumState({
    this.photos = const [],
    this.videos = const [],
    this.items = const [],
    this.albums = const [],
    this.selectedAlbum = '', // 空=全部照片
    this.view = AlbumView.byAlbum,
    this.coverPickAlbum = '', // 选图态目标相册（''=未在选图；D 段搭载项）
    this.loading = false,
    this.skeleton = false,
    this.error,
    this.nextCursor,
    this.hasMore = false,
    this.total = 0,
    this.loadingMore = false,
    this.loadMoreError,
    this.gridColumns = 3,
    this.recordMeta = const {},
  });
  /// 仅照片（当前筛选下，服务端 /api/photos?album= 已筛）——查看器数据集
  /// （口径：视频不进照片查看器，翻页只走照片）。
  final List<PhotoItem> photos;
  /// 全部视频（不按相册筛；条目自带 album 归属，客户端 videosForAlbum 筛）。
  final List<PhotoItem> videos;
  /// 网格展示列表 = 照片 + 当前相册视频，统一日期排序（mergePhotoVideo）。
  final List<PhotoItem> items;
  final List<AlbumInfo> albums;
  final String selectedAlbum;
  final AlbumView view;
  final String coverPickAlbum;
  final bool loading;
  final bool skeleton; // 首屏骨架（仅首次拉取）
  final String? error;

  /// 2.9.7 视图绑定排序口径：按时间视图固定拍摄时间（taken），按相册分类保持上传时间（upload）。
  AlbumSort get sort =>
      view == AlbumView.byTime ? AlbumSort.taken : AlbumSort.upload;

  /// 2.9.2 分页游标（服务端不透明串）；null = 没有下一页。
  final String? nextCursor;
  final bool hasMore;
  final int total;
  final bool loadingMore;
  /// 2.9.8 触底分页失败信息（独立于首屏 error，供尾行就地重试）。
  final String? loadMoreError;
  /// 2.9.8 网格列数（仅允许 3 或 4）。
  final int gridColumns;
  /// 2.9.6 记录级权限元数据缓存（recordId → author / albumOnly）。
  final Map<String, AlbumRecordMeta> recordMeta;

  AlbumState copyWith({
    List<PhotoItem>? photos,
    List<PhotoItem>? videos,
    List<PhotoItem>? items,
    List<AlbumInfo>? albums,
    String? selectedAlbum,
    AlbumView? view,
    String? coverPickAlbum,
    bool? loading,
    bool? skeleton,
    String? error,
    Object? nextCursor = _unset,
    bool? hasMore,
    int? total,
    bool? loadingMore,
    String? loadMoreError,
    int? gridColumns,
    Map<String, AlbumRecordMeta>? recordMeta,
  }) =>
      AlbumState(
        photos: photos ?? this.photos,
        videos: videos ?? this.videos,
        items: items ?? this.items,
        albums: albums ?? this.albums,
        selectedAlbum: selectedAlbum ?? this.selectedAlbum,
        view: view ?? this.view,
        coverPickAlbum: coverPickAlbum ?? this.coverPickAlbum,
        loading: loading ?? this.loading,
        skeleton: skeleton ?? this.skeleton,
        error: error,
        nextCursor: identical(nextCursor, _unset)
            ? this.nextCursor
            : nextCursor as String?,
        hasMore: hasMore ?? this.hasMore,
        total: total ?? this.total,
        loadingMore: loadingMore ?? this.loadingMore,
        loadMoreError: loadMoreError,
        gridColumns: gridColumns ?? this.gridColumns,
        recordMeta: recordMeta ?? this.recordMeta,
      );
}

class AlbumController extends Notifier<AlbumState> {
  static const String gridColsPrefKey = 'album_grid_cols';

  bool _disposed = false;
  bool _loaded = false;
  bool _skeletonSeen = false;
  /// 请求代次：快速连点分类 chips 时旧响应不得写 state（时光页 QA4 同款坑）
  int _reqSeq = 0;
  final Map<String, Future<AlbumRecordMeta?>> _metaInflight = {};

  @override
  AlbumState build() {
    ref.watch(api.sessionScopeProvider);
    ++_reqSeq;
    _disposed = false;
    _loaded = false;
    _skeletonSeen = false;
    _metaInflight.clear();
    ref.listen(albumLockProvider, (_, locks) {
      if (_disposed || state.selectedAlbum.isEmpty) return;
      final album = state.albums.where((a) => a.id == state.selectedAlbum).firstOrNull;
      if (album != null && !locks.isUnlocked(album.lockMode)) {
        // 同步撤下网格并使旧分页响应失效，不依赖网络成功。
        unawaited(selectAlbum(''));
      }
    });
    ref.onDispose(() => _disposed = true);
    return const AlbumState();
  }

  /// 2.9.8 读取并恢复网格列数（3 ↔ 4，异常静默回落 3）。
  Future<void> initGridColumns() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getInt(gridColsPrefKey);
      if (!_disposed && (saved == 3 || saved == 4) && state.gridColumns != saved) {
        state = state.copyWith(
          gridColumns: saved,
          error: state.error,
          nextCursor: state.nextCursor,
          loadMoreError: state.loadMoreError,
        );
      }
    } catch (_) {
      // 持久化不可用时保持默认 3 列
    }
  }

  /// 2.9.8 切换 3 / 4 列密度并持久化。
  Future<void> toggleGridColumns() async {
    if (_disposed) return;
    final next = state.gridColumns == 3 ? 4 : 3;
    state = state.copyWith(
      gridColumns: next,
      error: state.error,
      nextCursor: state.nextCursor,
      loadMoreError: state.loadMoreError,
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(gridColsPrefKey, next);
    } catch (_) {
      // 写入失败不影响当前内存态切换
    }
  }

  /// 进入页面初始化（换号/首次进页拉首屏）
  Future<void> bootstrap() async {
    if (!_loaded) await load();
  }

  PhotoPage _photoPage(Response<dynamic> response) {
    final data = api.readPayload<Object>(response);
    if (data is! List && !(data is Map && data['items'] is List)) {
      throw const FormatException('照片列表格式异常');
    }
    return parsePhotoPage(data);
  }

  /// 拉取照片 + 视频 + 分类（reset=true 用于筛选变更/SSE 重拉）。
  /// D 段：视频走 GET /api/records?kind=post&media_type=video（服务端遍历
  /// 序列化 media 筛 video/*，B-① 口径），不按 album 筛——客户端按 body.album
  /// 归属本地筛（/api/records 无 album 参数）。
  Future<void> load() async {
    if (_disposed) return;
    final seq = ++_reqSeq;
    final album = state.selectedAlbum; // 捕获本次筛选，防 await 期间被改
    final sort = state.sort;
    state = state.copyWith(
        loading: true,
        loadingMore: false,
        error: null,
        loadMoreError: null,
        skeleton: !_skeletonSeen);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final photosR = await dio.get('/api/photos', queryParameters: {
        if (album.isNotEmpty) 'album': album,
        'sort': sort.wire,
        'limit': 60, // 2.9.2 分页首屏（paged 形态）
      });
      if (_disposed || seq != _reqSeq) return;
      final page = _photoPage(photosR);
      final albumsR = await api.allRecordPages(dio,
          queryParameters: {'kind': 'album', 'limit': 200});
      if (_disposed || seq != _reqSeq) return;
      final albums = parseAlbumRecords(api.readPayload<List>(albumsR));
      final selected = albums.where((a) => a.id == album).firstOrNull;
      if (selected != null && !ref.read(albumLockProvider).isUnlocked(selected.lockMode)) {
        state = state.copyWith(albums: albums);
        await selectAlbum('');
        return;
      }
      final videosR = await api.allRecordPages(dio, queryParameters: {
        'kind': 'post',
        'media_type': 'video',
        'include_album_only': 'true',
        'limit': 1000,
      });
      if (_disposed || seq != _reqSeq) return; // 旧响应失效
      if (selected != null && !ref.read(albumLockProvider).isUnlocked(selected.lockMode)) {
        await selectAlbum('');
        return;
      }
      final photos = page.items;
      final videos = parseVideos(api.readPayload<List>(videosR));
      final lockedIds = {
        for (final a in albums)
          if (a.isLocked) a.id,
      };
      _loaded = true;
      _skeletonSeen = true;
      state = state.copyWith(
        photos: photos,
        videos: videos,
        albums: albums,
        items: mergePhotoVideo(
          photos,
          videosForAlbum(videos, album, hiddenAlbums: lockedIds),
          sort: sort,
        ),
        nextCursor: page.nextCursor,
        hasMore: page.hasMore,
        total: page.total,
        loading: false,
        skeleton: false,
        loadingMore: false,
      );
    } catch (e) {
      if (!_disposed && seq == _reqSeq) {
        _skeletonSeen = true;
        state = state.copyWith(loading: false, skeleton: false,
            error: api.errorDetail(e));
      }
    }
  }

  /// 2.9.7/2.9.8 触底加载下一页：按视图固定口径追加照片（失败只写 loadMoreError，不盖首屏）。
  Future<void> loadMore() async {
    if (_disposed || state.loading || state.loadingMore || !state.hasMore) return;
    final cursor = state.nextCursor;
    if (cursor == null || cursor.isEmpty) return;
    final seq = _reqSeq;
    final album = state.selectedAlbum;
    final sort = state.sort;
    final existing = state.photos;
    state = state.copyWith(
      loadingMore: true,
      error: state.error,
      nextCursor: state.nextCursor,
      loadMoreError: null,
    );
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/photos', queryParameters: {
        if (album.isNotEmpty) 'album': album,
        'sort': sort.wire,
        'limit': 60,
        'cursor': cursor,
      });
      if (_disposed || seq != _reqSeq || state.sort != sort) return;
      final page = _photoPage(r);
      final seen = {for (final p in existing) p.id};
      final appended = [
        ...existing,
        for (final p in page.items)
          if (seen.add(p.id)) p,
      ];
      final lockedIds = {
        for (final a in state.albums)
          if (a.isLocked) a.id,
      };
      state = state.copyWith(
        photos: appended,
        items: mergePhotoVideo(
          appended,
          videosForAlbum(state.videos, album, hiddenAlbums: lockedIds),
          sort: sort,
        ),
        nextCursor: page.nextCursor,
        hasMore: page.hasMore,
        total: page.total,
        loadingMore: false,
        loadMoreError: null,
      );
    } catch (e) {
      if (!_disposed && seq == _reqSeq) {
        state = state.copyWith(
          loadingMore: false,
          error: state.error,
          nextCursor: state.nextCursor,
          loadMoreError: api.errorDetail(e),
        );
      }
    }
  }

  // 先撤下旧网格，尤其是从已解锁相册返回全部时，不能等待联网成功。
  void _changeAlbum(String id, {bool picking = false}) {
    final cover = picking ? id : '';
    if (state.selectedAlbum == id) {
      state = state.copyWith(coverPickAlbum: cover);
      return;
    }
    _loaded = false;
    state = state.copyWith(
      selectedAlbum: id,
      coverPickAlbum: cover,
      photos: const [],
      videos: const [],
      items: const [],
      nextCursor: null,
      hasMore: false,
      total: 0,
      recordMeta: const {},
    );
  }

  /// 切换相册筛选（空=全部照片）→ reset 重拉；同时退出选图态（换相册即取消）。
  Future<void> selectAlbum(String id) async {
    if (_disposed || state.selectedAlbum == id) return;
    _changeAlbum(id);
    await load();
  }

  /// 切换视图（按相册分类 / 按时间）：保持相册筛选、按视图固定排序口径重拉；
  /// 退出选图态（换视图即取消，不误设）。
  Future<void> setView(AlbumView view) async {
    if (_disposed || state.view == view) return;
    state = state.copyWith(view: view, coverPickAlbum: '');
    await load();
  }

  /// SSE other（相册 tab 激活时由页面调用）：reset 重拉
  Future<void> resetOnSseOther() async {
    if (_loaded) await load();
  }

  /// 分类 chip 显示名（空=全部照片）
  String albumTitle(String id) {
    if (id.isEmpty) return '全部照片';
    for (final a in state.albums) {
      if (a.id == id) return a.title;
    }
    return '相册';
  }

  // ── 段 C · 增删改与封面 ──────────────────────────────────────
  // 后端契约（app/main.py）：clean_body 只留 permitted 字段且**不合并**旧 body，
  // 故编辑/设封面必须以服务器原始 body 为底合并后 PUT 全量（回填铁律）；
  // DELETE album 服务端自动清掉引用该相册的记录的 body.album（软删）。
  // 全部方法返回 null=成功，否则为错误文案。

  /// 新建相册：POST kind='album'，title 必填，可选 lockMode（普通 / 共享加密 / 个人私密）。
  /// 成功后重拉分类列表（新 chip 出现）。返回 null=成功。
  Future<String?> createAlbum(
    String title, {
    AlbumLockMode lockMode = AlbumLockMode.none,
  }) async {
    final t = title.trim();
    if (t.isEmpty) return '相册名称不能为空';
    if (_disposed) return null;
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.post('/api/records', data: {
        'kind': 'album',
        'body': {
          'title': t,
          if (lockMode.isLocked) 'lock_mode': lockMode.wire,
        },
      });
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '创建失败，请重试';
      }
      await _reloadAlbums(); // 新相册入列表，chip 立即出现
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  /// 切换相册加密类型（普通 / 共享加密 / 个人私密），严格走回填铁律并重拉照片与相册。
  Future<String?> setAlbumLockMode(String id, AlbumLockMode lockMode) async {
    if (_disposed) return null;
    final original = await _fetchAlbumBody(id);
    if (original == null) return '相册不存在或已删除';
    final body = mergeAlbumBody(original, {'lock_mode': lockMode.wire});
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.put('/api/records/$id', data: {
        'kind': 'album',
        'base_body': original,
        'body': body,
      });
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '保存失败，请重试';
      }
      await load();
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  /// 拉取单条记录原始 body（回填铁律的底）。失败/不存在返回 null。
  Future<Map<String, dynamic>?> _fetchAlbumBody(String id) async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/records/$id');
      if (r.data is Map) {
        final body = (r.data as Map)['body'];
        if (body is Map) {
          return Map<String, dynamic>.from(body.cast<String, dynamic>());
        }
      }
    } catch (_) {
      // 404 / 网络异常：交由调用方判空
    }
    return null;
  }

  /// 相册改名：GET 原始 body → 以底合并 {title} → PUT 全量。
  /// 回填铁律：未知字段与封面（body.media）一律原样带回。
  Future<String?> renameAlbum(String id, String title) async {
    final t = title.trim();
    if (t.isEmpty) return '相册名称不能为空';
    if (_disposed) return null;
    final original = await _fetchAlbumBody(id);
    if (original == null) return '相册不存在或已删除';
    final body = mergeAlbumBody(original, {'title': t});
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.put('/api/records/$id', data: {
        'kind': 'album',
        'base_body': original,
        'body': body,
      });
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '保存失败，请重试';
      }
      await _reloadAlbums();
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  /// 设封面：把 [mid] 置到 body.media[0]（方案③）。
  /// 回填铁律：保留 media 中其余元素（若有）与全部未知字段；[mid] 为空则清空封面。
  Future<String?> setCover(String id, String mid) async {
    if (_disposed) return null;
    final original = await _fetchAlbumBody(id);
    if (original == null) return '相册不存在或已删除';
    final oldMedia = List<String>.from(
        ((original['media'] as List?) ?? [])
            .whereType<dynamic>()
            .map((e) => e.toString()));
    final m = mid.trim();
    if (m.isEmpty) {
      oldMedia.clear(); // 清空封面（无封面回退）
    } else {
      oldMedia.removeWhere((x) => x == m); // 若已在尾部则先移除，避免重复
      oldMedia.insert(0, m); // 置顶为封面
    }
    final body = mergeAlbumBody(original, {'media': oldMedia});
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.put('/api/records/$id', data: {
        'kind': 'album',
        'base_body': original,
        'body': body,
      });
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '设置封面失败，请重试';
      }
      await _reloadAlbums();
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  /// 删除相册：DELETE（软删，服务端自动清掉引用该相册的记录的归属）。
  /// 客户端删后切回「全部照片」视图并重拉（照片仍在，归属已清）。
  Future<String?> deleteAlbum(String id) async {
    if (_disposed) return null;
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.delete('/api/records/$id');
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '删除失败，请重试';
      }
      // 切回全部照片（selectedAlbum=''）后整页重拉：photos 全量回显、
      // albums 自动剔除已删相册（load 同时拉分类）。
      if (!_disposed) _changeAlbum('');
      await load();
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  // ── 段 D · 选图态设封面（搭载项）───────────────────────────────
  // 相册卡「⋯」→「设为封面」：切到该相册并进入选图态；网格顶部横幅提示
  // 「点一张设为封面」；点照片即设、返回/取消/换相册/换视图一律不误设。
  // 视频瓦片在选图态不可点（封面须为照片，AlbumCoverTile 按图片渲染）。

  /// 进入选图态：切到 [albumId] 相册并标记选图。
  Future<void> startCoverPick(String albumId) async {
    if (albumId.isEmpty || _disposed) return;
    _changeAlbum(albumId, picking: true);
    await load();
  }

  /// 退出选图态（返回/取消/设完即退）：不改封面。
  void cancelCoverPick() {
    if (_disposed || state.coverPickAlbum.isEmpty) return;
    state = state.copyWith(
      coverPickAlbum: '',
      error: state.error,
      nextCursor: state.nextCursor,
      loadMoreError: state.loadMoreError,
    );
  }

  /// 选图态点中一张照片：设为该相册封面并退出选图态（复用 setCover 回填铁律）。
  /// 返回 null=成功。
  Future<String?> pickCover(String mid) async {
    final albumId = state.coverPickAlbum;
    if (albumId.isEmpty) return '当前不在选图状态';
    final err = await setCover(albumId, mid);
    cancelCoverPick();
    return err;
  }

  /// 仅重拉分类列表（新建/改名/设封面后刷新 chip 与封面，不重拉照片）。
  Future<void> _reloadAlbums() async {
    final seq = _reqSeq;
    if (_disposed) return;
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await api.allRecordPages(dio,
          queryParameters: {'kind': 'album', 'limit': 200});
      if (!_disposed && seq == _reqSeq) {
        state = state.copyWith(
          albums: parseAlbumRecords(api.readPayload<List>(r)),
          error: state.error,
          nextCursor: state.nextCursor,
          loadMoreError: state.loadMoreError,
        );
      }
    } catch (_) {
      // 分类刷新失败不阻断主流程：下次 load 自然会重拉
    }
  }

  // ── 2.9.6 · 相册直传照片软删（复用记录 DELETE 与回收站链路）──────────────

  /// 懒加载并缓存单张照片所属记录的元数据（判断 album_only 与作者）。
  Future<AlbumRecordMeta?> ensureRecordMeta(String recordId) {
    if (_disposed || recordId.isEmpty) return Future.value(null);
    final cached = state.recordMeta[recordId];
    if (cached != null) return Future.value(cached);
    final session = ref.read(api.sessionScopeProvider);
    final inflight = _metaInflight[recordId];
    if (inflight != null) return inflight;
    final fut = () async {
      try {
        final dio = await ref.read(api.dioProvider.future);
        final r = await dio.get('/api/records/$recordId');
        if (r.statusCode == 200 && r.data is Map) {
          final meta = AlbumRecordMeta.fromRecordJson(
              (r.data as Map).cast<String, dynamic>());
          if (!_disposed && session == ref.read(api.sessionScopeProvider) &&
              meta.recordId.isNotEmpty) {
            state = state.copyWith(
              error: state.error,
              nextCursor: state.nextCursor,
              loadMoreError: state.loadMoreError,
              recordMeta: {...state.recordMeta, recordId: meta},
            );
            return meta;
          }
        }
      } catch (_) {
        // 不可见 / 已删 / 网络异常：不暴露删除入口
      } finally {
        if (!_disposed && session == ref.read(api.sessionScopeProvider)) {
          _metaInflight.remove(recordId);
        }
      }
      return null;
    }();
    _metaInflight[recordId] = fut;
    return fut;
  }

  /// 软删相册直传照片所属记录（DELETE /api/records/{rid} → 进回收站，可恢复）。
  /// 仅允许删除 album_only=true 且作者本人的记录（服务端亦校验 403）。
  /// 删除后立即从列表/计数剔除并递增 albumPhotoRevisionProvider（同步照片地图），再重拉。
  Future<String?> deleteAlbumOnlyPhoto(String recordId) async {
    if (_disposed || recordId.isEmpty) return null;
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.delete('/api/records/$recordId');
      final err = api.writeResponseError(r);
      if (err != null) return err;
      if (_disposed) return null;
      final nextPhotos =
          state.photos.where((p) => p.recordId != recordId).toList();
      final nextVideos =
          state.videos.where((p) => p.recordId != recordId).toList();
      final removedCount = state.photos.length - nextPhotos.length;
      final nextMeta = Map<String, AlbumRecordMeta>.from(state.recordMeta)
        ..remove(recordId);
      final lockedIds = {
        for (final a in state.albums)
          if (a.isLocked) a.id,
      };
      state = state.copyWith(
        photos: nextPhotos,
        videos: nextVideos,
        items: mergePhotoVideo(
            nextPhotos,
            videosForAlbum(nextVideos, state.selectedAlbum,
                hiddenAlbums: lockedIds),
            sort: state.sort),
        total: (state.total - removedCount).clamp(0, 1 << 30),
        recordMeta: nextMeta,
      );
      ref.read(albumPhotoRevisionProvider.notifier).state++;
      await load();
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }
}

final albumControllerProvider =
    NotifierProvider<AlbumController, AlbumState>(AlbumController.new);

/// 查看器当前页索引（条目 5 · 段 B）：查看器翻页时写入，网格页监听后
/// **在查看器仍打开时预滚动**到该照片位置——保证 pop 时 Hero 飞回的
/// 目标缩略图已在视口内（否则 Hero 找不到目标会退化淡出、闪黑/跳图）。
/// 索引按「当前筛选下的 photos 列表」计，与网格数据源一致。
final albumViewerIndexProvider = StateProvider<int>((ref) => 0);
