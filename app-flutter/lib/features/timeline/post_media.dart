import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/chat/chat_models.dart';

typedef PostMedia = ({
  List<ChatMedia> images,
  List<ChatMedia> videos,
  List<ChatMedia> voices,
});

/// 互动更新沿用原附件列表。离开视口且无人监听时释放，不缓存图片字节。
final postMediaProvider = Provider.autoDispose
    .family<PostMedia, List<Map<String, dynamic>>>((ref, media) {
  final images = <ChatMedia>[];
  final videos = <ChatMedia>[];
  final voices = <ChatMedia>[];
  for (final raw in media) {
    final item = ChatMedia.fromJson(raw);
    if (item.mime.startsWith('image/')) {
      images.add(item);
    } else if (item.mime.startsWith('video/')) {
      videos.add(item);
    } else if (item.mime.startsWith('audio/')) {
      voices.add(item);
    }
  }
  return (images: images, videos: videos, voices: voices);
});
