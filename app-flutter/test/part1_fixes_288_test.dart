import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/chat/chat_state.dart';
import 'package:love_space/core/sse/sse_client.dart'
    show SseClient, SseEvent, SsePhase, SseState, sseEventsProvider, sseProvider;
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/chat/chat_toast.dart'
    show ChatToastController, ChatToastHost, ChatToastMessage, ChatToastTone,
        chatToastProvider;
import 'package:love_space/features/chat/media_bubble_widgets.dart';
import 'package:love_space/features/chat/messages_page.dart';
import 'package:love_space/features/home/home_page.dart';
import 'package:love_space/features/timeline/image_viewer.dart';
import 'package:love_space/main.dart' show buildAppTheme;
import 'package:love_space/features/settings/settings_state.dart'
    show themeSeedColor;
import 'package:shared_preferences/shared_preferences.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);
  final ResponseBody Function(RequestOptions options) handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      handler(options);
}

ResponseBody _json(Object data) => ResponseBody.fromString(
      jsonEncode(data),
      200,
      headers: {
        Headers.contentTypeHeader: const <String>['application/json'],
      },
    );

class _FakeAuth extends AuthNotifier {
  _FakeAuth(this.data);
  final MeData data;
  @override
  AuthPhase build() {
    me = data;
    return AuthPhase.authed;
  }
}

class _FakeSse extends SseClient {
  @override
  SseState build() => const SseState(phase: SsePhase.connected);
  @override
  void start() {}
}

class _NoTimerToast extends ChatToastController {
  @override
  void show(String text, {ChatToastTone tone = ChatToastTone.info}) {
    state = ChatToastMessage(id: 1, text: text, tone: tone);
  }
}

