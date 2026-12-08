/// 2.9.8 相册页布局优化 · 端侧守卫测试。
///
/// 覆盖：
/// 1. 纯逻辑：albumGridCellSize（3/4 列左右 12dp 对称）、albumGridScrollOffset（3/4 列）、
///    monthGroupJumpOffset（第 0 组=headerOffset，后续组准确累加）；
/// 2. 结构与交互守卫：
///    - 无 FloatingActionButton；
///    - 按时间视图无排序开关，使用 SliverMainAxisGroup + SliverPersistentHeader（吸顶月头带张数、可唤出月份快跳）；
///    - 地图胶囊 Key('album-map-entry') 带「地图」文案且 context.push('/album/map')；
///    - 密度切换钮 Key('album-grid-density') 切换 3 ↔ 4 列并更新 SliverGrid；
///    - 按相册分类视图超 60 张触底触发 loadMore 分页加载（解 60 张截断）；
///    - 首访长按提示条 Key('album-longpress-hint') 点「知道了」消失并持久化；
///    - 错态显示「重新加载」按钮、空相册显示「查看全部照片」按钮；
///    - 源码护栏：lib/features/album/ 全部文件零 BackdropFilter。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:love_space/core/album/album_data.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/features/album/album_controller.dart';
import 'package:love_space/features/album/album_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final ResponseBody Function(RequestOptions options, int callIndex) handler;
  final List<RequestOptions> requests = [];
  int calls = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options, calls++);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );

Map<String, Object?> _photoJson(
  String id, {
  double created = 1764547200.0,
  double? takenAt = 1764547200.0,
}) =>
    {
      'id': id,
      'name': '$id.jpg',
      'mime': 'image/jpeg',
      'owner': 'u1',
      'status': 'ready',
      'preview': '$id.preview.jpg',
      'record_id': 'rec-$id',
      'date': '',
      'caption': '',
      'created': created,
      'taken_at': takenAt,
    };

