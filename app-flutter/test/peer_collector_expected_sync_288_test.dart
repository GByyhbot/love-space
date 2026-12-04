import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/peer/peer_expected_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeCollectorAdapter implements HttpClientAdapter {
  _FakeCollectorAdapter(this.handler);

  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('syncPeerCollectorExpected 发送 PUT /api/peer/collector-state 并清理待补报标记',
      () async {
    final calls = <Map<String, Object?>>[];
    final dio = Dio(BaseOptions(validateStatus: (s) => s != null && s < 500));
    dio.httpClientAdapter = _FakeCollectorAdapter((options) async {
      calls.add(<String, Object?>{
        'method': options.method,
        'path': options.path,
        'data': options.data,
      });
      return ResponseBody.fromString(
        jsonEncode(<String, Object?>{'ok': true}),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    });

    await writePeerExpectedSyncPending(true);
    final okOn = await syncPeerCollectorExpected(expected: true, dio: dio);
    expect(okOn, isTrue);
    expect(await readPeerExpectedSyncPending(), isFalse);

    final okOff = await syncPeerCollectorExpected(expected: false, dio: dio);
    expect(okOff, isTrue);
    expect(await readPeerExpectedSyncPending(), isFalse);

    expect(calls, [
      {
        'method': 'PUT',
        'path': '/api/peer/collector-state',
        'data': {'expected': true, 'sampling_mode': 'continuous'},
      },
      {
        'method': 'PUT',
        'path': '/api/peer/collector-state',
        'data': {'expected': false, 'sampling_mode': 'continuous'},
      },
    ]);
  });


  test('上报 Dio 必须带 X-Love-Space: 1（漏带 → 服务端一律 403，落行恒 0）', () {
    final dio = buildCollectorSyncDio('https://example.test/', 'tok');
    expect(dio.options.headers['X-Love-Space'], '1');
    expect(dio.options.headers['Cookie'], 'love_session=tok');
    dio.close(force: true);
  });

  test('上报失败记入本地待补报标记且不抛异常；下次重试成功后清除标记', () async {
    await writePeerExpectedOn(true);
    var shouldFail = true;
    final sentPayloads = <Object?>[];

    final dio = Dio(BaseOptions(validateStatus: (s) => s != null && s < 500));
    dio.httpClientAdapter = _FakeCollectorAdapter((options) async {
      sentPayloads.add(options.data);
      if (shouldFail) {
        return ResponseBody.fromString('{"detail":"down"}', 503);
      }
      return ResponseBody.fromString('{"ok":true}', 200);
    });

    final failRes = await syncPeerCollectorExpected(dio: dio);
    expect(failRes, isFalse);
    expect(await readPeerExpectedSyncPending(), isTrue);

    shouldFail = false;
    final retryRes = await syncPeerCollectorExpected(dio: dio);
    expect(retryRes, isTrue);
    expect(await readPeerExpectedSyncPending(), isFalse);
    expect(sentPayloads, [
      {'expected': true, 'sampling_mode': 'continuous'},
      {'expected': true, 'sampling_mode': 'continuous'},
    ]);
  });

  test('缺少登录会话（baseUrl/token 为空）时静默失败并保留待补报标记', () async {
    final ok = await syncPeerCollectorExpected(
      expected: true,
      baseUrl: '',
      token: '',
    );
    expect(ok, isFalse);
    expect(await readPeerExpectedSyncPending(), isTrue);
  });
}
