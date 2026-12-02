/// 2.9.2 相册排序 + 照片地图（规格基线 §4.1 App 侧守卫）。
///
/// 硬口径：
/// · 默认（upload）严格按 media.created 新→旧——修掉 album_only 无 body.date 沉底的 bug；
/// · taken 口径按拍摄时间新→旧、无拍摄时间沉底且组内按上传新→旧；视频一律按无时间处理；
/// · 切主题相册保持口径；点「地图」走 /album/map；空态文案照规格原句。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/album/album_data.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/features/album/album_controller.dart';
import 'package:love_space/features/album/album_page.dart';
import 'package:love_space/features/album/photo_map_page.dart';

class _StubAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.uri.path == '/api/photos') {
      return ResponseBody.fromString(
        jsonEncode([
          {
            'id': 'p-taken',
            'name': 'p-taken.jpg',
            'mime': 'image/jpeg',
            'owner': 'u1',
            'status': 'ready',
            'preview': '',
            'record_id': 'r1',
            'date': '',
            'caption': '',
            'created': 1735689600.0,
            'taken_at': 1704067200.0, // 2024-01-01
          },
          {
            'id': 'p-notaken',
            'name': 'p-notaken.jpg',
            'mime': 'image/jpeg',
            'owner': 'u1',
            'status': 'ready',
            'preview': '',
            'record_id': 'r2',
            'date': '',
            'caption': '',
            'created': 1764547200.0, // 2025-12-01
            'taken_at': null,
          },
        ]),
        200,
        headers: {Headers.contentTypeHeader: const ['application/json']},
      );
    }
    return ResponseBody.fromString(
      jsonEncode(<Object>[]),
      200,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );
  }
}

PhotoItem _p(String id, {double created = 0, double? takenAt, String mime = 'image/jpeg',
    String date = '', String album = ''}) =>
    PhotoItem(id: id, mime: mime, created: created, takenAt: takenAt, date: date, album: album);

PhotoItem _v(String id, {double created = 0, String album = ''}) =>
    PhotoItem(id: id, mime: 'video/mp4', created: created, album: album);

