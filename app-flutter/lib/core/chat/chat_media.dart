/// 聊天媒体层（段二 · Step 5 两段式上传 + 媒体 URL）。
/// 契约（api-samples/04 + app/main.py 实读）：
/// · POST /api/media multipart 字段 file → {id, mime, name, status=pending}，
///   worker 异步转码 preview；422 魔数/损坏中文 detail 直通；
/// · GET /media/{mid}?preview=true 需 Cookie；status 未 ready 服务端回退原文件；
/// · GET /api/media/images?limit=300 → [{id,name,created}]（服务器媒体库，相册选择器）。
/// 本地预检（不发请求）：格式白名单 + 250MB 上限（MAX_UPLOAD_MB 默认 250）。
library;

import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../api/route_health.dart';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../api/api_client.dart';
import '../api/json_number.dart';

/// 上传上限（服务端 MAX_UPLOAD_MB 默认 250；本地预检先行，超限不发请求）
const int maxUploadMb = 250;

/// 本地预检 / 链路校验失败 / 服务端拒绝上传（4xx detail 原文）的可读异常
/// （message 直通 UI，不走 errorDetail 兜底文案）
class MediaValidationError implements Exception {
  const MediaValidationError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 上传大小上限（字节）
const int maxUploadBytes = maxUploadMb * 1024 * 1024;

/// 每条记录 body.media 上限（服务端白名单）
const int maxMediaPerRecord = 30;

/// 格式白名单（对齐方案 §阶段 4：图 jpg/png/webp/gif/heic、视频 mp4/mov/webm、
/// 音频 m4a/mp3/wav/aac/ogg/webm）；key=扩展名小写，value=声明 mime
const Map<String, String> uploadWhitelist = {
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'webp': 'image/webp',
  'gif': 'image/gif',
  'heic': 'image/heic',
  'mp4': 'video/mp4',
  'mov': 'video/mov',
  'webm': 'video/webm',
  'm4a': 'audio/mp4',
  'mp3': 'audio/mpeg',
  'flac': 'audio/flac',
  'wav': 'audio/wav',
  'aac': 'audio/aac',
  'ogg': 'audio/ogg',
};

/// 本地预检：返回 null=通过；否则为中文错误文案（不发请求）
String? validateUploadFile(String filename, int sizeBytes) {
  final dot = filename.lastIndexOf('.');
  final ext = dot < 0 ? '' : filename.substring(dot + 1).toLowerCase();
  if (!uploadWhitelist.containsKey(ext)) {
    return '暂不支持该格式，试试图片 / 视频 / 语音';
  }
  if (sizeBytes > maxUploadBytes) {
    return '文件超过 $maxUploadMb MB 上限，先压一压再发吧';
  }
  return null;
}

/// 扩展名 → 声明 mime（无白名单命中返回空串）
String mimeOfName(String filename) {
  final dot = filename.lastIndexOf('.');
  final ext = dot < 0 ? '' : filename.substring(dot + 1).toLowerCase();
  return uploadWhitelist[ext] ?? '';
}

/// 上传单个媒体文件（multipart 字段 file；onSendProgress 进度回调 0..1）。
/// 返回服务端 {id, mime, name, status} 的 id。
/// 🔴 段 A（7-C 错误通道）：`validateAppStatus` 放行 4xx——422 校验失败 /
/// 413 超限等会作为「成功 Response」返回且 body 里没有 id，若不显式判定
/// 会拿到 `"null"` mid 继续发消息 = 假成功链。因此这里接住 Response 后
/// 显式调 [writeResponseError] 判定：失败抛 [MediaValidationError]（message =
/// 服务端 detail 原文，直通 UI；调用方现有 catch 均能接住，且不会把
/// `"null"` mid 带进任何后续请求 / 本地状态）。真正抛出的异常（5xx /
/// 网络层）照常向上传播。
bool _isValidGpsPair(double? lat, double? lng) {
  if (lat == null || lng == null) return false;
  if (lat.isNaN || lng.isNaN || lat.isInfinite || lng.isInfinite) return false;
  if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) return false;
  if (lat.abs() < 1e-6 && lng.abs() < 1e-6) return false;
  return true;
}

