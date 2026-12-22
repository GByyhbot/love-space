import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/offline_store.dart';
import 'package:love_space/core/api/route_health.dart';
import 'package:love_space/core/notify/notified_store.dart';
import 'package:love_space/core/notify/notify_task.dart';
import 'package:love_space/core/sse/sse_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

const primary = 'https://primary.test';
const backup = 'https://backup.test';
const relay = 'https://relay.test';
const routes = [primary, backup, relay, 'http://lan.test'];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const vault = FlutterSecureStorage();
  late OfflineStore store;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    store = OfflineStore(vault, () async => 'token')..owner = 'a';
  });

  test('并发故障只探测一次，最快可用 HTTPS 线路先返回，迟到结果不覆盖', () async {
    final slow = Completer<bool>();
    final hits = <String>[];
    final health = RouteHealth(routes, (base) async {
      hits.add(base);
      if (base == backup) return slow.future;
      return true;
    });
    final choices = await Future.wait([
      health.choose(primary),
      health.choose(primary),
    ]).timeout(const Duration(seconds: 2));
    expect(choices, [relay, relay]);
    expect(hits, [backup, relay]);
    expect(slow.isCompleted, isFalse);
    slow.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(health.summary(backup), contains('1/1'));
    expect(await health.choose(relay, recovery: true), isNull);
  });

  test('故障切换优先于在途的首选回切，复用同线路探测', () async {
    final slow = Completer<bool>();
    final hits = <String>[];
    final health = RouteHealth(routes, (base) async {
      hits.add(base);
      if (base == primary) return slow.future;
      return true;
    })..switched = DateTime.now().subtract(const Duration(minutes: 3));
    final old = health.choose(backup, recovery: true);
    final emergency = health.choose(backup);
    expect(await health.choose(backup, recovery: true), isNull);
    expect(await emergency.timeout(const Duration(seconds: 2)), relay);
    slow.complete(true);
    expect(await old, isNull);
    expect(hits, [primary, relay]);
    expect(health.reason, '网络超时或网关不可用');
  });

  test('手动选择优先，忽略旧探测，清空旧线路失败冷却', () async {
    final gate = Completer<bool>();
    final health = RouteHealth(routes, (_) => gate.future);
    final selection = health.choose(primary);
    health.allFailed();
    health.selectManual();
    gate.complete(true);
    expect(await selection, isNull);
    expect(health.reason, '手动选线');
    expect(health.switched, isNull);
    expect(await health.choose(backup), isNotNull);
  });

  test('损坏的探测记录不影响换线', () async {
    SharedPreferences.setMockInitialValues({
      RouteHealth.key: jsonEncode({
        backup: [
          [],
          [1],
          ['a', 1, 1, 1],
          [1, 1, 3, 0],
        ],
      }),
    });
    final health = RouteHealth([primary, backup], (_) async => true);
    await health.restore();
    expect(await health.choose(primary), backup);
    expect(health.summary(backup), contains('1/1'));
  });

  test('已取消请求、重复换线和空幂等键不重放', () {
    final token = CancelToken()..cancel();
    final request = RequestOptions(path: '/api/records', cancelToken: token);
    expect(replayable(request), isFalse);
    expect(
      transientFailure(
        DioException(
          requestOptions: request,
          type: DioExceptionType.connectionError,
        ),
      ),
      isFalse,
    );
    expect(
      replayable(
        RequestOptions(path: '/api/records', extra: {'rerouted': true}),
      ),
      isFalse,
    );
    expect(
      replayable(
        RequestOptions(
          path: '/api/records',
          method: 'POST',
          data: {'client_id': ' '},
        ),
      ),
      isFalse,
    );
  });

  test('前台消息重试从三秒起步，并封顶三十秒', () {
    expect(
      [for (var n = 1; n <= 7; n++) sseRetryDelay(n).inSeconds],
      [3, 6, 12, 24, 30, 30, 30],
    );
  });

  test('后台同时探测只发一次，退出后迟到响应不能重连', () async {
    final handler = NotifyTaskHandler();
    handler.configureForTest(
      base: primary,
      token: 'token',
      myId: 'a',
      store: NotifiedStore('unused'),
    );
    final gate = Completer<int>();
    var probes = 0;
    var connections = 0;
    handler.statusProbeOverride = () {
      probes++;
      return gate.future;
    };
    handler.connectStreamOverride = (_) async {
      connections++;
      return null;
    };
    final waiting = [handler.probeForTest(), handler.probeForTest()];
    expect(probes, 1);
    await handler.onDestroy(DateTime.now(), false);
    gate.complete(200);
    await Future.wait(waiting);
    expect(connections, 0);
  });

  Map<String, dynamic> bill(String id, int amount) => {
    'kind': 'ledger',
    'client_id': id,
    'body': {'amount': amount},
  };

  test('重复入队只计一次，同编号不同内容拒绝覆盖', () async {
    expect(
      await Future.wait([
        store.enqueue('a', bill('1', 10)),
        store.enqueue('a', bill('1', 10)),
      ]),
      [true, true],
    );
    expect(await store.enqueue('a', bill('1', 20)), isFalse);
    expect(store.pending, 1);
    final saved = await vault.read(key: '${store.prefix('a')}1');
    expect(jsonDecode(saved!), bill('1', 10));
  });

  test('上传时允许新增账单，确认最后一笔后清除队列标记', () async {
    await store.enqueue('a', bill('1', 10));
    final gate = Completer<void>();
    final started = Completer<void>();
    final uploaded = <String>[];
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) async {
          final id = r.data['client_id'] as String;
          uploaded.add(id);
          if (!started.isCompleted) started.complete();
          await gate.future;
          h.resolve(
            Response(requestOptions: r, statusCode: 200, data: {'id': id}),
          );
        },
      ),
    );
    final batch = store.flush(dio, 'a');
    await started.future;
    expect(await store.flush(dio, 'a'), 0);
    expect(await store.enqueue('a', bill('2', 20)), isTrue);
    gate.complete();
    expect(await batch, 1);
    final marker = 'queue_${OfflineStore.hash('a')}';
    expect(await vault.containsKey(key: marker), isTrue);
    expect(store.pending, 1);
    expect(await store.flush(dio, 'a'), 1);
    expect(await vault.containsKey(key: marker), isFalse);
    expect(store.pending, 0);
    expect(uploaded, ['1', '2']);
    dio.close();
  });

  test('空确认不删除，限流暂停后续发送，退出保留未确认数据', () async {
    for (final key in ['1', '2', '3']) {
      await store.enqueue('a', bill(key, 1));
    }
    final dio = Dio();
    var requests = 0;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) {
          requests++;
          h.resolve(
            Response(
              requestOptions: r,
              statusCode: requests == 1 ? 200 : 429,
              data: {'id': ''},
            ),
          );
        },
      ),
    );
    expect(await store.flush(dio, 'a'), 0);
    expect(requests, 2);
    expect(store.pending, 3);
    store.resetSession();
    expect(
      (await vault.readAll()).keys.where(
        (k) => k.startsWith(store.prefix('a')),
      ),
      hasLength(3),
    );
    dio.close();
  });
}