Widget _wrapAlbum(ProviderContainer container) => UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage(active: true)),
    );

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('① 纯逻辑单测（网格单元与月份快跳）', () {
    test('albumGridCellSize：3 列与 4 列保持左右 12dp 对称间距', () {
      // 393 屏宽：3 列左右 12、间距 4 → (393 - 24 - 8) / 3 = 120.333...
      final c3 = albumGridCellSize(393, columns: 3, hPad: 12, spacing: 4);
      expect(c3 * 3 + 24 + 4 * 2, closeTo(393.0, 1e-6));

      // 4 列左右 12、间距 3 → (393 - 24 - 9) / 4 = 90.0
      final c4 = albumGridCellSize(393, columns: 4, hPad: 12, spacing: 3);
      expect(c4, closeTo(90.0, 1e-6));
      expect(c4 * 4 + 24 + 3 * 3, closeTo(393.0, 1e-6));
    });

    test('albumGridScrollOffset：支持 3 列与 4 列换行定位', () {
      const cell = 90.0, spacing = 3.0, viewport = 400.0, max = 2000.0;
      // 3 列下 index=9 在第 3 行；4 列下 index=9 在第 2 行
      final off3 = albumGridScrollOffset(9,
          columns: 3,
          cellSize: cell,
          spacing: spacing,
          viewportHeight: viewport,
          maxScrollExtent: max);
      final off4 = albumGridScrollOffset(9,
          columns: 4,
          cellSize: cell,
          spacing: spacing,
          viewportHeight: viewport,
          maxScrollExtent: max);
      expect(off3, greaterThan(off4));
      expect(off4, closeTo(2 * (cell + spacing) - (viewport - cell) / 2, 1e-6));
    });

    test('monthGroupJumpOffset：第 0 组为 headerOffset，后续组按行数精确累加', () {
      List<PhotoItem> items(int n) => [
            for (var i = 0; i < n; i++) PhotoItem(id: 'p$i'),
          ];
      final groups = [
        PhotoMonthGroup(key: '2026-12', label: '2026 年 12 月', photos: items(4)), // 3 cols → 2 rows
        PhotoMonthGroup(key: '2026-11', label: '2026 年 11 月', photos: items(3)), // 3 cols → 1 row
        PhotoMonthGroup(key: '2026-10', label: '2026 年 10 月', photos: items(1)),
      ];
      const cell = 100.0, spacing = 4.0, headerH = 38.0, headerOff = 74.0;

      expect(
        monthGroupJumpOffset(groups, 0,
            columns: 3,
            cellSize: cell,
            spacing: spacing,
            headerHeight: headerH,
            headerOffset: headerOff),
        74.0,
      );
      // 组 1 = 74 + (38 + 2*100 + 1*4 + 4) = 320
      expect(
        monthGroupJumpOffset(groups, 1,
            columns: 3,
            cellSize: cell,
            spacing: spacing,
            headerHeight: headerH,
            headerOffset: headerOff),
        closeTo(320.0, 1e-6),
      );
      // 组 2 = 320 + (38 + 1*100 + 0 + 4) = 462
      expect(
        monthGroupJumpOffset(groups, 2,
            columns: 3,
            cellSize: cell,
            spacing: spacing,
            headerHeight: headerH,
            headerOffset: headerOff),
        closeTo(462.0, 1e-6),
      );
    });
  });

  group('② 结构与回归守卫', () {
    testWidgets('无 FloatingActionButton、无排序条，地图胶囊可跳转 /album/map',
        (tester) async {
      final adapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/photos') {
          return _json([_photoJson('p1')]);
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(container.dispose);

      String pushedRoute = '';
      final router = GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(path: '/', builder: (_, _) => const AlbumPage(active: true)),
          GoRoute(
            path: '/album/map',
            builder: (_, state) {
              pushedRoute = '/album/map';
              return const Scaffold(body: Text('地图目标页'));
            },
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(routerConfig: router),
      ));
      await tester.pumpAndSettle();

      expect(find.byType(FloatingActionButton), findsNothing,
          reason: '已移除与悬浮 Dock 撞车的右下角 FAB');

      // 地图胶囊含「地图」文案并可 push 至 /album/map
      final mapBtn = find.byKey(const Key('album-map-entry'));
      expect(mapBtn, findsOneWidget);
      expect(find.descendant(of: mapBtn, matching: find.text('地图')), findsOneWidget);

      await tester.tap(mapBtn);
      await tester.pumpAndSettle();
      expect(pushedRoute, '/album/map');
      expect(find.text('地图目标页'), findsOneWidget);
    });

    testWidgets('密度切换钮 Key(album-grid-density) 切换 3 ↔ 4 列并更新 SliverGrid',
        (tester) async {
      final adapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/photos') {
          return _json([_photoJson('p1'), _photoJson('p2'), _photoJson('p3'), _photoJson('p4')]);
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapAlbum(container));
      await tester.pumpAndSettle();

      SliverGrid grid() => tester.widget<SliverGrid>(find.byType(SliverGrid));
      SliverGridDelegateWithFixedCrossAxisCount delegate() =>
          grid().gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;

      expect(delegate().crossAxisCount, 3);
      await tester.tap(find.byKey(const Key('album-grid-density')));
      await tester.pumpAndSettle();
      expect(delegate().crossAxisCount, 4);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('album_grid_cols'), 4);

      await tester.tap(find.byKey(const Key('album-grid-density')));
      await tester.pumpAndSettle();
      expect(delegate().crossAxisCount, 3);
    });

    testWidgets('按相册分类视图超 60 张触底触发 loadMore 分页加载（解 60 张截断）',
        (tester) async {
      tester.view.physicalSize = const Size(393, 859);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final adapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/photos') {
          final cursor = o.queryParameters['cursor'];
          if (cursor == null || cursor.isEmpty) {
            return _json({
              'items': [
                for (var i = 0; i < 60; i++)
                  _photoJson('p$i', created: 2000.0 - i),
              ],
              'next_cursor': 'cursor-page-2',
              'has_more': true,
              'total': 75,
            });
          }
          return _json({
            'items': [
              for (var i = 60; i < 75; i++)
                _photoJson('p$i', created: 2000.0 - i),
            ],
            'next_cursor': null,
            'has_more': false,
            'total': 75,
          });
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapAlbum(container));
      await tester.pumpAndSettle();

      expect(container.read(albumControllerProvider).photos.length, 60);
      expect(container.read(albumControllerProvider).hasMore, isTrue);

      // 向下滚到底触发 loadMore()
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -3500));
      await tester.pump();
      await tester.pumpAndSettle();

      final photoReqs = adapter.requests
          .where((r) => r.uri.path == '/api/photos')
          .toList();
      expect(photoReqs.any((r) => r.queryParameters['cursor'] == 'cursor-page-2'),
          isTrue,
          reason: '按相册分类视图触底必须请求下一页游标');
      expect(container.read(albumControllerProvider).photos.length, 75);
      expect(find.text('共 75 张照片'), findsOneWidget);
    });

    testWidgets('按时间视图：SliverMainAxisGroup + 吸顶月头带张数、可唤出月份快跳且无排序条',
        (tester) async {
      final tDec = DateTime(2026, 12, 10).millisecondsSinceEpoch / 1000;
      final tNov = DateTime(2026, 11, 10).millisecondsSinceEpoch / 1000;
      final adapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/photos') {
          return _json([
            _photoJson('p1', takenAt: tDec),
            _photoJson('p2', takenAt: tDec - 100),
            _photoJson('p3', takenAt: tNov),
          ]);
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapAlbum(container));
      await tester.pumpAndSettle();

      await tester.tap(find.text('按时间'));
      await tester.pumpAndSettle();

      expect(find.text('按上传'), findsNothing);
      expect(find.text('按拍摄'), findsNothing);
      expect(find.byType(SliverMainAxisGroup), findsNWidgets(2));
      expect(find.text('2026 年 12 月'), findsOneWidget);
      expect(find.text('2 张'), findsOneWidget);
      expect(find.text('2026 年 11 月'), findsOneWidget);
      expect(find.text('1 张'), findsOneWidget);

      // 点击吸顶月头打开底部月份快跳选择单
      await tester.tap(find.text('2026 年 12 月'));
      await tester.pumpAndSettle();
      expect(find.text('跳到月份'), findsOneWidget);
      expect(find.text('2026 年 11 月（1 张）'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('跳到月份'), findsNothing);

      await tester.tap(find.text('2026 年 12 月'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2026 年 11 月（1 张）'));
      await tester.pumpAndSettle();
      expect(find.text('跳到月份'), findsNothing);
    });

    testWidgets('首访显示长按提示条，点「知道了」消失并持久化', (tester) async {
      final adapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/photos') return _json([_photoJson('p1')]);
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapAlbum(container));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('album-longpress-hint')), findsOneWidget);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('album-longpress-hint')), findsNothing);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('album_longpress_hint_dismissed'), isTrue);
    });

    testWidgets('错态显示「重新加载」按钮', (tester) async {
      final errAdapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/photos') {
          return _json({'detail': '服务暂时不可用'}, 503);
        }
        return _json([]);
      });
      final errDio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = errAdapter;
      final c1 = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => errDio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(c1.dispose);

      await tester.pumpWidget(_wrapAlbum(c1));
      await tester.pumpAndSettle();
      expect(find.text('重新加载'), findsOneWidget);
    });

    testWidgets('空相册显示「上传到本相册」与「查看全部照片」', (tester) async {
      final emptyAdapter = _FakeAdapter((o, _) {
        if (o.uri.path == '/api/records') {
          if (o.queryParameters['kind'] == 'album') {
            return _json([
              {
                'id': 'a1',
                'kind': 'album',
                'author': 'u1',
                'body': {'title': '空画册', 'media': <Object>[]},
                'created': 1.0,
                'updated': 1.0,
                'media': <Object>[],
              }
            ]);
          }
          return _json([]);
        }
        return _json([]);
      });
      final emptyDio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = emptyAdapter;
      final c2 = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => emptyDio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
      ]);
      addTearDown(c2.dispose);

      await tester.pumpWidget(_wrapAlbum(c2));
      await tester.pumpAndSettle();
      await tester.tap(find.text('空画册'));
      await tester.pumpAndSettle();
      expect(find.text('上传到本相册'), findsOneWidget);
      expect(find.text('查看全部照片'), findsOneWidget);

      // 点「上传到本相册」走传照片专属 sheet 并预选当前相册（不走发动态 composer）
      await tester.tap(find.text('上传到本相册'));
      await tester.pumpAndSettle();
      expect(find.text('传照片'), findsOneWidget);
      expect(find.byKey(const Key('photo-upload-grid')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('photo-album-field')),
          matching: find.text('空画册'),
        ),
        findsOneWidget,
      );
      Navigator.of(tester.element(find.text('传照片'))).pop();
      await tester.pumpAndSettle();

      // 点右上角相机按钮同样走传照片专属 sheet 并预选当前相册
      await tester.tap(find.byKey(const Key('album-upload-entry')));
      await tester.pumpAndSettle();
      expect(find.text('传照片'), findsOneWidget);
      expect(find.byKey(const Key('photo-upload-grid')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('photo-album-field')),
          matching: find.text('空画册'),
        ),
        findsOneWidget,
      );
    });

    test('源码护栏：album_page 上传入口统一走 showPhotoUploadSheet，不走 showComposerSheet',
        () {
      final src = File('lib/features/album/album_page.dart').readAsStringSync();
      expect(src.contains('showPhotoUploadSheet('), isTrue);
      expect(src.contains('showComposerSheet('), isFalse);
    });

    test('源码护栏：lib/features/album/ 全部文件零 BackdropFilter', () {
      final dir = Directory('lib/features/album');
      expect(dir.existsSync(), isTrue);
      for (final f in dir.listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart')) continue;
        final src = f.readAsStringSync();
        expect(src.contains('BackdropFilter'), isFalse,
            reason: '${f.path} 禁止出现 BackdropFilter（玻璃白名单不扩容）');
      }
    });
  });
}