Future<String> uploadChatMedia(
  Dio dio,
  String filename,
  List<int> bytes, {
  void Function(double progress)? onProgress,
  double? gpsLat,
  double? gpsLng,
}) async {
  final fields = <String, dynamic>{
    'file': MultipartFile.fromBytes(bytes, filename: filename,
        contentType: mimeOfName(filename).startsWith('audio/') ? DioMediaType.parse(mimeOfName(filename)) : null),
  };
  if (_isValidGpsPair(gpsLat, gpsLng)) {
    fields['gps_lat'] = gpsLat.toString();
    fields['gps_lng'] = gpsLng.toString();
  }
  final form = FormData.fromMap(fields);
  final r = await dio.post('/api/media', data: form,
      onSendProgress: (sent, total) {
    if (onProgress != null && total > 0 && sent < total) onProgress(sent / total);
  });
  final err = writeResponseError(r);
  if (err != null) throw MediaValidationError(err);
  final rawId = r.data is Map ? r.data['id'] : null;
  final id = rawId is String ? rawId.trim() : '';
  if (id.isEmpty) throw const MediaValidationError('上传响应缺少媒体 ID');
  onProgress?.call(1);
  return id;
}

/// 流式上传本地媒体文件（`MultipartFile.fromFile`，不把整张原图/250MB 视频
/// 读入 Dart 堆内存，避免多图/大视频并发上传触发 Android OOM）。
Future<String> uploadChatMediaFile(
  Dio dio,
  String filePath,
  String filename, {
  void Function(double progress)? onProgress,
  double? gpsLat,
  double? gpsLng,
  bool albumUpload = false,
  String? contentDigest,
  void Function(int bytes)? onResume,
}) async {
  final source=File(filePath);
  final size=await source.length();
  if(size >= (albumUpload ? 2 : 8) * 1024 * 1024 && mimeOfName(filename).isNotEmpty){
    final error=validateUploadFile(filename,size);
    if(error!=null)throw MediaValidationError(error);
    final digest = contentDigest ?? (await sha256.bind(source.openRead()).first).toString();
    var offset = 0;
    if (albumUpload) {
      final response = await dio.post('/api/media/chunk/status', data: {
        'digest': digest, 'total': size, 'filename': filename,
        'mime': mimeOfName(filename),
        if (_isValidGpsPair(gpsLat, gpsLng)) ...{
          'gps_lat': gpsLat.toString(), 'gps_lng': gpsLng.toString(),
        },
      });
      if (response.statusCode != 404 && response.statusCode != 405) {
        final status = readPayload<Map>(response);
        final pos = status['offset'];
        if (pos is! int || pos < 0 || pos > size) {
          throw const MediaValidationError('续传位置无效，请重试');
        }
        if (pos == size) {
          final id = status['id'];
          if (id is! String || id.trim().isEmpty) {
            throw const MediaValidationError('续传回执无效，请重试');
          }
          onProgress?.call(1);
          return id.trim();
        }
        offset = pos;
        if (offset > 0) {
          onResume?.call(offset);
          onProgress?.call(offset / size);
        }
      }
    }
    var retries=0;
    var rewinds=0;
    while(offset<size){
      final start = offset;
      final end=(start+2*1024*1024).clamp(0,size);
      final data=FormData.fromMap({
        'digest':digest,'total':size,'offset':offset,
        if(_isValidGpsPair(gpsLat,gpsLng))...{'gps_lat':gpsLat.toString(),'gps_lng':gpsLng.toString()},
        'file':MultipartFile.fromStream(()=>source.openRead(start,end),end-start,
          filename:filename,contentType:DioMediaType.parse(mimeOfName(filename))),
      });
      try{
        final r=await dio.post('/api/media/chunk',data:data);
        if(offset==0 && (r.statusCode==404 || r.statusCode==405))break;
        final chunk=readPayload<Map>(r);
        final next=chunk['offset'];
        if(next is! int || next<0 || next>size ||
           (next<=offset && ++rewinds>1)){throw const MediaValidationError('分片进度异常，请重试');}
        if (next > offset) rewinds = 0;
        offset=next;
        retries=0;
        if (offset == size) {
          final id = chunk['id'];
          if (id is! String || id.trim().isEmpty) {
            throw const MediaValidationError('上传响应缺少媒体 ID');
          }
          onProgress?.call(1);
          return id.trim();
        }
        onProgress?.call(offset / size);
      }on DioException catch(e){
        if(!transientFailure(e)||++retries>2)rethrow;
        await Future<void>.delayed(Duration(seconds:retries));
      }
    }
  }
  final file = await MultipartFile.fromFile(filePath, filename: filename);
  final fields = <String, dynamic>{'file': file};
  if (_isValidGpsPair(gpsLat, gpsLng)) {
    fields['gps_lat'] = gpsLat.toString();
    fields['gps_lng'] = gpsLng.toString();
  }
  final form = FormData.fromMap(fields);
  final r = await dio.post('/api/media', data: form,
      onSendProgress: (sent, total) {
    if (onProgress != null && total > 0 && sent < total) onProgress(sent / total);
  });
  final err = writeResponseError(r);
  if (err != null) throw MediaValidationError(err);
  final rawId = r.data is Map ? r.data['id'] : null;
  final id = rawId is String ? rawId.trim() : '';
  if (id.isEmpty) throw const MediaValidationError('上传响应缺少媒体 ID');
  onProgress?.call(1);
  return id;
}

