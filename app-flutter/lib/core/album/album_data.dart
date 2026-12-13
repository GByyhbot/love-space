/// 相册页数据层纯函数（条目 5 · 段 A，可单测）。
/// 契约（app/main.py:1689-1721 实读 / static/app.js:947-965 对照）：
/// · GET `/api/photos?album=<id>` → 只从 kind='post' 的 body.media 收集、
///   只 image/%、按记录 created 倒序、同一 mid 只留首次出现；
///   返回 {id,name,mime,owner,status,preview,record_id,date,caption}。
/// · 相册分类 = GET /api/records?kind=album 的记录（body.title 必填）。
/// · 两种视图：按相册分类（chips 筛选）/ 按时间（date 的 yyyy-MM 分组，
///   key 倒序、组内 date 倒序；无 date 归「还没有填日期」）。
library;

import '../api/json_number.dart';

/// 所属记录权限/直传元数据（2.9.6 相册直传长按删除用，GET /api/records/{rid} 懒加载）。
class AlbumRecordMeta {
  const AlbumRecordMeta({
    required this.recordId,
    required this.author,
    required this.albumOnly,
    this.mediaCount = 1,
  });

  final String recordId;
  final String author;
  final bool albumOnly;
  final int mediaCount;

  bool canDeleteBy(String myUserId) =>
      albumOnly && myUserId.isNotEmpty && author == myUserId;

  factory AlbumRecordMeta.fromRecordJson(Map<String, dynamic> j) {
    final body = j['body'] is Map ? j['body'] as Map : const <String, dynamic>{};
    final media = body['media'] is List ? body['media'] as List : const <dynamic>[];
    return AlbumRecordMeta(
      recordId: (j['id'] ?? '').toString(),
      author: (j['author'] ?? '').toString(),
      albumOnly: body['album_only'] == true,
      mediaCount: media.length,
    );
  }
}

/// 纯逻辑裁定：仅「相册直传（album_only=true）且作者本人」在相册内暴露删除入口；
/// 正式动态照片与对方直传照片一律不暴露删除入口。
bool canDeleteAlbumPhoto(AlbumRecordMeta? meta, String myUserId) =>
    meta != null && meta.canDeleteBy(myUserId);

/// 一张照片（/api/photos 返回项）。
/// D 段起本模型也承载视频条目（mime=video/*，网格同一瓦片槽位渲染）：
/// · [album] 仅视频条目有值（来自记录 body.album，客户端按它筛相册）；
///   照片由服务端 /api/photos?album= 筛好，恒为空串；
/// · [preview] 视频条目无意义（瓦片走 /media/{mid}?poster=true 首帧）。
/// 2.9.2 相册排序口径（规格 §2.1）：
/// · [upload] 严格按**上传时间**新→旧（锚点是 media.created，绝不偷用拍摄时间/body.date）；
/// · [taken]  按**拍摄时间**新→旧，无拍摄时间的沉底、组内按上传时间新→旧。
enum AlbumSort {
  upload,
  taken;

  String get wire => this == AlbumSort.taken ? 'taken' : 'upload';
}

class PhotoItem {
  const PhotoItem({
    required this.id,
    this.name = '',
    this.mime = '',
    this.status = '',
    this.preview = '',
    this.recordId = '',
    this.date = '',
    this.caption = '',
    this.album = '',
    this.created = 0,
    this.takenAt,
    this.hasGps = false,
  });

  final String id;
  final String name;
  final String mime;
  final String status;
  final String preview;
  final String recordId;
  final String date; // post 的 body.date（发生日 yyyy-MM-dd）
  final String caption; // post 的 body.content
  final String album; // 视频条目的归属相册（body.album）；照片恒为 ''

  /// media.created（Unix 秒）——**上传时间**，排序锚点（规格裁定 3）。
  final double created;

  /// EXIF 拍摄时间（Unix 秒）；null = 无拍摄时间（截图/转发图/视频）。
  final double? takenAt;

  /// 是否有 EXIF GPS（地图入口用；坐标只在服务端转 GCJ-02）。
  final bool hasGps;

  bool get isVideo => mime.startsWith('video/');

