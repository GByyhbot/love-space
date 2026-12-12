import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/chat/chat_state.dart';
import 'package:love_space/core/notify/notify_decision.dart';
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/core/watch/hpp_client_engine.dart';
import 'package:love_space/core/watch/watch_models.dart';
import 'package:love_space/core/watch/watch_api.dart';
import 'package:love_space/features/auth/auth_state.dart'
    show AuthNotifier, AuthPhase, MeData, SpaceUser, authProvider;
import 'package:love_space/features/chat/chat_toast.dart';
import 'package:love_space/features/chat/media_bubble_widgets.dart';
import 'package:love_space/features/watch/watch_browser_page.dart';
import 'package:love_space/features/watch/watch_plugin_manager_page.dart';
import 'package:love_space/features/watch/watch_room_page.dart';

class _FakeAuth extends AuthNotifier {
  @override
  AuthPhase build() {
    me = const MeData(
      user: SpaceUser(id: 'u1', name: '小兔', username: 'u1'),
      users: [
        SpaceUser(id: 'u1', name: '小兔', username: 'u1'),
        SpaceUser(id: 'u2', name: '小熊', username: 'u2'),
      ],
      spaceName: '小空间',
      spaceRaw: {},
      spaceSince: '2024-01-01',
    );
    return AuthPhase.authed;
  }
}

class _FakeSse extends SseClient {
  @override
  SseState build() => const SseState(phase: SsePhase.idle);
  @override
  void start() {}
}

class _NoTimerToast extends ChatToastController {
  @override
  void show(String text, {ChatToastTone tone = ChatToastTone.info}) {
    state = ChatToastMessage(id: 1, text: text, tone: tone);
  }
}

class _MemStore implements ChatPersistence {
  @override
  Future<void> saveRecords(List<ChatRecord> rs) async {}
  @override
  Future<List<ChatRecord>> loadRecords() async => const [];
  @override
  Future<void> upsertPending(ChatPending p) async {}
  @override
  Future<void> deletePending(String clientId) async {}
  @override
  Future<List<ChatPending>> loadPending() async => const [];
  @override
  Future<void> saveMySticker(String userId, String mid, String name) async {}
  @override
  Future<void> deleteMySticker(String userId, String mid) async {}
  @override
  Future<List<(String, String)>> loadMyStickers(String userId) async => const [];
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);
  final Object Function(RequestOptions o) handler;
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      jsonEncode(handler(options)),
      200,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );
  }
}

class _FakeHppBridge implements HppNativeBridge {
  String? lastSubscription;
  String? lastCode;
  bool configurable = false;
  Map<String, dynamic>? lastSettings;
  Map<String, dynamic>? lastEndpoint;

  @override
  Future<void> clearCookies(String subscriptionId, String pluginId) async {}


  @override
  Future<String> httpGetText(String url, {Map<String, String>? headers}) async {
    if (url.endsWith('duplicate.js')) return '// bfzy duplicate';
    if (url.endsWith('manifest.json')) {
      return jsonEncode({
        'name': 'HGhub-Plugin',
        'plugins': [
          {'id': 'bfzy.source', 'name': '暴风资源', 'version': '1.0.4', 'url': 'https://example.com/bfzy.js'},
          {'id': 'cg91.source', 'name': '91吃瓜', 'version': '1.0.2', 'url': 'https://example.com/cg91.js'},
        ],
      });
    }
    if (url.endsWith('bfzy.js')) return '// bfzy plugin';
    if (url.endsWith('cg91.js')) return '// cg91 plugin';
    return '';
  }

  @override
  Future<Uint8List> fetchBytes(
    String url, {
    Map<String, String>? headers,
    Map<String, dynamic>? transform,
  }) async =>
      Uint8List(0);

  @override
  Future<Map<String, dynamic>> meta(
    String code, {
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
  }) async {
    if (code.contains('bfzy')) {
      return {
        'meta': {
          'id': 'bfzy.source',
          'name': '暴风资源',
          'version': '1.0.4',
          'mature': false,
          if (configurable) ...{
            'settings': [
              {'key': 'apiKey', 'type': 'password'},
              {'key': 'limit', 'type': 'integer', 'min': 1},
            ],
            'endpoints': [{'url': 'https://first.example'}, {'url': 'https://second.example'}],
          },
          'defaultHeaders': {'Referer': 'https://bfzy.example/'},
        },
        'caps': ['home', 'categories', 'search'],
      };
    }
    return {
      'meta': {'id': 'cg91.source', 'name': '91吃瓜', 'version': '1.0.2', 'mature': true},
      'caps': ['categories', 'search'],
    };
  }