/// 服务器媒体库图片列表项（GET /api/media/images）
class MediaLibraryItem {
  const MediaLibraryItem({
    required this.id,
    this.name = '',
    this.created = 0,
  });
  final String id;
  final String name;
  final double created;

  factory MediaLibraryItem.fromJson(Map<String, dynamic> j) => MediaLibraryItem(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        created: jsonNumber(j['created'])?.toDouble() ?? 0,
      );
}

/// 服务器媒体库（相册选择器数据源；只列图片，对齐 Web chatAlbumPick）
Future<List<MediaLibraryItem>> fetchMediaLibrary(Dio dio,
    {int limit = 300}) async {
  final r =
      await dio.get('/api/media/images', queryParameters: {'limit': limit});
  return readPayload<List>(r)
      .whereType<Map>()
      .map((e) => MediaLibraryItem.fromJson(e.cast<String, dynamic>()))
      .toList();
}

/// 媒体 URL 拼装（base 来自线路选择，禁止硬抄域名）
String mediaUrl(String base, String mid, {bool preview = true, bool poster = false}) {
  final params = <String>[];
  if (preview) params.add('preview=true');
  if (poster) params.add('poster=true');
  return '$base/media/$mid${params.isEmpty ? '' : '?${params.join('&')}'}';
}

/// 音乐试听/封面转发 URL（对齐 Web artSrcOf：`/api/music/stream?u=<encodeURIComponent>`）；
/// `/api/*` 需登录 Cookie，调用方带 mediaCookieHeadersProvider 的头
String musicStreamUrl(String base, String src) =>
    '$base/api/music/stream?u=${Uri.encodeQueryComponent(src)}';

/// 气泡皮肤图 URL（公开静态语义同 /static，无需 Cookie——Web 同款直挂 `<img>`）
String bubbleSkinUrl(String base, String packName) =>
    '$base/api/bubbles/$packName';

/// 共享 Cookie 头 Provider：cached_network_image 的 httpHeaders /
/// video_player 的 httpHeaders / just_audio 的 headers 全走这里。
/// 换线兜底：auth bootstrap 每次确定线路后 invalidate 重建（见 auth_state）。
final mediaCookieHeadersProvider = FutureProvider<Map<String, String>>((ref) async {
  ref.watch(sessionScopeProvider);
  final jarReady = ref.watch(cookieJarProvider.future);
  final baseReady = ref.watch(baseProvider.future);
  final jar = await jarReady;
  final base = await baseReady;
  final cookies = await jar.loadForRequest(Uri.parse('$base/'));
  final pairs = cookies
      .where((c) => c.name.isNotEmpty && c.value.isNotEmpty)
      .map((c) => '${c.name}=${c.value}')
      .join('; ');
  return {'Cookie': pairs};
});

/// base URL Provider（媒体 URL 拼装用）
final chatBaseProvider = FutureProvider<String>((ref) => ref.watch(baseProvider.future));

Future<File> _songCacheFile(String cacheKey) async {
  // 插件缺失/挂起兜底（测试环境 FakeAsync 下通道 Future 永不完成，必须
  // timeout 再回退；真机正常毫秒级返回）
  final docs = await getApplicationDocumentsDirectory()
      .timeout(const Duration(seconds: 3))
      .catchError((_) => Future<Directory>.value(Directory.systemTemp));
  final dir = Directory('${docs.path}${Platform.pathSeparator}song_cache');
  if (!dir.existsSync()) dir.createSync(recursive: true);
  final safeKey = cacheKey.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  return File('${dir.path}${Platform.pathSeparator}$safeKey.m4a');
}

