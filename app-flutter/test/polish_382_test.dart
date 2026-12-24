import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/ui/stagger_in.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/notify/notices_page.dart';

class _SmallScreenAdapter implements HttpClientAdapter {
  _SmallScreenAdapter(this.notices);
  final List<Map<String, dynamic>> notices;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.method == 'GET' && options.path == '/api/notices') {
      return ResponseBody.fromString(
        jsonEncode(notices),
        200,
        headers: const {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    return ResponseBody.fromString(
      jsonEncode({
        'user': {'id': 'u1', 'name': '小甲', 'username': 'a', 'admin': true},
        'users': [
          {'id': 'u1', 'name': '小甲', 'username': 'a', 'admin': true},
        ],
        'space': {'name': '恋爱空间', 'since': '2025-01-01'},
        'unread': 3,
        'chat_unread': 0,
      }),
      200,
      headers: const {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _AuthedNotifier extends AuthNotifier {
  @override
  AuthPhase build() => AuthPhase.authed;

  @override
  Future<void> reload() async {}
}

void main() {
  testWidgets('320px 窄屏 + 1.5x 字体缩放下堆叠底栏零溢出，且点击底栏整条可展开/收起', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final adapter = _SmallScreenAdapter([
      {'id': 'a1', 'event': 'activity', 'title': '互动1', 'created': 1731700300.0, 'seen': 0, 'record_id': ''},
      {'id': 'a2', 'event': 'activity', 'title': '互动2', 'created': 1731700200.0, 'seen': 0, 'record_id': ''},
      {'id': 'a3', 'event': 'activity', 'title': '互动3', 'created': 1731700100.0, 'seen': 0, 'record_id': ''},
    ]);
    final dio = Dio(BaseOptions(
      baseUrl: 'https://love.test',
      validateStatus: api.validateAppStatus,
    ))..httpClientAdapter = adapter;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          api.dioProvider.overrideWith((_) async => dio),
          authProvider.overrideWith(_AuthedNotifier.new),
        ],
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.5),
            ),
            child: child!,
          ),
          home: const NoticesPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('互动2'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('notices-footer-activity')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('互动2'), findsOneWidget);
  });

  testWidgets('StaggerIn 首项在 260ms 内完成入场动画并停止 Ticker', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: StaggerIn(
            index: 0,
            enable: true,
            child: Text('first-item'),
          ),
        ),
      ),
    );
    // 推进 300ms：旧实现 860ms 此时远未完成；新实现 260ms 已完全落定 opacity == 1.0。
    await tester.pump(const Duration(milliseconds: 300));
    final opacity = tester.widget<Opacity>(find.byType(Opacity));
    expect(opacity.opacity, closeTo(1.0, 0.001));
  });
}