  @override
  Future<Map<String, dynamic>> invoke({
    required String pluginId,
    required String subscriptionId,
    required String code,
    required String method,
    Map<String, dynamic>? params,
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
    int timeoutMs = 35000,
  }) async {
    lastSubscription = subscriptionId;
    lastCode = code;
    lastSettings = settings;
    lastEndpoint = endpoint;
    if (method == 'home.getSections') return {'items': []};
    if (method == 'catalog.getCategories') return {'items': []};
    if (method == 'media.resolvePlayback') {
      return {
        'servers': [
          {'id': 's1', 'label': '主线'},
        ],
        'streams': [
          {
            'kind': 'media',
            'format': 'hls',
            'label': '1080P',
            'url': 'https://cdn.example.com/video/master.m3u8',
            'serverId': 's1',
            'headers': {'Referer': 'https://cdn.example.com/'},
          },
        ],
      };
    }
    return {};
  }
}

List<dynamic> _overrides(
  Object Function(RequestOptions o) handler, {
  required Directory pluginsDir,
  HppNativeBridge? bridge,
}) {
  final dio = Dio(BaseOptions(
    baseUrl: 'https://test.local',
    validateStatus: api.validateAppStatus,
  ))..httpClientAdapter = _Adapter(handler);
  return [
    api.dioProvider.overrideWith((ref) async => dio),
    chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
    mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{'Cookie': 'session=secret'}),
    authProvider.overrideWith(_FakeAuth.new),
    sseProvider.overrideWith(_FakeSse.new),
    sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
    chatToastProvider.overrideWith(_NoTimerToast.new),
    chatPersistenceProvider.overrideWith((ref) async => _MemStore()),
    hppNativeBridgeProvider.overrideWithValue(bridge ?? _FakeHppBridge()),
    hppPluginsDirProvider.overrideWithValue(() async => pluginsDir),
  ];
}

