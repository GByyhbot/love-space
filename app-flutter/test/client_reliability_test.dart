import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:love_space/core/album/album_lock_service.dart';
import 'package:love_space/core/album/album_data.dart';
import 'package:love_space/features/album/album_controller.dart';
import 'package:love_space/features/period/period_controller.dart';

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

class _Unauthorized implements HttpClientAdapter {
  final started = Completer<void>(), release = Completer<void>();
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(
    RequestOptions o,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (o.path == '/api/photos') {
      started.complete();
      await release.future;
    }
    return ResponseBody.fromString(
      jsonEncode({'detail': o.path == '/api/login' ? '账号或密码不正确' : '请先登录'}),
      401,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }
}

void main() {
  test('旧账号相册与周期请求晚于新账号完成时，不能写回旧记录', () async {
    var id = 'a';
    final gate = Completer<void>();
    final ready = Completer<void>();
    var pending = 0;
    final c = fixture((o) async {
      final owner = id;
      if (o.path == '/api/me') {
        return (
          200,
          {
            'user': {'id': owner},
          },
        );
      }
      if (owner == 'a') {
        if (++pending == 2) ready.complete();
        await gate.future;
      }
      if (o.path == '/api/photos') {
        return (
          200,
          [
            {'id': owner},
          ],
        );
      }
      if (o.queryParameters['kind'] == 'period') {
        return (
          200,
          [
            {'id': owner, 'kind': 'period'},
          ],
        );
      }
      return (200, []);
    });
    final auth = c.read(authProvider.notifier);
    await auth.reload();
    final old = Future.wait([
      c.read(albumControllerProvider.notifier).bootstrap(),
      c.read(periodControllerProvider.notifier).bootstrap(),
    ]);
    await ready.future;
    id = 'b';
    await auth.reload();
    await c.read(albumControllerProvider.notifier).bootstrap();
    await c.read(periodControllerProvider.notifier).bootstrap();
    gate.complete();
    await old;
    expect(c.read(albumControllerProvider).photos.single.id, 'b');
    expect(c.read(periodControllerProvider).records.single.id, 'b');
  });

  test('离开加密相册立即撤下旧照片，即使切换请求失败', () async {
    final c = fixture((o) {
      if (o.path != '/api/photos') return (200, []);
      if (o.queryParameters['album'] == 'private') {
        return (
          200,
          {
            'items': [
              {'id': 'p', 'created': '12'},
            ],
            'total': '1',
          },
        );
      }
      return (403, {'detail': '读取失败'});
    });
    final a = c.read(albumControllerProvider.notifier);
    await a.selectAlbum('private');
    expect(c.read(albumControllerProvider).photos.single.id, 'p');
    final change = a.selectAlbum('');
    expect(c.read(albumControllerProvider).items, isEmpty);
    await change;
    expect(c.read(albumControllerProvider).photos, isEmpty);
    expect(c.read(albumControllerProvider).error, '读取失败');
  });
  test('生产 Dio 仅处理当前会话过期，登录失败和上个会话的 401 不触发退出', () async {
    final tmp = await Directory.systemTemp.createTemp('session-test');
    addTearDown(() => tmp.delete(recursive: true));
    final adapter = _Unauthorized();
    final d = api.buildDio(
      'https://test.local',
      PersistCookieJar(storage: FileStorage(tmp.path)),
    )..httpClientAdapter = adapter;
    addTearDown(() => d.close());
    var id = 'a';
    final c = fixture(
      (o) => (
        200,
        {
          'user': {'id': id},
        },
      ),
    );
    final auth = c.read(authProvider.notifier);
    await auth.reload();
    final old = d.get('/api/photos');
    await adapter.started.future;
    id = 'b';
    await auth.reload();
    adapter.release.complete();
    await old;
    await d.post('/api/login');
    expect(auth.me?.user.id, 'b');
    final r = await d.get('/api/records');
    expect(r.statusCode, 401);
    expect(c.read(authProvider), AuthPhase.out);
    expect(auth.me, isNull);
  });
  test('换号清理相册、经期、解锁态，拒绝旧会话的迟到验证', () async {
    var id = 'a';
    final start = Completer<void>(), go = Completer<void>();
    var verify = 0;
    final c = fixture((o) async {
      if (o.path == '/api/me') {
        return (
          200,
          {
            'user': {'id': id},
          },
        );
      }
      if (o.path == '/api/album-lock/verify') {
        if (++verify == 2) {
          start.complete();
          await go.future;
        }
        return (200, {'ok': true});
      }
      if (o.path == '/api/photos') {
        return (
          200,
          [
            {'id': id},
          ],
        );
      }
      return (
        200,
        [
          {'id': id, 'kind': 'period'},
        ],
      );
    });
    final auth = c.read(authProvider.notifier);
    await auth.reload();
    final lock = c.read(albumLockProvider.notifier);
    await lock.verifyPassword(AlbumLockMode.personal, 'test');
    expect(
      c.read(albumLockProvider).isUnlocked(AlbumLockMode.personal),
      isTrue,
    );
    await c.read(albumControllerProvider.notifier).selectAlbum('a');
    await c.read(periodControllerProvider.notifier).bootstrap();
    expect(c.read(albumControllerProvider).photos.single.id, 'a');
    expect(c.read(periodControllerProvider).records.single.id, 'a');
    final late = lock.verifyPassword(AlbumLockMode.shared, 'test');
    await start.future;
    api.onUnauthorized!();
    id = 'b';
    await auth.reload();
    final scopes = c.read(albumLockProvider).unlockedScopes;
    go.complete();
    final error = await late;
    expect(scopes, isEmpty);
    expect(error, isNotNull);
    expect(c.read(albumLockProvider).unlockedScopes, isEmpty);
    expect(c.read(albumControllerProvider).selectedAlbum, isEmpty);
    await c.read(albumControllerProvider.notifier).bootstrap();
    await c.read(periodControllerProvider.notifier).bootstrap();
    expect(c.read(albumControllerProvider).photos.single.id, 'b');
    expect(c.read(periodControllerProvider).records.single.id, 'b');
  });
  test('相册与经期首屏失败可再次加载，刷新和翻页失败保留数据及游标', () async {
    var denied = true;
    final c = fixture((o) {
      if (denied) return (403, {'detail': '无法访问'});
      if (o.path == '/api/photos') {
        return (
          200,
          {
            'items': [
              {'id': 'p'},
            ],
            'next_cursor': 'next',
            'has_more': true,
          },
        );
      }
      return (
        200,
        [
          {'id': 'r', 'kind': 'period'},
        ],
      );
    });
    final a = c.read(albumControllerProvider.notifier);
    final p = c.read(periodControllerProvider.notifier);
    await a.bootstrap();
    await p.bootstrap();
    expect(c.read(albumControllerProvider).error, '无法访问');
    expect(c.read(periodControllerProvider).error, '无法访问');
    denied = false;
    await a.bootstrap();
    await p.bootstrap();
    denied = true;
    await a.loadMore();
    expect(c.read(albumControllerProvider).loadMoreError, '无法访问');
    expect(c.read(albumControllerProvider).nextCursor, 'next');
    await a.load();
    await p.load();
    expect(c.read(albumControllerProvider).photos.single.id, 'p');
    expect(c.read(periodControllerProvider).records.single.id, 'r');
  });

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
