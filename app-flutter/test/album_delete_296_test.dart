/// 2.9.6 相册直传照片支持删除 · 端侧守卫测试。
///
/// 覆盖：
/// 1. 纯逻辑：仅 `album_only=true` 且作者本人暴露删除入口，正式动态/对方直传一律无入口；
/// 2. 网格长按（AlbumPage）：直传作者照片弹删除确认（含回收站可恢复提示）并走 DELETE /api/records/{rid}，
///    删除后列表/计数同步消失且递增 albumPhotoRevisionProvider；
/// 3. 正式动态照片 & 对方直传照片：网格长按不弹删除入口、查看器顶栏无删除按钮；
/// 4. 查看器（AlbumViewerPage）：本人直传照片显示删除按钮，确认删除后同步剔除并刷新照片地图数据源（PhotoMapPage）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/album/album_data.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/core/ui/hold_to_confirm.dart' show HoldToConfirmButton;
import 'package:love_space/features/album/album_controller.dart';
import 'package:love_space/features/album/album_page.dart';
import 'package:love_space/features/album/album_viewer_page.dart';
import 'package:love_space/features/album/photo_map_page.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final ResponseBody Function(RequestOptions options) handler;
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
    return handler(options);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );

Map<String, Object> _photoJson(String id, {required String recordId}) => {
      'id': id,
      'name': '$id.jpg',
      'mime': 'image/jpeg',
      'owner': 'u1',
      'status': 'ready',
      'preview': '$id.preview.jpg',
      'record_id': recordId,
      'date': '',
      'caption': '',
      'created': 100.0,
    };

Map<String, Object> _recordJson(
  String id, {
  required String author,
  bool albumOnly = false,
  List<String> media = const ['p1'],
}) =>
    {
      'id': id,
      'kind': 'post',
      'author': author,
      'body': {
        'content': albumOnly ? '' : '正式动态',
        'media': media,
        if (albumOnly) 'album_only': true,
      },
      'created': 100.0,
      'updated': 100.0,
      'media': const <Object>[],
    };

/// 驱动 HoldToConfirmButton 走满 1.5s 进度环 + 450ms 驻留回调（不依赖 pumpAndSettle，
/// 避免后台 CachedNetworkImage 无限占位动画导致 settle 超时）。
Future<void> _holdToDelete(WidgetTester tester) async {
  final btn = find.byType(HoldToConfirmButton);
  expect(btn, findsOneWidget);
  final g = await tester.startGesture(tester.getCenter(btn));
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump(const Duration(milliseconds: 1600));
  await tester.pump(const Duration(milliseconds: 550));
  await g.up();
  await tester.pump();
}

