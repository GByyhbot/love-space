/// 本地/远端视频首帧封面缓存：
/// 1) 新视频上传拿到 `mid` 后立即从本地文件抽首帧写入内存 + 磁盘缓存；
/// 2) 服务端 `?poster=true` 返回 404 时，时光页 `VideoCardView` 与相册页
///    `_VideoThumb` 自动通过 Android 原生 `MediaMetadataRetriever` 带 Cookie
///    从远端视频抽真实彩色首帧并持久化到临时缓存目录，一次抽取永久复用。
library;

import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

const MethodChannel _videoPosterChannel =
    MethodChannel('love_space/video_poster');

/// 内存 LRU 缓存（按 `mid` 索引，最多留最近 48 条）。
class LocalVideoPosterCache {
  LocalVideoPosterCache._();

  static const int _maxEntries = 48;
  static final LinkedHashMap<String, Uint8List> _entries =
      LinkedHashMap<String, Uint8List>();
  static final Set<String> _inFlight = <String>{};
  static final Set<String> _failedRemote = <String>{};

  /// 缓存变动版本号，供 [VideoCardView] 与相册 `_VideoThumb` 监听即时刷新。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static Uint8List? get(String mid) {
    final bytes = _entries.remove(mid);
    if (bytes == null) return null;
    _entries[mid] = bytes;
    return bytes;
  }

  static void put(String mid, Uint8List bytes) {
    if (mid.isEmpty || bytes.isEmpty) return;
    _entries.remove(mid);
    _entries[mid] = bytes;
    _failedRemote.remove(mid);
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    revision.value++;
  }

  @visibleForTesting
  static void clear() {
    _entries.clear();
    _inFlight.clear();
    _failedRemote.clear();
    revision.value++;
  }
}

Future<File?> _diskCacheFile(String mid) async {
  try {
    final safe = mid.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}${Platform.pathSeparator}video_poster_cache');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$safe.jpg');
  } catch (_) {
    return null;
  }
}

/// 从本地视频文件抽首帧并缓存到内存 + 磁盘（失败静默降级）。
Future<Uint8List?> extractAndCacheLocalVideoPoster({
  required String mid,
  required String localPath,
  int maxSize = 640,
}) async {
  if (mid.isEmpty || localPath.isEmpty) return null;
  try {
    final bytes = await _videoPosterChannel.invokeMethod<Uint8List>(
      'extractFirstFrame',
      <String, Object>{'path': localPath, 'maxSize': maxSize},
    );
    if (bytes != null && bytes.isNotEmpty) {
      LocalVideoPosterCache.put(mid, bytes);
      final file = await _diskCacheFile(mid);
      if (file != null) {
        try {
          await file.writeAsBytes(bytes, flush: true);
        } catch (_) {}
      }
      return bytes;
    }
  } catch (_) {
    // 非 Android 或测试环境无原生通道时静默跳过。
  }
  return null;
}

/// 服务端 `?poster=true` 缺失时，先查本地磁盘缓存，未命中则带 Cookie 从远端
/// 视频流抽取真实首帧并落盘（按 `mid` 去重，防重复并发抽取）。
Future<Uint8List?> extractAndCacheRemoteVideoPoster({
  required String mid,
  required String videoUrl,
  required Map<String, String> headers,
  int maxSize = 640,
}) async {
  if (mid.isEmpty || videoUrl.isEmpty) return null;
  final cached = LocalVideoPosterCache.get(mid);
  if (cached != null) return cached;
  if (LocalVideoPosterCache._inFlight.contains(mid) ||
      LocalVideoPosterCache._failedRemote.contains(mid)) {
    return null;
  }
  LocalVideoPosterCache._inFlight.add(mid);
  try {
    final file = await _diskCacheFile(mid);
    if (file != null && file.existsSync()) {
      final diskBytes = await file.readAsBytes();
      if (diskBytes.isNotEmpty) {
        LocalVideoPosterCache.put(mid, diskBytes);
        return diskBytes;
      }
    }
    final bytes = await _videoPosterChannel.invokeMethod<Uint8List>(
      'extractRemoteFirstFrame',
      <String, Object>{
        'url': videoUrl,
        'headers': headers,
        'maxSize': maxSize,
      },
    );
    if (bytes != null && bytes.isNotEmpty) {
      LocalVideoPosterCache.put(mid, bytes);
      if (file != null) {
        try {
          await file.writeAsBytes(bytes, flush: true);
        } catch (_) {}
      }
      return bytes;
    }
    LocalVideoPosterCache._failedRemote.add(mid);
  } catch (_) {
    LocalVideoPosterCache._failedRemote.add(mid);
  } finally {
    LocalVideoPosterCache._inFlight.remove(mid);
  }
  return null;
}
