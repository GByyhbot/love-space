import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/offline_store.dart';
import 'package:love_space/core/api/route_health.dart';
import 'package:love_space/core/chat/chat_media.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('同时断网只探测一次，排除明文候选，冷却后才回切', () async {
    var clock = DateTime(2026);
    final hits = <String>[];
    final routes = ['https://v6', 'https://relay', 'http://private'];
    final h = RouteHealth(routes, (url) async {
      hits.add(url);
      return true;
    }, clock: () => clock);
    expect(
      await Future.wait([h.choose(routes.first), h.choose(routes.first)]),
      [routes[1], routes[1]],
    );
    expect(hits, [routes[1]]);
    expect(await h.choose(routes[1], recovery: true), isNull);
    clock = clock.add(const Duration(seconds: 31));
    expect(await h.choose(routes[1], recovery: true), routes.first);
    expect(h.summary(routes.first), contains('100%'));
    clock = clock.add(const Duration(days: 1));
    expect(h.summary(routes.first), contains('暂无'));
  });

  test('全线失败后 30 秒内不重复探测', () async {
    var now = DateTime(2026);
    var calls = 0;
    final health = RouteHealth(['https://a', 'https://b'], (_) async {
      calls++;
      return false;
    }, clock: () => now);
    health.allFailed();
    await health.choose('https://a');
    expect(calls, 0);
    now = now.add(const Duration(seconds: 30));
    await health.choose('https://a');
    await health.choose('https://a');
    expect(calls, 1);
  });

  test('只重放读取及带幂等键的记录，业务拒绝与取消不切换', () {
    final request = RequestOptions(
      path: '/api/records',
      method: 'POST',
      data: {},
    );
    expect(replayable(request), isFalse);
    request.data = {'client_id': '1'};
    expect(replayable(request), isTrue);
    request.path = '/api/logout';
    expect(replayable(request), isFalse);
    for (final code in [401, 403, 409, 422, 429, 500, 502, 503, 504]) {
      expect(
        transientFailure(
          DioException(
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: code),
          ),
        ),
        code >= 502,
      );
    }
    expect(
      transientFailure(
        DioException(requestOptions: request, type: DioExceptionType.cancel),
      ),
      isFalse,
    );
  });

  test('离线摘要隔离登录态，不缓存搜索、聊天、私密内容或后续分页', () async {
    final store = OfflineStore(const FlutterSecureStorage(), () async => 'a');
    await store.save('a', 'dashboard', {'days': 12});
    expect(await store.get('b', 'dashboard'), isNull);
    expect(await store.get('a', 'dashboard'), {'days': 12});
    for (final params in [
      {'kind': 'chat'},
      {'kind': 'diary'},
      {'kind': 'post', 'q': 'abc'},
      {'kind': 'trip', 'before': 12},
    ]) {
      expect(
        OfflineStore.slot(
          RequestOptions(path: '/api/records', queryParameters: params),
        ),
        isNull,
      );
    }
  });

  test('断网启动按会话恢复用户，未授权与换号不得读取旧快照', () async {
    var token = 'first';
    final store = OfflineStore(const FlutterSecureStorage(), () async => token);
    await store.save((await store.scope())!, 'me', {
      'user': {'id': 'alice'},
    });
    final dio = Dio();
    store.install(dio, () => 1);
    var expired = false;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) {
          if (expired) {
            h.resolve(Response(requestOptions: r, statusCode: 401), true);
          } else {
            h.reject(
              DioException(
                requestOptions: r,
                type: DioExceptionType.connectionError,
              ),
              true,
            );
          }
        },
      ),
    );
    Future<Response<dynamic>> fetch() => dio.get(
      '/api/me',
      options: Options(extra: {'authBootstrap': true}),
    );
    expect((await fetch()).extra['offline'], isTrue);
    expect(store.owner, 'alice');
    expired = true;
    expect((await fetch()).statusCode, 401);
    expired = false;
    token = 'second';
    await expectLater(fetch(), throwsA(isA<DioException>()));
  });

  test('离线账单不同账号不能上传，失败保留，成功只同步一次', () async {
    final store = OfflineStore(const FlutterSecureStorage(), () async => 'a')
      ..owner = 'alice';
    final data = {
      'kind': 'ledger',
      'client_id': 'one',
      'body': {'amount': 129},
    };
    expect(await store.enqueue('alice', data), isTrue);
    final dio = Dio();
    int count = 0;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) {
          count++;
          expect(r.data, data);
          h.resolve(
            Response(
              requestOptions: r,
              statusCode: count == 1 ? 503 : 200,
              data: {
                'id': 'bill', 'author': 'alice', 'kind': 'ledger', 'client_id': 'one',
              },
            ),
          );
        },
      ),
    );
    expect(await store.flush(dio, 'bob'), 0);
    expect(await store.flush(dio, 'alice'), 0);
    expect(await store.flush(dio, 'alice'), 1);
    expect(await store.flush(dio, 'alice'), 0);
    expect(count, 2);
  });

  test('大文件按服务器偏移续传，不重发已经落盘的中间分片', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/a.mp4');
    await file.writeAsBytes(List.filled(8 * 1024 * 1024, 0));
    final offsets = <String>[];
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) {
          final fields = Map.fromEntries((r.data as FormData).fields);
          offsets.add(fields['offset']!);
          expect(r.path, '/api/media/chunk');
          final last = offsets.length == 2;
          h.resolve(
            Response(
              requestOptions: r,
              statusCode: 200,
              data: {
                'offset': (last ? 8 : 6) * 1024 * 1024,
                if (last) 'id': 'media',
              },
            ),
          );
        },
      ),
    );
    expect(await uploadChatMediaFile(dio, file.path, 'a.mp4'), 'media');
    expect(offsets, ['0', '6291456']);
  });
}