  factory PhotoItem.fromJson(Map<String, dynamic> j) => PhotoItem(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        mime: (j['mime'] ?? '').toString(),
        status: (j['status'] ?? '').toString(),
        preview: (j['preview'] ?? '').toString(),
        recordId: (j['record_id'] ?? '').toString(),
        date: (j['date'] ?? '').toString(),
        caption: (j['caption'] ?? '').toString(),
        album: (j['album'] ?? '').toString(),
        created: jsonNumber(j['created'])?.toDouble() ?? 0,
        takenAt: jsonNumber(j['taken_at'])?.toDouble(),
        hasGps: j['has_gps'] == true,
      );
}

/// 加密相册类型：
/// · [none]     普通相册（公开可见，进「全部照片」「按时间」「照片地图」）；
/// · [shared]   共享加密相册（双人可见入口、共用一套共享密码，隐藏于全部照片/地图）；
/// · [personal] 个人私密相册（仅创建者可见入口与内容、独立个人密码，隐藏于全部照片/地图）。
enum AlbumLockMode {
  none,
  shared,
  personal;

  String get wire => switch (this) {
        AlbumLockMode.none => 'none',
        AlbumLockMode.shared => 'shared',
        AlbumLockMode.personal => 'personal',
      };

  String get label => switch (this) {
        AlbumLockMode.none => '普通相册',
        AlbumLockMode.shared => '共享加密',
        AlbumLockMode.personal => '个人私密',
      };

  String get scopeTitle => switch (this) {
        AlbumLockMode.none => '普通相册',
        AlbumLockMode.shared => '共享加密相册',
        AlbumLockMode.personal => '个人私密相册',
      };

  bool get isLocked => this != AlbumLockMode.none;

  static AlbumLockMode fromWire(Object? raw) {
    final s = (raw ?? '').toString().trim().toLowerCase();
    return switch (s) {
      'shared' => AlbumLockMode.shared,
      'personal' => AlbumLockMode.personal,
      _ => AlbumLockMode.none,
    };
  }
}

/// 相册分类（kind='album' 记录）
/// · [title] 来自 body.title（必填）；
/// · [cover] 来自 body.media[0]（封面照片 mid，方案③：mid 存于 body.media[0]）；
///   空串表示尚未设置封面（UI 走占位回退）；
/// · [lockMode] 来自 body.lock_mode（none / shared / personal）。
class AlbumInfo {
  const AlbumInfo({
    required this.id,
    this.title = '',
    this.cover = '',
    this.lockMode = AlbumLockMode.none,
    this.author = '',
  });
  final String id;
  final String title;
  final String cover;
  final AlbumLockMode lockMode;
  final String author;

  bool get isLocked => lockMode.isLocked;
  bool get isSharedLocked => lockMode == AlbumLockMode.shared;
  bool get isPersonal => lockMode == AlbumLockMode.personal;

  factory AlbumInfo.fromRecord(Map<String, dynamic> j) {
    final body = (j['body'] ?? {}) as Map;
    final media = (body['media'] ?? []) as List?;
    final cover = media != null && media.isNotEmpty
        ? media.first.toString()
        : '';
    return AlbumInfo(
      id: (j['id'] ?? '').toString(),
      title: (body['title'] ?? '').toString(),
      cover: cover,
      lockMode: AlbumLockMode.fromWire(body['lock_mode']),
      author: (j['author'] ?? '').toString(),
    );
  }
}

/// 相册编辑回填铁律（与时光段二 C buildEditBody 同语义）：
/// 编辑/设封面提交的 body **必须以服务器拉到的原始 body 为底**逐键复制
/// （含客户端不建模的字段、permitted 集内的未知字段），只覆盖实际改动的字段。
/// 服务端 clean_body 只留 permitted 字段且不合并旧 body，故客户端必须自行合并——
/// 绝不按字段表拼装新 body（那会丢掉未知字段）。
Map<String, dynamic> mergeAlbumBody(
    Map<String, dynamic> original, Map<String, dynamic> changes) {
  final body = <String, dynamic>{...original}; // 深拷贝顶层：未知字段全部存活
  body.addAll(changes); // 只覆盖实际改动的字段
  return body;
}

/// 解析照片列表（畸形条目容错跳过，绝不抛异常）
/// 2.9.2 分页响应（`paged=1` 形态）：{items, next_cursor, has_more, total}。
class PhotoPage {
  const PhotoPage({this.items = const [], this.nextCursor, this.hasMore = false, this.total = 0});
  final List<PhotoItem> items;
  final String? nextCursor;
  final bool hasMore;
  final int total;
}

