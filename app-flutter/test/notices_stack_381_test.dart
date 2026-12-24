import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/notify/notices_page.dart';

class _NoticeAdapter implements HttpClientAdapter {
  _NoticeAdapter(this.notices);

  final List<Map<String, dynamic>> notices;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.method == 'GET' && options.path == '/api/notices') {
      return _json(notices);
    }
    if (options.method == 'GET' && options.path == '/api/me') {
      final unread = notices.where((n) => n['seen'] == 0 && n['event'] != 'chat').length;
      return _json({
        'user': {'id': 'u1', 'name': '小甲', 'username': 'a', 'admin': true},
        'users': [
          {'id': 'u1', 'name': '小甲', 'username': 'a', 'admin': true},
        ],
        'space': {'name': '恋爱空间', 'since': '2025-01-01'},
        'unread': unread,
        'chat_unread': 0,
      });
    }
    if (options.method == 'POST' && options.path == '/api/notices/read') {
      final event = (options.queryParameters['event'] ?? '').toString();
      for (final n in notices) {
        if (event.isEmpty || n['event'] == event) n['seen'] = 1;
      }
      return _json({'ok': true});
    }
    return _json({'detail': 'not found'}, 404);
  }

  ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
        jsonEncode(data),
        status,
        headers: const {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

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
  Widget buildApp(_NoticeAdapter adapter) {
    final dio = Dio(BaseOptions(
      baseUrl: 'https://love.test',
      validateStatus: api.validateAppStatus,
    ))..httpClientAdapter = adapter;
    return ProviderScope(
      overrides: [
        api.dioProvider.overrideWith((_) async => dio),
        authProvider.overrideWith(_AuthedNotifier.new),
      ],
      child: const MaterialApp(
        home: NoticesPage(),
      ),
    );
  }

  testWidgets('底牌层数随真实条数动态绘制，2条画1层，3条画2层，展开后收起底牌', (tester) async {
    final adapter = _NoticeAdapter([
      {'id': 'p1', 'event': 'period', 'title': '周期提醒1', 'created': 1731700200.0, 'seen': 1, 'record_id': ''},
      {'id': 'p2', 'event': 'period', 'title': '周期提醒2', 'created': 1731700100.0, 'seen': 1, 'record_id': ''},
      {'id': 'a1', 'event': 'activity', 'title': '互动1', 'created': 1731700300.0, 'seen': 1, 'record_id': ''},
      {'id': 'a2', 'event': 'activity', 'title': '互动2', 'created': 1731700200.0, 'seen': 0, 'record_id': ''},
      {'id': 'a3', 'event': 'activity', 'title': '互动3', 'created': 1731700100.0, 'seen': 0, 'record_id': ''},
    ]);

    await tester.pumpWidget(buildApp(adapter));
    await tester.pumpAndSettle();

    // period 组 2 条 → 仅 1 层底牌，且全部已读不显示未读徽标/本组已读
    expect(find.byKey(const ValueKey('notices-stack-layer-period-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('notices-stack-layer-period-2')), findsNothing);
    expect(find.byKey(const ValueKey('notices-group-unread-period')), findsNothing);
    expect(find.byKey(const ValueKey('notices-group-read-period')), findsNothing);

    // activity 组 3 条（首条已读、后2条未读）→ 2 层底牌，且清晰显示 2 条未读
    expect(find.byKey(const ValueKey('notices-stack-layer-activity-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('notices-stack-layer-activity-2')), findsOneWidget);
    expect(find.byKey(const ValueKey('notices-group-unread-activity')), findsOneWidget);
    expect(find.text('2 条未读'), findsOneWidget);

    // 展开 activity 组 → 底牌消失，所有条目可见
    await tester.tap(find.byKey(const ValueKey('notices-expand-activity')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('notices-stack-layer-activity-1')), findsNothing);
    expect(find.text('互动2'), findsOneWidget);
    expect(find.text('互动3'), findsOneWidget);
    expect(find.text('收起'), findsOneWidget);
  });

  testWidgets('本组已读仅标记当前分组，不影响其他未读分组', (tester) async {
    final adapter = _NoticeAdapter([
      {'id': 'a1', 'event': 'activity', 'title': '互动A', 'created': 1731700300.0, 'seen': 0, 'record_id': ''},
      {'id': 'a2', 'event': 'activity', 'title': '互动B', 'created': 1731700200.0, 'seen': 0, 'record_id': ''},
      {'id': 'p1', 'event': 'period', 'title': '周期A', 'created': 1731700100.0, 'seen': 0, 'record_id': ''},
      {'id': 'p2', 'event': 'period', 'title': '周期B', 'created': 1731700050.0, 'seen': 0, 'record_id': ''},
    ]);

    await tester.pumpWidget(buildApp(adapter));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('notices-group-read-activity')));
    await tester.pumpAndSettle();

    final readReqs = adapter.requests
        .where((r) => r.method == 'POST' && r.path == '/api/notices/read')
        .toList();
    expect(readReqs, hasLength(1));
    expect(readReqs.single.queryParameters['event'], 'activity');

    expect(find.byKey(const ValueKey('notices-group-unread-activity')), findsNothing);
    expect(find.byKey(const ValueKey('notices-group-unread-period')), findsOneWidget);
  });
}