class _MemChatStore implements ChatPersistence {
  _MemChatStore(this.records);
  final List<ChatRecord> records;
  @override
  Future<void> saveRecords(List<ChatRecord> rs) async {}
  @override
  Future<List<ChatRecord>> loadRecords() async => records;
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

void main() {
  testWidgets('2.8.8 聊天页图片点击进入 ImageViewerPage（支持缩放拖动）', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => null,
    );
    final nowSec = DateTime.now().millisecondsSinceEpoch / 1000.0;
    final imgMsg = ChatRecord.fromJson({
      'id': 'img-msg-1',
      'kind': 'chat',
      'author': 'u2',
      'body': {
        'content': '',
        'media': ['m-img-1'],
      },
      'created': nowSec - 60,
      'updated': nowSec - 60,
      'client_id': '',
      'media': [
        {
          'id': 'm-img-1',
          'name': 'pic.jpg',
          'mime': 'image/jpeg',
          'size': 123,
          'status': 'ready',
          'preview': '',
        }
      ],
    });
    final me = MeData(
      user: const SpaceUser(id: 'u1', name: '小禾', username: 'u1'),
      users: const [
        SpaceUser(id: 'u1', name: '小禾', username: 'u1'),
        SpaceUser(id: 'u2', name: '阿远', username: 'u2'),
      ],
      spaceName: '空间',
      spaceRaw: const <String, dynamic>{},
      spaceSince: '2024-01-01',
    );
    final dio = Dio(BaseOptions(baseUrl: 'https://t.local'))
      ..httpClientAdapter = _Adapter((o) {
        if (o.uri.path == '/api/records') return _json([imgMsg.toJson()]);
        return _json(<String, Object?>{});
      });

    final c = ProviderContainer(overrides: [
      authProvider.overrideWith(() => _FakeAuth(me)),
      api.dioProvider.overrideWith((ref) async => dio),
      api.baseProvider.overrideWith((ref) async => 'https://t.local'),
      // 保持 pending 避免 CachedNetworkImage 在单测离线触发 400
      chatBaseProvider.overrideWith((ref) => Completer<String>().future),
      mediaCookieHeadersProvider.overrideWith((ref) async => <String, String>{}),
      chatPersistenceProvider.overrideWith((ref) async => _MemChatStore([imgMsg])),
      sseProvider.overrideWith(_FakeSse.new),
      sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
      chatToastProvider.overrideWith(_NoTimerToast.new),
    ]);
    addTearDown(() async {
      c.dispose();
    });

    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(home: const MessagesPage()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final imgFinder = find.byType(MediaImageView);
    expect(imgFinder, findsOneWidget);

    await tester.tap(imgFinder);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.byType(ImageViewerPage), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.text('1 / 1'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('2.8.8 聊天页沉浸式照片壁纸浅色主题下：用户名纯白且输入胶囊高对比可见',
      (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => null,
    );
    final me = MeData(
      user: const SpaceUser(id: 'u1', name: '小禾', username: 'u1'),
      users: const [
        SpaceUser(id: 'u1', name: '小禾', username: 'u1'),
        SpaceUser(id: 'u2', name: '阿远', username: 'u2'),
      ],
      spaceName: '空间',
      spaceRaw: const <String, dynamic>{
        'chat_bg_users': <String, dynamic>{
          'u1': <String, dynamic>{'bg': 'photo', 'media': 'wp1', 'dim': 35},
        },
      },
      spaceSince: '2024-01-01',
    );
    final dio = Dio(BaseOptions(baseUrl: 'https://t.local'))
      ..httpClientAdapter = _Adapter((o) {
        if (o.uri.path == '/api/records') return _json(<Object>[]);
        return _json(<String, Object?>{});
      });
    final ctrl = StreamController<SseEvent>.broadcast();
    addTearDown(ctrl.close);

    final c = ProviderContainer(overrides: [
      authProvider.overrideWith(() => _FakeAuth(me)),
      api.dioProvider.overrideWith((ref) async => dio),
      api.baseProvider.overrideWith((ref) async => 'https://t.local'),
      chatBaseProvider.overrideWith((ref) => Completer<String>().future),
      mediaCookieHeadersProvider.overrideWith((ref) async => <String, String>{}),
      chatPersistenceProvider.overrideWith((ref) async => _MemChatStore(const [])),
      sseProvider.overrideWith(_FakeSse.new),
      sseEventsProvider.overrideWith((ref) => ctrl.stream),
      chatToastProvider.overrideWith(_NoTimerToast.new),
    ]);
    addTearDown(c.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        theme: buildAppTheme(themeSeedColor('rose', '', dark: false), Brightness.light),
        home: const MessagesPage(),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    ctrl.add(const SseEvent(raw: '', typing: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    final nameText = tester.widget<Text>(find.text('阿远'));
    expect(nameText.style?.color, Colors.white,
        reason: '沉浸态浅色模式顶栏用户名必须显式设为白色，避免深灰压黑底');

    final typingText = tester.widget<Text>(find.text('正在输入'));
    expect(typingText.style?.color, Colors.white,
        reason: '沉浸态正在输入文字必须使用白色前景配半透明白底衬底');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 7));
  });

  testWidgets('2.8.8 首页铅笔跳修改主页背景；下方日期区域弹空间信息日期设置', (tester) async {
    final me = MeData(
      user: const SpaceUser(id: 'u1', name: '小禾', username: 'u1'),
      users: const [
        SpaceUser(id: 'u1', name: '小禾', username: 'u1'),
        SpaceUser(id: 'u2', name: '阿远', username: 'u2'),
      ],
      spaceName: '小家',
      spaceRaw: const <String, dynamic>{},
      spaceSince: '2024-02-14',
    );
    final dio = Dio(BaseOptions(baseUrl: 'https://t.local'))
      ..httpClientAdapter = _Adapter((o) => _json(
          o.uri.path == '/api/dashboard' ? <String, Object>{} : <Object>[]));
    final router = GoRouter(
      initialLocation: '/home',
      routes: [
        GoRoute(
          path: '/home',
          builder: (_, _) => const Scaffold(body: HomePage()),
        ),
        GoRoute(
          path: '/settings/cover',
          builder: (_, _) =>
              const Scaffold(body: Center(child: Text('LANDED-COVER'))),
        ),
      ],
    );
    addTearDown(router.dispose);

    final c = ProviderContainer(overrides: [
      authProvider.overrideWith(() => _FakeAuth(me)),
      api.dioProvider.overrideWith((ref) async => dio),
      api.baseProvider.overrideWith((ref) async => 'https://t.local'),
      sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
      chatToastProvider.overrideWith(_NoTimerToast.new),
    ]);
    addTearDown(c.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp.router(
        routerConfig: router,
        builder: (_, child) => Stack(children: [
          child ?? const SizedBox.shrink(),
          const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(child: SafeArea(child: ChatToastHost()))),
        ]),
      ),
    ));
    await tester.pumpAndSettle();

    // 1) 右上角铅笔 → /settings/cover
    await tester.tap(find.byKey(const Key('home-hero-edit-cover')));
    await tester.pumpAndSettle();
    expect(find.text('LANDED-COVER'), findsOneWidget);

    router.pop();
    await tester.pumpAndSettle();

    // 2) 下方日期/天数区 → 弹空间信息改日期
    await tester.tap(find.byKey(const Key('home-hero-days')));
    await tester.pumpAndSettle();
    expect(find.text('空间信息'), findsOneWidget);
    expect(find.text('选日期'), findsOneWidget);
  });
}