void main() {
  group('① 纯逻辑权限裁定', () {
    test('仅 album_only=true 且作者本人允许在相册删除', () {
      final mineDirect = AlbumRecordMeta.fromRecordJson(
          _recordJson('r1', author: 'u1', albumOnly: true));
      final formalPost = AlbumRecordMeta.fromRecordJson(
          _recordJson('r2', author: 'u1', albumOnly: false));
      final partnerDirect = AlbumRecordMeta.fromRecordJson(
          _recordJson('r3', author: 'u2', albumOnly: true));

      expect(canDeleteAlbumPhoto(mineDirect, 'u1'), isTrue);
      expect(canDeleteAlbumPhoto(formalPost, 'u1'), isFalse);
      expect(canDeleteAlbumPhoto(partnerDirect, 'u1'), isFalse);
      expect(canDeleteAlbumPhoto(mineDirect, ''), isFalse);
      expect(canDeleteAlbumPhoto(null, 'u1'), isFalse);
    });
  });

  group('② 网格长按入口与删除链路', () {
    testWidgets('直传照片（本人）：长按出确认，走 DELETE 并从列表与地图计数移除',
        (tester) async {
      bool deleted = false;
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == '/api/photos') {
          return _json(deleted ? [] : [_photoJson('p1', recordId: 'r-direct')]);
        }
        if (o.uri.path == '/api/records/r-direct') {
          if (o.method == 'DELETE') {
            deleted = true;
            return _json({'ok': true});
          }
          return _json(_recordJson('r-direct', author: 'u1', albumOnly: true));
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(
        baseUrl: 'https://test.local',
        validateStatus: api.validateAppStatus,
      ))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
        albumCurrentUserIdProvider.overrideWith((ref) => 'u1'),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage(active: true)),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(container.read(albumControllerProvider).photos.length, 1);
      final revBefore = container.read(albumPhotoRevisionProvider);

      // 长按网格照片
      await tester.longPress(find.byWidgetPredicate(
          (w) => w is Hero && w.tag == albumHeroTag('p1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('删除照片'), findsOneWidget);
      expect(find.textContaining('回收站'), findsOneWidget);
      await _holdToDelete(tester);
      await tester.pump(const Duration(milliseconds: 50));

      expect(deleted, isTrue);
      expect(adapter.requests.any((r) =>
          r.method == 'DELETE' && r.uri.path == '/api/records/r-direct'), isTrue);
      expect(container.read(albumControllerProvider).photos, isEmpty);
      expect(container.read(albumPhotoRevisionProvider), revBefore + 1);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('正式动态照片 & 对方直传照片：网格长按不显示删除入口', (tester) async {
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == '/api/photos') {
          return _json([
            _photoJson('p-post', recordId: 'r-post'),
            _photoJson('p-partner', recordId: 'r-partner'),
          ]);
        }
        if (o.uri.path == '/api/records/r-post') {
          return _json(_recordJson('r-post', author: 'u1', albumOnly: false));
        }
        if (o.uri.path == '/api/records/r-partner') {
          return _json(_recordJson('r-partner', author: 'u2', albumOnly: true));
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(
        baseUrl: 'https://test.local',
        validateStatus: api.validateAppStatus,
      ))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
        albumCurrentUserIdProvider.overrideWith((ref) => 'u1'),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage(active: true)),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final postTile = find.byWidgetPredicate(
          (w) => w is Hero && w.tag == albumHeroTag('p-post'));
      final partnerTile = find.byWidgetPredicate(
          (w) => w is Hero && w.tag == albumHeroTag('p-partner'));
      expect(postTile, findsOneWidget);
      expect(partnerTile, findsOneWidget);

      // 长按正式动态照片 → 不出删除弹层
      await tester.longPress(postTile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('删除照片'), findsNothing);

      // 长按对方直传照片 → 不出删除弹层
      await tester.longPress(partnerTile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('删除照片'), findsNothing);
      expect(adapter.requests.any((r) => r.method == 'DELETE'), isFalse);
    });
  });

  group('③ 查看器删除入口与地图联动', () {
    testWidgets('查看器：本人直传有删除钮，正式动态与对方直传无删除钮', (tester) async {
      final photos = parsePhotos([
        _photoJson('p-mine', recordId: 'r-mine'),
        _photoJson('p-post', recordId: 'r-post'),
        _photoJson('p-other', recordId: 'r-other'),
      ]);
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == '/api/records/r-mine') {
          return _json(_recordJson('r-mine', author: 'u1', albumOnly: true));
        }
        if (o.uri.path == '/api/records/r-post') {
          return _json(_recordJson('r-post', author: 'u1', albumOnly: false));
        }
        if (o.uri.path == '/api/records/r-other') {
          return _json(_recordJson('r-other', author: 'u2', albumOnly: true));
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(
        baseUrl: 'https://test.local',
        validateStatus: api.validateAppStatus,
      ))
        ..httpClientAdapter = adapter;

      for (final (idx, shouldFind) in [(0, true), (1, false), (2, false)]) {
        final container = ProviderContainer(overrides: [
          api.dioProvider.overrideWith((ref) async => dio),
          chatBaseProvider.overrideWith((ref) async => ''),
          mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
          albumCurrentUserIdProvider.overrideWith((ref) => 'u1'),
        ]);
        addTearDown(container.dispose);

        await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: AlbumViewerPage(photos: photos, initialIndex: idx),
          ),
        ));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const Key('album-viewer-delete')),
          shouldFind ? findsOneWidget : findsNothing,
        );
      }
    });

    testWidgets('删除后列表与照片地图（PhotoMapPage）数据源同步消失', (tester) async {
      bool deleted = false;
      int mapCalls = 0;
      final photos = parsePhotos([_photoJson('p1', recordId: 'r-map')]);
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == '/api/photos/map') {
          mapCalls++;
          return _json(deleted
              ? {
                  'coord_sys': 'gcj02',
                  'total_with_gps': 0,
                  'bounds': null,
                  'clusters': <Object>[],
                }
              : {
                  'coord_sys': 'gcj02',
                  'total_with_gps': 1,
                  'bounds': {
                    'min_lat': 31.2,
                    'max_lat': 31.2,
                    'min_lng': 121.4,
                    'max_lng': 121.4,
                  },
                  'clusters': [
                    {
                      'id': 'p_p1',
                      'lat': 31.2,
                      'lng': 121.4,
                      'count': 1,
                      'cover_id': 'p1',
                      'photo_ids': ['p1'],
                    }
                  ],
                });
        }
        if (o.uri.path == '/api/photos') {
          return _json(deleted ? [] : [_photoJson('p1', recordId: 'r-map')]);
        }
        if (o.uri.path == '/api/records/r-map') {
          if (o.method == 'DELETE') {
            deleted = true;
            return _json({'ok': true});
          }
          return _json(_recordJson('r-map', author: 'u1', albumOnly: true));
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(
        baseUrl: 'https://test.local',
        validateStatus: api.validateAppStatus,
      ))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
        albumCurrentUserIdProvider.overrideWith((ref) => 'u1'),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PhotoMapPage()),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(mapCalls, 1);
      expect(find.text('照片地图 · 1 张'), findsOneWidget);

      // 模拟查看器内点删除直传照片
      final navigatorCtx = tester.element(find.byType(PhotoMapPage));
      Navigator.of(navigatorCtx).push(MaterialPageRoute<void>(
        builder: (_) => AlbumViewerPage(photos: photos, initialIndex: 0),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.byKey(const Key('album-viewer-delete')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await _holdToDelete(tester);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(deleted, isTrue);
      expect(mapCalls, greaterThanOrEqualTo(2),
          reason: '删除直传照片后照片地图必须立即重拉');
      expect(find.text(PhotoMapEmptyState.title), findsOneWidget,
          reason: '唯一带定位照片被删后地图不得留点，应退回空态');
      await tester.pump(const Duration(seconds: 3));
    });
  });
}