Future<void> _deleteTempVariants(File file) async {
  try {
    final parent = file.parent;
    if (!await parent.exists()) return;
    final prefix = '${file.path}.tmp';
    await for (final entity in parent.list(followLinks: false)) {
      if (entity is File && entity.path.startsWith(prefix)) {
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
  } catch (_) {}
}

Future<void> clearSongCache(String mid) async {
  if (mid.isEmpty) return;
  try {
    final file = await _songCacheFile('mid_$mid');
    _downloads.remove(file.path);
    for (final entry in [file, File('${file.path}.etag')]) {
      if (entry.existsSync()) entry.deleteSync();
    }
    await _deleteTempVariants(file);
  } on FileSystemException {
    // 下次在线播放仍会通过 ETag 核对。
  }
}

Future<int> songCacheSizeBytes() async {
  try {
    final docs = await getApplicationDocumentsDirectory()
        .timeout(const Duration(seconds: 3))
        .catchError((_) => Future<Directory>.value(Directory.systemTemp));
    final dir = Directory('${docs.path}${Platform.pathSeparator}song_cache');
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity in dir.list(followLinks:false)) {
      if (entity is File) total += await entity.length();
    }
    return total;
  } catch (_) {
    return 0;
  }
}

Future<void> clearAllSongCache() async {
  _downloads.clear();
  try {
    final docs = await getApplicationDocumentsDirectory()
        .timeout(const Duration(seconds: 3))
        .catchError((_) => Future<Directory>.value(Directory.systemTemp));
    final dir = Directory('${docs.path}${Platform.pathSeparator}song_cache');
    if (await dir.exists()) {
      await for (final entity in dir.list(followLinks:false)) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    }
  } catch (_) {}
}

const _songCacheMaxBytes = 300 * 1024 * 1024;
// 同一路径只有当前任务可以提交文件。清缓存时撤销提交权，旧请求不能覆盖新音源。
final _downloads = <String, Future<String>>{};
int _temporaryId = 0;

Future<void> evictSongCacheFile(String path) async {
  if (path.isEmpty) return;
  try {
    final file = File(path);
    for (final entry in [file, File('$path.etag'), File('$path.tmp')]) {
      if (await entry.exists()) await entry.delete();
    }
    if (!_downloads.containsKey(path)) {
      await _deleteTempVariants(file);
    }
  } on FileSystemException {
    // 忽略清理失败
  }
}

/// 清理音频缓存目录：
/// 1) 清理超过 [tempMaxAge] 且无活跃下载任务的残留 `.tmp.*` 文件；
/// 2) 清理对应 `.m4a` 已不存在的孤立 `.etag` 文件；
/// 3) 超过 [maxBytes] 时按 LRU 淘汰最旧的 `.m4a` 至 80%。
Future<void> pruneSongCacheDir(
  Directory dir, {
  int maxBytes = _songCacheMaxBytes,
  Duration tempMaxAge = const Duration(minutes: 10),
}) async {
  try {
    if (!await dir.exists()) return;
    final now = DateTime.now();
    final entries = dir.listSync(followLinks: false).whereType<File>().toList();
    final m4aPaths = <String>{};
    final stats = <(File, FileStat)>[];
    var total = 0;
    for (final f in entries) {
      if (f.path.endsWith('.m4a')) {
        m4aPaths.add(f.path);
        final st = f.statSync();
        total += st.size;
        stats.add((f, st));
      }
    }
    for (final f in entries) {
      final p = f.path;
      if (p.endsWith('.m4a.etag')) {
        final owner = p.substring(0, p.length - '.etag'.length);
        if (!m4aPaths.contains(owner) && !_downloads.containsKey(owner)) {
          try {
            await f.delete();
          } catch (_) {}
        }
        continue;
      }
      final tmpIdx = p.indexOf('.m4a.tmp');
      if (tmpIdx != -1) {
        final owner = p.substring(0, tmpIdx + '.m4a'.length);
        if (_downloads.containsKey(owner)) continue;
        try {
          final age = now.difference(f.statSync().modified);
          if (age >= tempMaxAge) {
            await f.delete();
          }
        } catch (_) {}
      }
    }
    if (total <= maxBytes) return;
    stats.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (f, st) in stats) {
      if (total <= maxBytes * 0.8) break;
      await evictSongCacheFile(f.path);
      total -= st.size;
    }
  } catch (_) {}
}

void _pruneSongCacheAsync(Directory dir) {
  unawaited(pruneSongCacheDir(dir));
}

