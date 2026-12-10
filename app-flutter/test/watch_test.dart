import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/chat/chat_state.dart';
import 'package:love_space/core/notify/notify_decision.dart';
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/core/watch/watch_models.dart';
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

List<dynamic> _overrides(Object Function(RequestOptions o) handler) {
  final dio = Dio(BaseOptions(
    baseUrl: 'https://test.local',
    validateStatus: api.validateAppStatus,
  ))..httpClientAdapter = _Adapter(handler);
  return [
    api.dioProvider.overrideWith((ref) async => dio),
    chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
    mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
    authProvider.overrideWith(_FakeAuth.new),
    sseProvider.overrideWith(_FakeSse.new),
    sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
    chatToastProvider.overrideWith(_NoTimerToast.new),
    chatPersistenceProvider.overrideWith((ref) async => _MemStore()),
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

  testWidgets('WatchRoomPage / WatchBrowserPage / WatchPluginManagerPage 渲染与交互', (tester) async {
    final calls = <String>[];
    final ov = _overrides((o) {
      calls.add('${o.method} ${o.uri.path}');
      if (o.uri.path == '/api/watch') return <String, dynamic>{};
      if (o.uri.path == '/api/records') return <dynamic>[];
      if (o.uri.path == '/api/watch/sources') {
        return {
          'proxy': {
            'proxy_url': 'http://192.168.31.8:7890',
            'effective_proxy_url': 'http://192.168.31.8:7890',
            'default_mode': 'direct',
            'manifest_use_proxy': true,
            'plugin_proxy': {},
          },
          'hpp': {
            'subscriptions': [
              {'id': 'hghub-default', 'name': 'HGhub-Plugin', 'url': 'https://example.com/m.json'}
            ],
            'plugins': [
              {
                'id': 'bfzy.source',
                'name': '暴风资源',
                'version': '1.0.4',
                'enabled': true,
                'mature': false,
                'caps': ['home', 'categories', 'search'],
                'proxy_mode': 'inherit',
                'resolved_proxy': false,
                'vpn_recommended': false,
              },
              {
                'id': 'cg91.source',
                'name': '91吃瓜',
                'version': '1.0.2',
                'enabled': true,
                'mature': true,
                'caps': ['categories', 'search'],
                'proxy_mode': 'inherit',
                'resolved_proxy': true,
                'vpn_recommended': true,
              },
            ],
          },
          'capy': {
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
                    'proxy_mode': 'inherit',
                    'resolved_proxy': false,
                  },
                ],
              },
            ],
          },
        };
      }
      if (o.uri.path == '/api/watch/hpp/bfzy.source/home') {
        return {'sections': []};
      }
      if (o.uri.path == '/api/watch/hpp/bfzy.source/categories') {
        return {'categories': []};
      }
      return <String, dynamic>{};
    });

    await tester.pumpWidget(ProviderScope(
      overrides: [...ov.cast()],
      child: const MaterialApp(home: WatchRoomPage()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('一起看'), findsOneWidget);
    expect(find.text('边看边说…'), findsOneWidget);

    await tester.pumpWidget(ProviderScope(
      overrides: [...ov.cast()],
      child: const MaterialApp(home: WatchBrowserPage()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('相册视频'), findsOneWidget);
    expect(find.text('暴风资源'), findsOneWidget);
    expect(find.text('红果短剧'), findsOneWidget);

    await tester.pumpWidget(ProviderScope(
      overrides: [...ov.cast()],
      child: const MaterialApp(home: WatchPluginManagerPage()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('VPN / 代理配置'), findsOneWidget);
    expect(find.textContaining('容器部署勿填 127.0.0.1'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('暴风资源'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('暴风资源'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('91吃瓜'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('91吃瓜'), findsOneWidget);
  });
}