void main() {
  group('相册排序', () {
    test('默认 upload 严格按 created：album_only 无 body.date 不再沉底', () {
      // A 传得晚但没 body.date（album_only），B 传得早且有 date —— 旧的 date 排序会把 A 沉底
      final a = _p('A', created: 2000, date: '');
      final b = _p('B', created: 1000, date: '2026-01-01');
      final merged = mergePhotoVideo([a, b], const []);
      expect(merged.map((e) => e.id).toList(), ['A', 'B']);
    });

    test('taken 口径：拍摄时间新→旧，无拍摄时间沉底', () {
      final early = _p('early', created: 5000, takenAt: 1000);
      final late = _p('late', created: 100, takenAt: 9000);
      final noTime = _p('noTime', created: 8000);
      final merged = mergePhotoVideo([early, noTime, late], const [], sort: AlbumSort.taken);
      expect(merged.map((e) => e.id).toList(), ['late', 'early', 'noTime']);
    });

    test('taken 口径下视频按无拍摄时间处理（沉底）', () {
      final photo = _p('p', created: 100, takenAt: 50);
      final video = _v('v', created: 9999);
      final merged = mergePhotoVideo([video, photo], const [], sort: AlbumSort.taken);
      expect(merged.map((e) => e.id).toList(), ['p', 'v']);
    });

    test('月份分组：upload 用 created、taken 用 takenAt，且无时间组排在最后', () {
      final a = _p('a', created: 1764547200 /* 2025-12-01 */, takenAt: 1609459200 /* 2021-01-01 */);
      final b = _p('b', created: 1735689600 /* 2025-01-01 */);
      final up = groupPhotosByMonth([a, b]);
      expect(up.first.key, '2025-12');
      final tk = groupPhotosByMonth([a, b], sort: AlbumSort.taken);
      expect(tk.first.label, contains('2021'));
      expect(tk.last.label, '无拍摄时间');
    });

    test('PhotoItem 解析 created/taken_at/has_gps', () {
      final item = PhotoItem.fromJson({
        'id': 'x', 'created': 1234.5, 'taken_at': 99.0, 'has_gps': true,
      });
      expect(item.created, 1234.5);
      expect(item.takenAt, 99.0);
      expect(item.hasGps, isTrue);
    });

    test('PhotoPage 兼容老 List 与新 paged 结构', () {
      final legacy = parsePhotoPage([
        {'id': 'a', 'created': 1},
        {'id': 'b', 'created': 2},
      ]);
      expect(legacy.items.length, 2);
      expect(legacy.hasMore, isFalse);
      final paged = parsePhotoPage({
        'items': [
          {'id': 'a'},
        ],
        'next_cursor': 'cur',
        'has_more': true,
        'total': 9,
      });
      expect(paged.items.single.id, 'a');
      expect(paged.nextCursor, 'cur');
      expect(paged.hasMore, isTrue);
      expect(paged.total, 9);
    });
  });

  group('照片地图', () {
    testWidgets('空态渲染规格原句与说明', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: PhotoMapEmptyState())));
      expect(find.text(PhotoMapEmptyState.title), findsOneWidget);
      expect(find.text(PhotoMapEmptyState.hint), findsOneWidget);
    });

    test('规格原句逐字一致（防改写）', () {
      expect(PhotoMapEmptyState.title, '还没有带拍摄位置的照片');
      expect(PhotoMapEmptyState.hint.startsWith('这里只用照片自身 EXIF 里的位置'), isTrue);
    });

    test('簇模型解析（含 photo_ids 与 cover_id）', () {
      final c = PhotoCluster.fromJson({
        'id': 'g_12_34', 'lat': 31.23, 'lng': 121.47, 'count': 5,
        'cover_id': 'mid_newest', 'photo_ids': ['a', 'b'],
      });
      expect(c.id, 'g_12_34');
      expect(c.count, 5);
      expect(c.photoIds.length, 2);
    });

    test('地图响应解析：bounds 与 total', () {
      final d = PhotoMapData.fromJson({
        'coord_sys': 'gcj02', 'total_with_gps': 42,
        'bounds': {'min_lat': 30.1, 'max_lat': 31.3, 'min_lng': 120.1, 'max_lng': 121.5},
        'clusters': [
          {'id': 'g_1_2', 'lat': 31.2, 'lng': 121.4, 'count': 2, 'photo_ids': ['x']},
        ],
      });
      expect(d.totalWithGps, 42);
      expect(d.bounds!['max_lat'], 31.3);
      expect(d.clusters.single.count, 2);
    });

    testWidgets('B1 簇弹层渲染真实 preview 缩略图并点击不自销毁弹层', (tester) async {
      var tappedIdx = -1;
      final photos = [
        _p('m1', created: 2000, takenAt: 2000),
        _p('m2', created: 1000, takenAt: 1000),
      ];
      await tester.pumpWidget(ProviderScope(
        overrides: [
          chatBaseProvider.overrideWith((ref) async => 'https://example.local'),
          mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: PhotoClusterSheet(
              photos: photos,
              onTap: (i) => tappedIdx = i,
            ),
          ),
        ),
      ));
      await tester.pump();

      expect(find.text('这个位置有 2 张'), findsOneWidget);
      final imgs = tester.widgetList<CachedNetworkImage>(find.byType(CachedNetworkImage)).toList();
      expect(imgs.length, 2);
      expect(imgs[0].imageUrl, 'https://example.local/media/m1?preview=true');
      expect(imgs[1].imageUrl, 'https://example.local/media/m2?preview=true');

      await tester.tap(find.byType(CachedNetworkImage).first);
      expect(tappedIdx, 0);
      expect(find.text('这个位置有 2 张'), findsOneWidget);
    });
  });

  group('2.9.7 按时间去排序开关与口径固定', () {
    testWidgets('按时间视图无排序开关，请求口径固定 taken，无拍摄时间沉底；按相册分类保持 upload',
        (tester) async {
      final adapter = _StubAdapter();
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage(active: true)),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 按相册分类视图保持 upload 口径
      final initialReqs = adapter.requests
          .where((r) => r.uri.path == '/api/photos')
          .toList();
      expect(initialReqs.last.queryParameters['sort'], 'upload');
      expect(container.read(albumControllerProvider).sort, AlbumSort.upload);

      // 切到「按时间」视图
      await tester.tap(find.text('按时间'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('按上传'), findsNothing, reason: '2.9.7 按时间视图不得渲染排序开关');
      expect(find.text('按拍摄'), findsNothing, reason: '2.9.7 按时间视图不得渲染排序开关');
      expect(find.text('无拍摄时间'), findsOneWidget, reason: '无拍摄时间照片仍沉底');

      final timeReqs = adapter.requests
          .where((r) => r.uri.path == '/api/photos')
          .toList();
      expect(timeReqs.last.queryParameters['sort'], 'taken',
          reason: '按时间视图请求口径固定 taken');
    });

    test('源码与 Web 端守卫：_sortBar / album-sortbar 清零，taken 锁定', () {
      final pageSrc = File('lib/features/album/album_page.dart').readAsStringSync();
      final ctrlSrc = File('lib/features/album/album_controller.dart').readAsStringSync();
      expect(pageSrc.contains('_sortBar'), isFalse);
      expect(pageSrc.contains('AlbumSort'), isFalse);
      expect(ctrlSrc.contains('setSort'), isFalse);

      final webApp = File('../static/app.js').readAsStringSync();
      expect(webApp.contains('album-sortbar'), isFalse);
      expect(webApp.contains('data-action="album-sort"'), isFalse);
      expect(webApp.contains('albumSort'), isFalse);
      expect(webApp.contains("state.albumView==='date')?'taken':'upload'"), isTrue);
    });
  });
}
