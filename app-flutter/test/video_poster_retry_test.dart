import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/album/album_data.dart'
    show AlbumSort, PhotoItem, mergePhotoVideo, parseVideos;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/features/chat/media_bubble_widgets.dart'
    show VideoCardView;

void main() {
  testWidgets(
      'VideoCardView waits for cookie headers, hides [视频] text, and retries on poster error',
      (tester) async {
    final headersCompleter = Completer<Map<String, String>>();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatBaseProvider.overrideWith((_) async => 'http://test.local'),
          mediaCookieHeadersProvider
              .overrideWith((_) => headersCompleter.future),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: VideoCardView(
              mid: 'v1',
              size: 200,
              retryDelays: [Duration(milliseconds: 50)],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // headers 尚未就绪前不发起无鉴权图片请求，且不显示「[视频]」文字。
    expect(find.byType(CachedNetworkImage), findsNothing);
    expect(find.text('[视频]'), findsNothing);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);

    // headers 就绪后挂载首次 poster 请求（attempt 0）。
    headersCompleter.complete(const {'Cookie': 'sid=ok'});
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('video-poster-v1-0')), findsOneWidget);

    // 模拟 CachedNetworkImage errorWidget 触发重试（50ms 后切到 attempt 1）。
    final img = tester.widget<CachedNetworkImage>(
      find.byKey(const ValueKey('video-poster-v1-0')),
    );
    img.errorWidget!(
      tester.element(find.byKey(const ValueKey('video-poster-v1-0'))),
      img.imageUrl,
      Exception('404'),
    );

    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(const ValueKey('video-poster-v1-1')), findsOneWidget);
    expect(find.text('[视频]'), findsNothing);
  });

  test('parseVideos preserves created timestamp so videos sort by upload time instead of sinking to bottom', () {
    final videos = parseVideos([
      {
        'id': 'rec-new-vid',
        'created': 1765000500.0,
        'body': {'date': '2026-12-07', 'content': '新视频', 'album': ''},
        'media': [
          {'id': 'vid-new', 'name': 'a.mp4', 'mime': 'video/mp4'},
        ],
      },
    ]);
    expect(videos.length, 1);
    expect(videos.first.created, 1765000500.0);

    final photos = [
      const PhotoItem(id: 'img-old', mime: 'image/jpeg', created: 1765000100.0),
      const PhotoItem(id: 'img-newest', mime: 'image/jpeg', created: 1765000900.0),
    ];
    final merged = mergePhotoVideo(photos, videos, sort: AlbumSort.upload);
    expect(merged.map((e) => e.id).toList(), ['img-newest', 'vid-new', 'img-old']);
  });
}
