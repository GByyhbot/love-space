import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart';
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/features/auth/auth_state.dart'
    show AuthNotifier, AuthPhase, MeData, SpaceUser, authProvider;
import 'package:love_space/features/home/home_page.dart';

class _StubAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final p = options.path;
    final Object body;
    if (p.contains('/records')) {
      body = <Object>[];
    } else if (p.contains('/on-this-day')) {
      body = <String, Object>{'groups': <Object>[]};
    } else if (p.contains('/yearbook')) {
      body = <String, Object>{
        'year': 2026,
        'days': 100,
        'posts': 12,
        'photos': 20,
        'milestones': 3,
      };
    } else if (p.contains('/peer/events')) {
      body = <String, Object>{'events': <Object>[], 'closed_off': false};
    } else {
      body = <String, Object>{};
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: const ['application/json'],
      },
    );
  }
}

class _MutableAuth extends AuthNotifier {
  @override
  AuthPhase build() {
    me = const MeData(
      user: SpaceUser(id: 'u1', name: '我', username: 'u1'),
      users: [
        SpaceUser(id: 'u1', name: '我', username: 'u1'),
        SpaceUser(id: 'u2', name: 'TA', username: 'u2'),
      ],
      spaceName: '我们的空间',
      spaceRaw: <String, dynamic>{},
      spaceSince: '2024-01-01',
    );
    return AuthPhase.authed;
  }

  void setPhase(AuthPhase next) => state = next;
}

ProviderContainer _makeContainer() {
  final dio = Dio(BaseOptions(baseUrl: 'http://test.local'))
    ..httpClientAdapter = _StubAdapter();
  return ProviderContainer(
    overrides: [
      authProvider.overrideWith(_MutableAuth.new),
      dioProvider.overrideWith((_) async => dio),
      chatBaseProvider.overrideWith((_) async => 'http://test.local'),
      mediaCookieHeadersProvider.overrideWith((_) async => const <String, String>{}),
    ],
  );
}

void main() {
  testWidgets(
      'HomePage plays cold-start stagger once and does not replay on remount',
      (tester) async {
    final container = _makeContainer();
    addTearDown(container.dispose);

    expect(container.read(homeColdStartStaggerProvider), isTrue);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: HomePage()),
        ),
      ),
    );
    // 等 dioProvider & recordsProvider 异步返回使 ListView 挂载，再推进 150ms 观察错峰。
    for (var i = 0; i < 6 && find.text('我们的每一天').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(find.text('我们的每一天'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 150));

    // 首帧起播后：前序卡片（index 0）透明度应高于靠后卡片，且门控被消费为 false。
    final opacities = tester
        .widgetList<Opacity>(
          find.descendant(
            of: find.byType(HomePage),
            matching: find.byType(Opacity),
          ),
        )
        .map((w) => w.opacity)
        .toList();
    expect(opacities.length, greaterThanOrEqualTo(2));
    expect(opacities.first, greaterThan(opacities.last));
    expect(container.read(homeColdStartStaggerProvider), isFalse);

    // 动画干净收敛。
    await tester.pumpAndSettle();

    // 模拟刷新 / 重新挂载（同会话内）：不再重播错峰动画。
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: HomePage(key: ValueKey('remount'))),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 所有卡片立即就位，不再处于低透明度入场态。
    final lowOpacityCount = tester
        .widgetList<Opacity>(
          find.descendant(
            of: find.byType(HomePage),
            matching: find.byType(Opacity),
          ),
        )
        .where((w) => w.opacity < 0.99)
        .length;
    expect(lowOpacityCount, 0);
  });

  testWidgets('HomePage honors disableAnimations (reduceMotion)', (
    tester,
  ) async {
    final container = _makeContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: MaterialApp(
            home: Scaffold(body: HomePage()),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));

    final lowOpacityCount = tester
        .widgetList<Opacity>(
          find.descendant(
            of: find.byType(HomePage),
            matching: find.byType(Opacity),
          ),
        )
        .where((w) => w.opacity < 0.99)
        .length;
    expect(lowOpacityCount, 0);
    await tester.pumpAndSettle();
  });

  test('homeColdStartStaggerProvider resets on AuthPhase.out', () {
    final container = _makeContainer();
    addTearDown(container.dispose);

    expect(container.read(homeColdStartStaggerProvider), isTrue);
    container.read(homeColdStartStaggerProvider.notifier).consume();
    expect(container.read(homeColdStartStaggerProvider), isFalse);

    (container.read(authProvider.notifier) as _MutableAuth)
        .setPhase(AuthPhase.out);
    expect(container.read(homeColdStartStaggerProvider), isTrue);
  });
}
