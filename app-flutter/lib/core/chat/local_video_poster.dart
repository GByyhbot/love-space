/// 本地视频首帧临时封面缓存：
/// 新视频上传拿到 `mid` 后立即调用 Android 原生 `MediaMetadataRetriever`
/// 抽首帧 JPEG 写入内存 LRU 缓存；`VideoCardView` 在服务端 `?poster=true`
/// 尚在异步转码期间优先展示本地首帧，做到「发完秒见封面」。
library;

import 'dart:collection';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const MethodChannel _videoPosterChannel =
    MethodChannel('love_space/video_poster');

/// 内存 LRU 缓存（按 `mid` 索引，最多留最近 32 条）。
class LocalVideoPosterCache {
  LocalVideoPosterCache._();

  static const int _maxEntries = 32;
  static final LinkedHashMap<String, Uint8List> _entries =
      LinkedHashMap<String, Uint8List>();

  /// 缓存变动版本号，供 [VideoCardView] 监听即时刷新（抽帧异步完成后立现）。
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
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    revision.value++;
  }

  @visibleForTesting
  static void clear() {
    _entries.clear();
    revision.value++;
  }
}

/// 从本地视频文件抽首帧并缓存到 [LocalVideoPosterCache]（失败静默降级）。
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
      return bytes;
    }
  } catch (_) {
    // 非 Android 或测试环境无原生通道时静默跳过。
  }
  return null;
}