bool _isInvalidAudioResponse(Response<dynamic> r) {
  final ct = (r.headers.value('content-type') ?? '').toLowerCase();
  return ct.startsWith('text/') ||
      ct.contains('application/json') ||
      ct.contains('application/xml');
}

/// 音频「下载优先」缓存（歌单试听 / 聊天选歌卡 / 聊天歌曲卡共用）：
/// Dio 全量 GET → 文档目录/song_cache/{cacheKey}.m4a → 本地路径。
/// · 当 [revalidateInBackground] 为 true 且本地已有有效缓存时，立即返回本地路径（0ms 秒开），
///   同时后台静默校对 ETag（换音源/转码完成后自动更新）；
/// · 校验 Content-Type 防止错误页毒化缓存，使用临时文件原子落盘，并维护 300MB LRU 上限。
Future<String> downloadAudioToCache(
  Dio dio, {
  required String cacheKey,
  required String urlPath,
  Map<String, String> query = const {},
  int minValidBytes = 0,
  bool revalidateInBackground = false,
}) async {
  final file = await _songCacheFile(cacheKey);
  final size = file.existsSync() ? file.lengthSync() : 0;
  final cached = size > 0 && size >= minValidBytes;
  final check = cacheKey.startsWith('mid_');
  final immediate = cached && (!check || revalidateInBackground);
  if (immediate) {
    try {
      file.setLastModifiedSync(DateTime.now());
    } on FileSystemException {
      // 更新时间失败不影响播放。
    }
    if (!check || _downloads.containsKey(file.path)) return file.path;
  }
  final pending = _downloads[file.path];
  if (pending != null) return pending;

  late final Future<String> task;
  bool active() => identical(_downloads[file.path], task);
  task = _fetchSong(dio, file, urlPath, query, cached, active).whenComplete(() {
    if (active()) _downloads.remove(file.path);
  });
  _downloads[file.path] = task;
  if (immediate) {
    // 后台校验失败保留原文件，前台等待者仍能收到异常。
    task.ignore();
    return file.path;
  }
  return task;
}

Future<String> _fetchSong(
  Dio dio,
  File file,
  String urlPath,
  Map<String, String> query,
  bool cached,
  bool Function() active,
) async {
  final tag = File('${file.path}.etag');
  final etag = cached && tag.existsSync() ? await tag.readAsString() : '';
  final Response<dynamic> r;
  try {
    r = await dio.get(urlPath, queryParameters: query,
        options: Options(responseType: ResponseType.bytes,
          receiveTimeout: const Duration(seconds: 90),
          headers: {if (etag.isNotEmpty) 'If-None-Match': etag},
          validateStatus: (status) => status == 304 || (status != null && status >= 200 && status < 300)));
  } on DioException catch (e) {
    if (cached && active() && file.existsSync() && (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout || e.type == DioExceptionType.receiveTimeout)) {
      return file.path;
    }
    rethrow;
  }
  if (!active()) throw StateError('音源缓存已失效');
  if (cached && file.existsSync() && r.statusCode == 304) return file.path;
  final code = r.statusCode ?? 0;
  if (code != 200 && code != 206) {
    throw Exception('HTTP $code');
  }
  if (_isInvalidAudioResponse(r)) {
    throw Exception('服务器返回了非音频响应');
  }
  final bytes = (r.data as List?)?.cast<int>() ?? const <int>[];
  if (bytes.isEmpty) throw Exception('空响应体');
  if (code == 206) {
    final range = r.headers.value('content-range')?.trim().toLowerCase();
    if (range != 'bytes 0-${bytes.length - 1}/${bytes.length}') {
      throw Exception('音频响应不完整');
    }
  }
  final tmp = File('${file.path}.tmp.${DateTime.now().microsecondsSinceEpoch}.${_temporaryId++}');
  try {
    await tmp.writeAsBytes(bytes, flush: true);
    // 文件内容异步写完后再检查一次。提交区间没有 await，清理不能插入。
    if (!active()) throw StateError('音源缓存已失效');
    final nextTag = r.headers.value('etag');
    if (tag.existsSync()) tag.deleteSync();
    tmp.renameSync(file.path);
    if (nextTag != null && nextTag.isNotEmpty) {
      try {
        tag.writeAsStringSync(nextTag);
      } on FileSystemException {
        // 没有校验标记时下次将重新下载。
      }
    }
  } finally {
    if (tmp.existsSync()) await tmp.delete();
  }
  _pruneSongCacheAsync(file.parent);
  return file.path;
}