void main() {
  test('WatchState / WatchSourceCatalog / ChatWatchInvite 模型解析与通知路由', () {
    final st = WatchState.fromJson({
      'source_type': 'hpp',
      'plugin_id': 'bfzy.source',
      'item_id': '123',
      'episode_label': '第2集',
      'title': '测试剧',
      'playing': true,
      'position': 42.5,
    });
    expect(st.hasRemoteSource, isTrue);
    expect(st.displayName, '测试剧 · 第2集');

    final inv = ChatWatchInvite.fromJson({'v': 1, 'title': '一起看电影', 'source_label': '暴风'});
    final rec = ChatRecord(
      id: 'c1',
      author: 'u2',
      created: 1700000000,
      updated: 1700000000,
      body: ChatBody(watchInvite: inv),
    );
    expect(chatVisualOf(rec).watchInvite, inv);
    expect(chatNotifySnippet(rec), '[一起看] 一起看电影');
    expect(kNoticeRoutes['watch'], '/watch');
  });

  test('源码护栏：禁止 SliderTheme，⊕面板替换为一起看且保持 16 格', () {
    final composeSrc = File('lib/features/chat/chat_compose.dart').readAsStringSync();
    expect(composeSrc.contains("('watch', Icons.live_tv_rounded, '一起看')"), isTrue);
    expect(composeSrc.contains('情侣摆拍'), isFalse);

    for (final path in [
      'lib/features/watch/watch_room_page.dart',
      'lib/features/watch/watch_browser_page.dart',
      'lib/features/watch/watch_plugin_manager_page.dart',
    ]) {
      final src = File(path).readAsStringSync();
      expect(src.contains('SliderTheme'), isFalse, reason: '$path 禁止使用 SliderTheme');
    }
  });

  testWidgets('WatchInviteCardView 渲染并点击跳转到 /watch', (tester) async {
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(
            body: Center(
              child: WatchInviteCardView(
                invite: ChatWatchInvite(v: 1, title: '狂飙'),
              ),
            ),
          ),
        ),
        GoRoute(
          path: '/watch',
          builder: (_, _) => const Scaffold(body: Text('WATCH_ROOM_DEST')),
        ),
      ],
    );
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    expect(find.text('邀请你一起看'), findsOneWidget);
    expect(find.textContaining('狂飙'), findsOneWidget);
    await tester.tap(find.text('邀请你一起看'));
    await tester.pumpAndSettle();
    expect(find.text('WATCH_ROOM_DEST'), findsOneWidget);
  });

  testWidgets('WatchRoomPage / WatchBrowserPage / WatchPluginManagerPage 手机本地 HPP 运行与直连播放', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final tmpDir = Directory.systemTemp.createTempSync('watch_hpp_test_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final calls = <String>[];
    final ov = _overrides(
      (o) {
        calls.add('${o.method} ${o.uri.path}');
        if (o.uri.path == '/api/watch') return <String, dynamic>{};
        if (o.uri.path == '/api/records') return <dynamic>[];
        if (o.uri.path == '/api/drama-sources') {
          return {
            'services': [
              {
                'id': 'capy',
                'name': 'Capy',
                'base': 'http://192.168.31.95:8788',
                'online': true,
                'providers': [
                  {
                    'key': 'capy:hongguo',
                    'id': 'hongguo',
                    'name': '红果短剧',
                    'title': '红果短剧',
                    'enabled': true,
                    'usable': true,
                    'categories': [{'id': 'short', 'label': '短剧'}],
                  },
                ],
              },
            ],
          };
        }
        return <String, dynamic>{};
      },
      pluginsDir: tmpDir,
    );

    await tester.pumpWidget(ProviderScope(
      key: const ValueKey('room'),
      overrides: [...ov.cast()],
      child: const MaterialApp(home: WatchRoomPage()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('一起看'), findsOneWidget);
    expect(find.text('边看边说…'), findsOneWidget);

    Future<void> pumpUntilLoaded() async {
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(ProviderScope(
      key: const ValueKey('browser'),
      overrides: [...ov.cast()],
      child: const MaterialApp(home: WatchBrowserPage()),
    ));
    await pumpUntilLoaded();
    expect(find.text('相册视频'), findsOneWidget);
    expect(find.text('暴风资源'), findsOneWidget);
    expect(find.text('红果短剧'), findsOneWidget);
    // HPP 在手机本地执行，不再调用服务端 /api/watch/hpp/* 接口
    expect(calls.any((c) => c.contains('/api/watch/hpp/')), isFalse);

    await tester.pumpWidget(ProviderScope(
      key: const ValueKey('manager'),
      overrides: [...ov.cast()],
      child: const MaterialApp(home: WatchPluginManagerPage()),
    ));
    await pumpUntilLoaded();
    expect(find.text('代理说明'), findsOneWidget);
    expect(find.text('保存代理'), findsNothing);
    expect(find.text('测试代理'), findsNothing);
    await tester.scrollUntilVisible(find.text('暴风资源'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('暴风资源'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('91吃瓜'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('91吃瓜'), findsOneWidget);
  });

  test('WatchPlaybackInfo 解析直链与独立请求头（不含服务端 Cookie）', () async {
    SharedPreferences.setMockInitialValues({});
    final tmpDir = Directory.systemTemp.createTempSync('watch_hpp_pb_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));
    final bridge = _FakeHppBridge();
    final engine = HppClientEngine(bridge, () async => tmpDir);
    await engine.syncSubscriptions();
    await engine.addSubscription('https://example.com/duplicate.js');
    final pb = await engine.playback('bfzy.source', 'vid1', episodeId: 'ep1');
    expect(bridge.lastSubscription, kDefaultHppSubId);
    expect(bridge.lastCode, '// bfzy plugin');
    expect(pb.streams.length, 1);
    expect(pb.streams.first.url, 'https://cdn.example.com/video/master.m3u8');
    expect(pb.streams.first.headers['Referer'], 'https://cdn.example.com/');
    expect(pb.streams.first.headers.containsKey('Cookie'), isFalse);
  });

  test('Happy Capy 连续解析不同片源时兼容文本年份、空值、封面及分页', () {
    for (final year in [2026, '2025', '', null, '未知', 'NaN', 'Infinity', 2024.0]) {
      final items = [
        WatchMediaItem.fromJson({'year': year, 'poster': '/api/watch/image?t=x', 'rating': '8.5'}),
        WatchMediaItem.fromJson({'year': '2023', 'remark': '更新中', 'desc': '简介'}),
      ];
      expect(items.first.year, int.tryParse(year.toString()) ?? (year == 2024.0 ? 2024 : null));
      expect(items.first.cover, '/api/watch/image?t=x');
      expect(items.first.score, 8.5);
      expect(items.last.year, 2023);
      expect(items.last.badge, '更新中');
      expect(items.last.description, '简介');
    }
    expect(capyHasMore({'pageCount': '2'}, 1), true);
    expect(capyHasMore({'pageCount': 2}, 2), false);
    expect(capyHasMore({'hasMore': false, 'pageCount': 2}, 1), false);
    final detail = WatchMediaDetail.fromCapyJson({
      'year': '', 'poster': 'cover.jpg',
      'episodes': [{'n': '3'}, {'n': ''}],
    });
    expect(detail.cover, 'cover.jpg');
    expect(detail.playlists.single.episodes.first.index, 3);
    expect(detail.playlists.single.episodes.last.index, 2);
  });

  test('Capy 主封面和备用封面保留独立地址', () {
    final item = WatchMediaItem.fromJson({
      'poster': '/api/watch/image?t=signed',
      'cover_fallback': 'https://img.example/1.jpg',
      'cover_headers': {'Referer': 'https://site.example/'},
    });
    expect(item.cover, '/api/watch/image?t=signed');
    expect(item.coverFallback, 'https://img.example/1.jpg');
    expect(item.coverHeaders['Referer'], 'https://site.example/');
  });

  test('插件参数独立保存、跨同步保留，恢复默认后不再传递密钥', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final tmp = Directory.systemTemp.createTempSync('hpp_options_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final bridge = _FakeHppBridge()..configurable = true;
    final engine = HppClientEngine(bridge, () async => tmp);
    const id = 'bfzy.source';
    await engine.syncSubscriptions();
    final config = await engine.pluginSettings(id);
    expect(config.fields.first.secret, isTrue);
    await engine.savePluginSettings(id, config, {'apiKey': 'test-private', 'limit': '3'}, 'https://second.example');
    await engine.syncSubscriptions();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('watch_hpp_config_v1'), isNot(contains('test-private')));
    await engine.playback(id, 'video');
    expect(bridge.lastSettings, {'apiKey': 'test-private', 'limit': 3});
    expect(bridge.lastEndpoint?['url'], 'https://second.example');
    await engine.savePluginSettings(id, config, {}, null, reset: true);
    await engine.playback(id, 'video');
    expect(bridge.lastSettings, isEmpty);
    expect(bridge.lastEndpoint?['url'], 'https://first.example');
  });

  test('iOS 服务端兼容模式只读插件目录和签名播放地址', () async {
    final tmp = Directory.systemTemp.createTempSync('watch_server_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final overrides = _overrides((o) {
      if (o.path == '/api/watch/hpp/catalog') {
        return {'plugins': [{'id': 'demo', 'name': 'Demo'}]};
      }
      if (o.path == '/api/drama-sources') return {'services': []};
      if (o.path == '/api/watch/hpp/demo/playback') {
        expect(o.queryParameters['media_id'], 'video');
        return {'streams': [{'format': 'hls', 'proxy_url': '/api/watch/stream?t=signed'}]};
      }
      throw StateError('unexpected route ${o.path}');
    }, pluginsDir: tmp);
    final container = ProviderContainer(overrides: [...overrides.cast(), serverHppProvider.overrideWithValue(true)]);
    addTearDown(container.dispose);
    final api = container.read(watchApiProvider);
    final catalog = await api.getSources();
    expect(catalog.enabledPlugins.single.id, 'demo');
    expect(catalog.subscriptions, isEmpty);
    final pb = await api.hppPlayback('demo', 'video');
    expect(pb.streams.single.proxyUrl, '/api/watch/stream?t=signed');
  });
}