/// 兼容两种响应：老形态 List（limit=0 全量）与新形态 {items,...}。
PhotoPage parsePhotoPage(Object? data) {
  if (data is List) {
    final items = parsePhotos(data);
    return PhotoPage(items: items, total: items.length);
  }
  if (data is Map) {
    final items = parsePhotos(data['items']);
    return PhotoPage(
      items: items,
      nextCursor: (data['next_cursor'] as String?)?.trim().isEmpty ?? true
          ? null
          : data['next_cursor'] as String,
      hasMore: data['has_more'] == true,
      total: jsonNumber(data['total'])?.toInt() ?? items.length,
    );
  }
  return const PhotoPage();
}

List<PhotoItem> parsePhotos(Object? data) {
  if (data is! List) return const [];
  final out = <PhotoItem>[];
  for (final e in data) {
    if (e is Map) {
      final p = PhotoItem.fromJson(e.cast<String, dynamic>());
      if (p.id.isNotEmpty) out.add(p);
    }
  }
  return out;
}

/// 解析相册分类（kind=album 记录；丢弃 id/标题为空的条目）
List<AlbumInfo> parseAlbumRecords(Object? data) {
  if (data is! List) return const [];
  final out = <AlbumInfo>[];
  for (final e in data) {
    if (e is Map) {
      final a = AlbumInfo.fromRecord(e.cast<String, dynamic>());
      if (a.id.isNotEmpty && a.title.isNotEmpty) out.add(a);
    }
  }
  return out;
}

/// 月份分组单元
class PhotoMonthGroup {
  const PhotoMonthGroup({required this.key, required this.label, required this.photos});
  final String key; // yyyy-MM 或 ''（无日期）
  final String label;
  final List<PhotoItem> photos;
}

/// 2.9.2：月份分组支持两种口径（规格 §2.2）。
///
/// · [AlbumSort.upload]：月份取 **created**（上传时间）的 yyyy-MM，组内 created 倒序。
///   修掉旧实现用 body.date 分组、导致 album_only 无 body.date 的图沉底到「还没有填日期」的 bug。
/// · [AlbumSort.taken]：月份取 **takenAt**（拍摄时间）的 yyyy-MM，组内 takenAt 倒序、
///   无拍摄时间的沉到末尾「无拍摄时间」组（组内仍按上传时间新→旧）。
List<PhotoMonthGroup> groupPhotosByMonth(List<PhotoItem> photos,
    {AlbumSort sort = AlbumSort.upload}) {
  final buckets = <String, List<PhotoItem>>{};
  for (final p in photos) {
    final key = sort == AlbumSort.taken ? _monthKeyOfEpoch(p.takenAt) : _monthKeyOfEpoch(p.created);
    buckets.putIfAbsent(key, () => <PhotoItem>[]).add(p);
  }
  final keys = buckets.keys.toList()
    ..sort((a, b) {
      if (a.isEmpty) return 1;
      if (b.isEmpty) return -1;
      return b.compareTo(a); // 新月份在前
    });
  return [
    for (final k in keys)
      PhotoMonthGroup(
        key: k,
        label: sort == AlbumSort.taken && k.isEmpty ? '无拍摄时间' : monthGroupLabel(k),
        photos: _sortInGroup(buckets[k]!, sort),
      ),
  ];
}

