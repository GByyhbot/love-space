import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/api/route_health.dart';
import 'package:love_space/core/config.dart';
import 'package:love_space/features/together/together_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

const primary = 'https://primary.invalid';
const secondary = 'https://secondary.invalid';
const third = 'https://third.invalid';

/// 仅替换 HTTP 传输。保留应用实际的 Cookie、选线、重放、离线和会话拦截器。
class _Transport implements HttpClientAdapter {
  final calls = <RequestOptions>[];
  late Future<(int, Object)> Function(RequestOptions) reply;

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream,
      Future<void>? cancelFuture) async {
    calls.add(options);
    final (status, body) = await reply(options);
    return ResponseBody.fromString(jsonEncode(body), status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const user = 'alice';
  final store = api.offlineStore;
  late Directory temp;
  late ProviderContainer container;
  late _Transport transport;
  late RouteHealth health;
  late Dio dio;
  late Future<bool> Function(String) probe;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    api.bindSessionExpiry(null);
    await api.storeSessionToken('fixture');
    store.owner = user;
    temp = await Directory.systemTemp.createTemp('routes364');
    final jar = PersistCookieJar(storage: FileStorage(temp.path));
    for (final base in [primary, secondary, third]) {
      final uri = Uri.parse(base);
      await jar.saveFromResponse(uri, [
        Cookie(AppConfig.sessionCookieName, uri.host)..path = '/',
      ]);
    }
    probe = (_) async => true;
    health = RouteHealth([primary, secondary, third], (base) => probe(base));
    container = ProviderContainer(overrides: [
      api.cookieJarProvider.overrideWith((ref) async => jar),
      api.baseProvider.overrideWith((ref) async => primary),
      api.routeHealthProvider.overrideWithValue(health),
    ]);
    dio = await container.read(api.dioProvider.future);
    transport = _Transport();
    dio.httpClientAdapter = transport;
  });

  tearDown(() async {
    dio.close(force: true);
    container.dispose();
    api.bindSessionExpiry(null);
    await temp.delete(recursive: true);
  });

  Map<String, Object> receipt(RequestOptions r) => {
    'kind': 'ledger', 'author': user, 'client_id': r.data['client_id'] as String,
    'id': 'saved',
  };

  test('首笔已入库但响应超时，备用线路复用原编号并重新匹配 Cookie', () async {
    await store.enqueue(user, {'kind': 'ledger', 'client_id': 'original'});
    final committed = <String>{};
    transport.reply = (r) async {
      committed.add(r.data['client_id'] as String);
      if (r.baseUrl == primary) {
        throw DioException(requestOptions: r, type: DioExceptionType.receiveTimeout);
      }
      return (200, receipt(r));
    };
    expect(await store.flush(dio, user), 1);
    expect(committed, {'original'});
    expect(transport.calls.map((r) => r.baseUrl), [primary, secondary]);
    for (final call in transport.calls) {
      expect(call.headers[HttpHeaders.cookieHeader],
          '${AppConfig.sessionCookieName}=${call.uri.host}');
    }
    expect(store.pending, 0);
    expect(await api.readLastRoute(), secondary);
  });

  test('两次网关故障只读同账号快照，下一笔可尝试第三线', () async {
    await store.save((await store.scope())!, 'dashboard', {'revision': 1});
    transport.reply = (r) async {
      if (r.baseUrl == third) return (200, {'revision': 2});
      return (504, {'detail': 'timeout'});
    };
    final cached = await dio.get('/api/dashboard');
    expect(cached.extra['offline'], isTrue);
    expect(cached.data['revision'], 1);
    expect(await api.readLastRoute(), isNull);
    final live = await dio.get('/api/dashboard');
    expect(live.data['revision'], 2);
    expect(transport.calls.map((r) => r.baseUrl), [primary, secondary, primary, third]);
    expect(await api.readLastRoute(), third);
  });

  for (final action in ['手动选线', '换号', '取消']) {
    test('探测期间$action不重发旧写入', () async {
      final started = Completer<void>();
      final release = Completer<bool>();
      probe = (_) {
        if (!started.isCompleted) started.complete();
        return release.future;
      };
      transport.reply = (_) async => (503, {});
      final cancel = CancelToken();
      final pending = expectLater(dio.post('/api/records',
          data: {'kind': 'ledger', 'client_id': 'once'}, cancelToken: cancel),
          throwsA(isA<DioException>()));
      await started.future.timeout(const Duration(seconds: 3));
      if (action == '手动选线') health.selectManual();
      if (action == '换号') api.bindSessionExpiry(null);
      if (action == '取消') cancel.cancel();
      release.complete(true);
      await pending;
      await Future<void>.delayed(Duration.zero);
      expect(transport.calls, hasLength(1));
      expect(await api.readLastRoute(), isNull);
    });
  }

  test('在线记账遇到无效 200 回执，保留相同编号供补传', () async {
    transport.reply = (_) async => (200, 'gateway page');
    final result = await container.read(togetherControllerProvider.notifier)
        .add('ledger', {'amount': 9.5});
    expect(result, '已离线保存，联网后自动同步');
    expect(store.pending, 1);
    transport.reply = (r) async => (200, receipt(r));
    expect(await store.flush(dio, user), 1);
    expect(transport.calls, hasLength(2));
    expect(transport.calls.first.data, transport.calls.last.data);
    expect(store.pending, 0);
  });

  test('429 业务拒绝不切换、不排队、不自动重发', () async {
    transport.reply = (_) async => (429, {'detail': '稍后再试'});
    final result = await container.read(togetherControllerProvider.notifier)
        .add('ledger', {'amount': 9.5});
    expect(result, '稍后再试');
    expect(transport.calls, hasLength(1));
    expect(store.pending, 0);
    expect(health.switched, isNull);
  });
}
