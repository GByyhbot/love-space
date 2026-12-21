import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/api/offline_store.dart';

class _Vault implements FlutterSecureStorage {
  final data = <String, String>{};
  int writes = 0;
  bool fail = false;

  @override
  dynamic noSuchMethod(Invocation call) {
    final key = call.namedArguments[#key] as String?;
    switch (call.memberName) {
      case #write:
        writes++;
        if (fail) return Future<void>.error(StateError('storage unavailable'));
        data[key!] = call.namedArguments[#value] as String;
        return Future<void>.value();
      case #delete:
        data.remove(key);
        return Future<void>.value();
      case #read:
        return Future<String?>.value(data[key]);
      case #readAll:
        return Future.value(Map<String, String>.of(data));
      case #containsKey:
        return Future.value(data.containsKey(key));
    }
    return super.noSuchMethod(call);
  }
}

class _Adapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Future<Object> Function(RequestOptions) reply = (_) async => [];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final result = await reply(options);
    return ResponseBody.fromString(
      jsonEncode(result),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Never disconnected(RequestOptions r) => throw DioException(
  requestOptions: r,
  type: DioExceptionType.connectionError,
);

void main() {
  late _Vault vault;
  late OfflineStore store;
  late Dio dio;
  late _Adapter adapter;
  late DateTime now;
  late String token;
  final scope = OfflineStore.hash('one');
  final query = {'kind': 'trip', 'limit': 2};
  final rows = [
    for (final n in [3, 2, 1]) {'created': n, 'id': 'row$n'},
  ];
  Future<Response<dynamic>> pages() =>
      api.allRecordPages(dio, queryParameters: query);

  setUp(() {
    vault = _Vault();
    token = 'one';
    now = DateTime.utc(2026);
    store = OfflineStore(vault, () async => token, clock: () => now);
    adapter = _Adapter();
    dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'))
      ..httpClientAdapter = adapter;
    store.install(dio, () => 0);
  });
  tearDown(() => dio.close(force: true));

  test('同槽重复内容只写一次，变化立即写，十分钟刷新，七天失效', () async {
    await Future.wait(
      List.generate(10, (_) => store.save(scope, 'trip', rows)),
    );
    expect(vault.writes, 1);
    await store.save(scope, 'trip', []);
    expect(vault.writes, 2);
    now = now.add(const Duration(minutes: 10));
    await store.save(scope, 'trip', []);
    expect(vault.writes, 3);
    now = now.add(const Duration(days: 7));
    expect(await store.get(scope, 'trip'), isNull);
  });

  test('存储失败不记成功，中文按实际字节限额，超限清除旧内容', () async {
    vault.fail = true;
    await store.save(scope, 'trip', rows);
    vault.fail = false;
    await store.save(scope, 'trip', rows);
    expect(await store.get(scope, 'trip'), rows);
    await store.save(scope, 'trip', ['旅' * 180000]);
    expect(await store.get(scope, 'trip'), isNull);
  });

  test('完整多页离线一次读取，不再发分页请求，不串会话', () async {
    adapter.reply = (r) async => r.queryParameters.containsKey('before')
        ? rows.sublist(2)
        : rows.sublist(0, 2);
    expect((await pages()).data, rows);
    expect(adapter.requests.length, 2);
    adapter.reply = (r) async => disconnected(r);
    final cached = await pages();
    expect(cached.data, rows);
    expect(cached.extra['offline'], isTrue);
    expect(adapter.requests.length, 3);
    token = 'two';
    await expectLater(pages(), throwsA(isA<DioException>()));
  });

  test('后页失败保留上次完整数据，过滤请求不污染汇总', () async {
    await store.save(scope, 'trip', rows);
    adapter.reply = (r) async => r.queryParameters.containsKey('before')
        ? disconnected(r)
        : rows.sublist(0, 2);
    await expectLater(pages(), throwsA(isA<DioException>()));
    adapter.reply = (_) async => [];
    for (final key in [
      'trash',
      'author',
      'date',
      'exclude',
      'include_album_only',
    ]) {
      await dio.get('/api/records', queryParameters: {...query, key: '1'});
    }
    expect(await store.get(scope, 'trip'), rows);
  });

  test('较早发起的慢请求不能覆盖新结果', () async {
    final gate = Completer<Object>();
    final started = Completer<void>();
    adapter.reply = (_) async {
      if (started.isCompleted) return [];
      started.complete();
      return gate.future;
    };
    final slow = pages();
    await started.future;
    await pages();
    gate.complete(rows.sublist(0, 1));
    await slow;
    expect(await store.get(scope, 'trip'), isEmpty);
  });

  test('翻页中切换登录会话时取消，绝不混合两次登录的数据', () async {
    adapter.reply = (r) async {
      if (!r.queryParameters.containsKey('before')) return rows.sublist(0, 2);
      api.bindSessionExpiry(null);
      return rows.sublist(2);
    };
    await expectLater(
      pages(),
      throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      ),
    );
    expect(vault.data, isEmpty);
  });

  test('跳过并保留损坏条目，只删除服务端确认的账单', () async {
    store.owner = 'a';
    final prefix = store.prefix('a');
    vault.data['${prefix}0'] = '{';
    vault.data['${prefix}1'] = '[]';
    expect(
      await store.enqueue('a', {'kind': 'ledger', 'client_id': '2'}),
      isTrue,
    );
    adapter.reply = (_) async => {'id': 'saved'};
    expect(await store.flush(dio, 'a'), 1);
    expect(store.pending, 2);
    expect(vault.data.containsKey('${prefix}0'), isTrue);
    expect(vault.data.containsKey('${prefix}2'), isFalse);
    expect(adapter.requests.single.data['client_id'], '2');
  });

  test('旧会话同步返回后不删除待传记录，不修改新会话数量', () async {
    store.owner = 'a';
    await store.enqueue('a', {'kind': 'ledger', 'client_id': 'x'});
    adapter.reply = (_) async {
      store.resetSession();
      store.owner = 'a';
      return {'id': 'saved'};
    };
    expect(await store.flush(dio, 'a'), 0);
    expect(store.pending, 0);
    expect(vault.data.containsKey('${store.prefix('a')}x'), isTrue);
  });
}