/// Unix 秒 → 本地时区 yyyy-MM；<=0 或 null 返回 ''（无时间）。
String _monthKeyOfEpoch(double? epoch) {
  if (epoch == null || epoch <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch((epoch * 1000).round());
  final m = d.month.toString().padLeft(2, '0');
  return '${d.year}-$m';
}

/// 组内排序（稳定：同键用原序保序）。
List<PhotoItem> _sortInGroup(List<PhotoItem> src, AlbumSort sort) {
  final indexed = <int, PhotoItem>{
    for (var i = 0; i < src.length; i++) i: src[i],
  };
  final order = indexed.keys.toList()
    ..sort((a, b) {
      final pa = indexed[a]!, pb = indexed[b]!;
      final ca = sort == AlbumSort.taken ? (pa.takenAt ?? -1) : pa.created;
      final cb = sort == AlbumSort.taken ? (pb.takenAt ?? -1) : pb.created;
      if (ca != cb) return cb.compareTo(ca); // 新在前
      if (pa.created != pb.created) return pb.created.compareTo(pa.created);
      return a.compareTo(b);
    });
  return [for (final i in order) indexed[i]!];
}

/// 月份标题：yyyy-MM → 「YYYY 年 M 月」；空 → 「还没有填日期」
String monthGroupLabel(String key) {
  if (key.isEmpty) return '还没有填日期';
  final parts = key.split('-');
  if (parts.length < 2) return key;
  final m = int.tryParse(parts[1]);
  return '${parts[0]} 年 ${m ?? parts[1]} 月';
}

/// 网格 3 列切行（按相册分类视图用；每行的最后一行允许不足 3 张）
List<List<PhotoItem>> chunkPhotosForGrid(List<PhotoItem> photos,
    {int columns = 3}) {
  final rows = <List<PhotoItem>>[];
  for (var i = 0; i < photos.length; i += columns) {
    rows.add(photos.sublist(i, (i + columns).clamp(0, photos.length)));
  }
  return rows;
}

/// 相册缩略图 ↔ 查看器的 Hero tag（网格与查看器共用，保证双向转场）
String albumHeroTag(String mid) => 'album-photo-$mid';

/// 网格单格边长（2.9.8 支持 3 / 4 列，左右 12dp 对称内边距）。
double albumGridCellSize(double screenWidth,
    {int columns = 3, double hPad = 12, double spacing = 4}) {
  final cols = columns < 1 ? 1 : columns;
  return (screenWidth - hPad * 2 - spacing * (cols - 1)) / cols;
}

/// 给定 index 的滚动目标偏移（用于翻页后返回网格时把落点滚到当前查看的那张）。
double albumGridScrollOffset(
  int index, {
  int columns = 3,
  required double cellSize,
  required double spacing,
  required double viewportHeight,
  required double maxScrollExtent,
}) {
  final cols = columns < 1 ? 1 : columns;
  final row = index ~/ cols;
  final rowStride = cellSize + spacing;
  // 目标：让该行居中（不足一屏时归零），并夹在可滚动范围内
  final raw = row * rowStride - (viewportHeight - cellSize) / 2;
  return raw.clamp(0.0, maxScrollExtent < 0 ? 0.0 : maxScrollExtent);
}

/// 2.9.8「按时间」视图月份快跳偏移量：累计前序月份组头 + 网格高度，落在目标月组吸顶位置。
double monthGroupJumpOffset(
  List<PhotoMonthGroup> groups,
  int targetGroupIndex, {
  required int columns,
  required double cellSize,
  required double spacing,
  required double headerHeight,
  required double headerOffset,
}) {
  final base = headerOffset < 0 ? 0.0 : headerOffset;
  if (targetGroupIndex <= 0) return base;
  final cols = columns < 1 ? 1 : columns;
  var y = base;
  final limit = targetGroupIndex.clamp(0, groups.length);
  for (var i = 0; i < limit; i++) {
    final count = groups[i].photos.length;
    final rows = (count + cols - 1) ~/ cols;
    final gridH = rows > 0 ? rows * cellSize + (rows - 1) * spacing : 0.0;
    y += headerHeight + gridH + spacing;
  }
  return y;
}

/// 双击缩放围绕视口中心的变换矩阵（供 InteractiveViewer 用，纯函数可单测）：
/// T(中心) · S(s) · T(-中心)，使中心点在缩放前后不动。
List<double> zoomMatrixAroundCenter(double scale, double width, double height) {
  final cx = width / 2, cy = height / 2;
  return <double>[
    scale, 0, 0, 0,
    0, scale, 0, 0,
    0, 0, 1, 0,
    cx * (1 - scale), cy * (1 - scale), 0, 1,
  ];
}

/// 下拉关闭阈值判定（位移过阈值 → 关闭；否则回弹）
bool shouldDismissOnDrag(double dy, double threshold) => dy > threshold;

// ── D 段 · 视频专项（B-① 口径）────────────────────────────────────
// 数据源 = GET /api/records?kind=post&media_type=video（服务端遍历序列化
// media 筛 video/*，main.py:1205-1206 实读，与口径同语义；不用 /api/media/videos）。

/// 视频条目提取：序列化 post 记录列表 → video/* 媒体的 PhotoItem。
/// · mime 判定用记录级序列化 media 字段（{id,name,mime,size,status,preview}，
///   serializers.py:75 实读，无 duration 字段 → 时长本期无来源，瓦片只显示 ▶）；
/// · 记录序 = 服务端 created 倒序；同一 mid 只留首次出现（**最新记录优先**，
///   其 date/album/caption 生效——与 /api/photos 照片「同 mid 只留首次」口径一致）；
/// · date=body.date（发生日）、caption=body.content、album=body.album（归属）。
List<PhotoItem> parseVideos(Object? data) {
  if (data is! List) return const [];
  final out = <PhotoItem>[];
  final seen = <String>{};
  for (final e in data) {
    if (e is! Map) continue;
    final body = (e['body'] ?? {}) as Map;
    final media = (e['media'] ?? []) as List?;
    if (media == null) continue;
    final date = (body['date'] ?? '').toString();
    final caption = (body['content'] ?? '').toString();
    final album = (body['album'] ?? '').toString();
    final recordCreated = jsonNumber(e['created'])?.toDouble() ?? 0;
    for (final m in media) {
      if (m is! Map) continue;
      final mid = (m['id'] ?? '').toString();
      final mime = (m['mime'] ?? '').toString();
      if (mid.isEmpty || !mime.startsWith('video/')) continue;
      if (!seen.add(mid)) continue; // 同一 mid 只出现一次（最新记录优先）
      final mediaCreated = jsonNumber(m['created'])?.toDouble();
      out.add(PhotoItem(
        id: mid,
        name: (m['name'] ?? '').toString(),
        mime: mime,
        status: (m['status'] ?? '').toString(),
        preview: (m['preview'] ?? '').toString(),
        recordId: (e['id'] ?? '').toString(),
        date: date,
        caption: caption,
        album: album,
        created: (mediaCreated != null && mediaCreated > 0)
            ? mediaCreated
            : recordCreated,
      ));
    }
  }
  return out;
}

/// 按当前相册筛视频（照片由服务端 /api/photos?album= 筛，视频客户端按
/// body.album 筛——/api/records 无 album 参数）。空 albumId=全部照片视图，
/// 自动隐藏属于加密相册（[hiddenAlbums]）的视频。
List<PhotoItem> videosForAlbum(
  List<PhotoItem> videos,
  String albumId, {
  Set<String> hiddenAlbums = const {},
}) {
  if (albumId.isEmpty) {
    if (hiddenAlbums.isEmpty) return videos;
    return videos.where((v) => !hiddenAlbums.contains(v.album)).toList();
  }
  return videos.where((v) => v.album == albumId).toList();
}

/// 合并照片与视频为统一网格列表（与照片在同一网格按日期统一排序）：
/// · date 倒序；date 相同保持原相对序（照片先于视频，稳定）；
/// · 空 date 排最后（对齐时间视图「还没有填日期」组）；
/// · 跨类 mid 去重兜底（正常 image/video 不相交，纯保险）。
List<PhotoItem> mergePhotoVideo(List<PhotoItem> photos, List<PhotoItem> videos,
    {AlbumSort sort = AlbumSort.upload}) {
  final merged = <PhotoItem>[...photos, ...videos];
  final seen = <String>{};
  final deduped = <PhotoItem>[
    for (final p in merged)
      if (p.id.isNotEmpty && seen.add(p.id)) p,
  ];
  final indexed = <int, PhotoItem>{
    for (var i = 0; i < deduped.length; i++) i: deduped[i],
  };
  final order = indexed.keys.toList()
    ..sort((a, b) {
      final pa = indexed[a]!, pb = indexed[b]!;
      // 2.9.2：upload 锚点 = media.created（绝不用 body.date，修 album_only 沉底 bug）；
      // taken 口径下视频一律按「无拍摄时间」处理（规格裁定 3）。
      if (sort == AlbumSort.taken) {
        final ta = pa.isVideo ? null : pa.takenAt;
        final tb = pb.isVideo ? null : pb.takenAt;
        if ((ta == null) != (tb == null)) return ta == null ? 1 : -1;
        if (ta != null && tb != null && ta != tb) return tb.compareTo(ta);
      }
      if (pa.created != pb.created) return pb.created.compareTo(pa.created);
      return a.compareTo(b); // 稳定：原序（照片在前）
    });
  return [for (final i in order) indexed[i]!];
}
