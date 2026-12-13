import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/together/together_data.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/home/home_cards.dart';
import 'package:love_space/features/home/on_this_day_page.dart';
import 'package:love_space/features/together/together_controller.dart';
import 'package:love_space/features/together/weekly_page.dart';
import 'package:love_space/features/together/dashboard_page.dart';

ProviderContainer fixture(
  FutureOr<(int, Object)> Function(RequestOptions) read,
) {
  final dio = Dio(
    BaseOptions(
      baseUrl: 'https://test.local',
      validateStatus: api.validateAppStatus,
    ),
  );
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (o, h) async {
        final (status, body) = await read(o);
        h.resolve(
          Response<dynamic>(
            requestOptions: o,
            statusCode: status,
            data: jsonDecode(jsonEncode(body)),
          ),
        );
      },
    ),
  );
  final c = ProviderContainer(
    retry: (_, _) => null, // 与 main.dart 的生产配置一致
    overrides: [api.dioProvider.overrideWith((ref) async => dio)],
  );
  addTearDown(c.dispose);
  return c;
}

void main() {
  test('换号后旧用户的迟到响应不能覆盖新用户', () async {
    final first = Completer<void>();
    final release = Completer<void>();
    var call = 0;
    final c = fixture((o) async {
      final id = ++call;
      if (id == 1) {
        first.complete();
        await release.future;
      }
      return (
        200,
        {
          'space': <String, dynamic>{},
          'user': {'id': 'u$id'},
        },
      );
    });
    final auth = c.read(authProvider.notifier);
    await first.future;
    await auth.reload();
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(auth.me?.user.id, 'u2');
  });
  test('登录过期后未完成的用户请求不能恢复登录', () async {
    final first = Completer<void>();
    final release = Completer<void>();
    final c = fixture((o) async {
      first.complete();
      await release.future;
      return (
        200,
        {
          'space': <String, dynamic>{},
          'user': {'id': 'old'},
        },
      );
    });
    final auth = c.read(authProvider.notifier);
    await first.future;
    api.onUnauthorized!();
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(c.read(authProvider), AuthPhase.out);
    expect(auth.me, isNull);
  });
  test('同一容器重新登录后，首页和工具不能沿用上个账号的缓存', () async {
    var id = 'a';
    final c = fixture((o) {
      if (o.path == '/api/me') {
        return (
          200,
          {
            'user': {'id': id},
          },
        );
      }
      if (o.path == '/api/yearbook') return (200, {'total': id == 'a' ? 7 : 9});
      return (
        200,
        [
          {'id': id, 'kind': 'habit'},
        ],
      );
    });
    final auth = c.read(authProvider.notifier);
    await auth.reload();
    for (final user in ['a', 'b']) {
      if (user == 'b') {
        api.onUnauthorized!();
        id = user;
        await auth.reload();
      }
      expect(auth.me?.user.id, user);
      expect((await c.read(api.recordsProvider.future)).single.id, user);
      expect(
        (await c.read(yearbookProvider.future))?.total,
        user == 'a' ? 7 : 9,
      );
      await c.read(togetherControllerProvider.notifier).bootstrap();
      expect(c.read(togetherControllerProvider).records.single.id, user);
    }
  });
  test('工具列表刷新遇到 403 保留上次可用数据和原因', () async {
    var denied = false;
    final c = fixture(
      (o) => denied
          ? (403, {'detail': '无法访问'})
          : (
              200,
              [
                {'id': 'h1', 'kind': 'habit'},
              ],
            ),
    );
    final ctrl = c.read(togetherControllerProvider.notifier);
    await ctrl.load();
    denied = true;
    await ctrl.load();
    expect(c.read(togetherControllerProvider).records.single.id, 'h1');
    expect(c.read(togetherControllerProvider).error, '无法访问');
  });
  test('首页忽略单条损坏的记录，接口拒绝访问时不展示空列表', () async {
    var denied = false;
    final c = fixture(
      (o) => denied
          ? (403, {'detail': '无权限'})
          : (
              200,
              [
                {'body': false},
                {'id': 'ok', 'likes': false, 'comments': 42, 'created': '1.5'},
              ],
            ),
    );
    final records = await c.read(api.recordsProvider.future);
    expect(records.single.id, 'ok');
    expect(records.single.created, 1.5);
    denied = true;
    await expectLater(
      c.refresh(api.recordsProvider.future),
      throwsA(isA<DioException>()),
    );
  });
  test('兼容文本数字，坏记录不影响其余条目', () {
    final list = parseTogetherRecords([
      {'id': 'bad', 'kind': 'habit', 'body': 'bad'},
      {
        'id': 'h',
        'kind': 'habit',
        'created': '123.5',
        'answer_count': '2',
        'updated': 'NaN',
      },
    ]);
    expect(list.single.created, 123.5);
    expect(list.single.updated, 0);
    expect(list.single.answerCount, 2);
    final book = Yearbook.fromJson({
      'total': '13',
      'by_kind': {'post': '6'},
    });
    expect(book.total, 13);
    expect(book.byKind['post'], 6);
  });
  testWidgets('切周失败后不展示或复制上一周的旧内容，重试保留目标周', (t) async {
    var failed = true;
    final c = fixture((o) {
      final offset = o.queryParameters['offset'];
      if (offset == -1 && failed) return (429, {'detail': '稍后再试'});
      return (
        200,
        {
          'offset': offset,
          'message': offset == 0 ? '本周内容' : '上周内容',
          'total': 3,
        },
      );
    });
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: WeeklyPage()),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('本周内容'), findsOneWidget);
    await t.tap(find.byTooltip('上一周'));
    await t.pumpAndSettle();
    expect(find.text('本周内容'), findsNothing);
    expect(find.text('复制文字版'), findsNothing);
    expect(find.text('稍后再试'), findsOneWidget);
    failed = false;
    await t.tap(find.text('重试'));
    await t.pumpAndSettle();
    expect(find.text('上周内容'), findsOneWidget);
  });
  testWidgets('看板失败不伪造零统计，短内容也能下拉恢复', (t) async {
    var calls = 0;
    final c = fixture(
      (o) => ++calls == 1 ? (403, {'detail': '读取失败'}) : (200, {'total': 92}),
    );
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DashboardPage()),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('读取失败'), findsOneWidget);
    expect(find.text('共同记录'), findsNothing);
    await t.drag(find.byType(ListView), const Offset(0, 400));
    await t.pumpAndSettle();
    expect(find.text('92'), findsOneWidget);
  });
  testWidgets('历史请求失败和无往年记录区分，年报 403 不生成空年报', (t) async {
    var retry = false;
    final c = fixture((o) => retry ? (200, []) : (403, {'detail': '读取失败'}));
    final year = c.read(yearbookProvider.future);
    await t.pumpAndSettle();
    expect(await year, isNull);
    await t.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: OnThisDayPage()),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('往年的今天还没有记录'), findsNothing);
    retry = true;
    await t.tap(find.text('重试'));
    await t.pumpAndSettle();
    expect(find.text('往年的今天还没有记录'), findsOneWidget);
  });
}
