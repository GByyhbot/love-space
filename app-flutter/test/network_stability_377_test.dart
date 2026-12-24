import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart';
import 'package:love_space/core/api/route_health.dart';
import 'package:love_space/core/sse/sse_client.dart';

class _FnAdapter implements HttpClientAdapter {
  _FnAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  test('SseClient 退避期间收到 baseProvider 换线通知时立即重连新线路', () async {
    var activeBase = 'https://route-a.invalid';
    final requestedBases = <String>[];
    final failedOnA = Completer<void>();
    final connectedOnB = Completer<void>();
    final streamB = StreamController<Uint8List>.broadcast();
    addTearDown(streamB.close);

    final container = ProviderContainer(overrides: [
      baseProvider.overrideWith((_) async => activeBase),
      dioProvider.overrideWith((ref) async {
        final base = await ref.watch(baseProvider.future);
        final dio = Dio(BaseOptions(
          baseUrl: base,
          validateStatus: (s) => s != null && s < 500,
        ));
        dio.httpClientAdapter = _FnAdapter((opts) async {
          requestedBases.add(opts.baseUrl);
          if (opts.baseUrl == 'https://route-a.invalid') {
            if (!failedOnA.isCompleted) failedOnA.complete();
            throw DioException(
              requestOptions: opts,
              type: DioExceptionType.connectionError,
            );
          }
          if (!connectedOnB.isCompleted) connectedOnB.complete();
          return ResponseBody(
            streamB.stream,
            200,
            headers: {
              Headers.contentTypeHeader: ['text/event-stream'],
            },
          );
        });
        return dio;
      }),
    ]);
    addTearDown(container.dispose);
    final sseSub = container.listen(sseProvider, (_, _) {});
    addTearDown(sseSub.close);

    container.read(sseProvider.notifier).start();
    // 精准等待 route-a 失败并进入 3s 退避，不依赖固定 80ms 墙钟。
    await failedOnA.future.timeout(const Duration(seconds: 3));
    for (var i = 0; i < 40 && container.read(sseProvider).phase != SsePhase.idle; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(requestedBases, ['https://route-a.invalid']);
    expect(container.read(sseProvider).phase, SsePhase.idle);

    // 模拟五线路自动切到 route-b，远早于 3s 退避到期。
    activeBase = 'https://route-b.invalid';
    container.invalidate(baseProvider);
    await connectedOnB.future.timeout(const Duration(seconds: 2));
    for (var i = 0; i < 40 && container.read(sseProvider).phase != SsePhase.connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(requestedBases, ['https://route-a.invalid', 'https://route-b.invalid']);
    expect(container.read(sseProvider).phase, SsePhase.connected);
    container.read(sseProvider.notifier).stop();
  });

  test('SseClient 遇网关 200 text/html 响应不进入 connected，转入退避重试', () async {
    final dio = Dio(BaseOptions(
      baseUrl: 'https://portal.invalid',
      validateStatus: (s) => s != null && s < 500,
    ));
    dio.httpClientAdapter = _FnAdapter((_) async {
      return ResponseBody.fromString(
        '<html><body>Captive Portal</body></html>',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/html; charset=utf-8'],
        },
      );
    });
    final container = ProviderContainer(overrides: [
      baseProvider.overrideWith((_) async => 'https://portal.invalid'),
      dioProvider.overrideWith((_) async => dio),
    ]);
    addTearDown(container.dispose);

    container.read(sseProvider.notifier).start();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final st = container.read(sseProvider);
    expect(st.phase, SsePhase.idle);
    expect(st.lastError, '非事件流响应');
    container.read(sseProvider.notifier).stop();
  });

  test('parseSseChunk 跨 TCP 分包拼出完整注释心跳时标记 sawComment', () {
    final p1 = parseSseChunk('', ': hear');
    expect(p1.sawComment, isFalse);
    expect(p1.carry, ': hear');

    final p2 = parseSseChunk(p1.carry, 'tbeat\n\n');
    expect(p2.sawComment, isTrue);
    expect(p2.carry, isEmpty);
    expect(p2.events, isEmpty);

    final p3 = parseSseChunk('', 'data: ${jsonEncode({'chat': true})}\n\n');
    expect(p3.events, hasLength(1));
    expect(p3.events.first.chat, isTrue);
  });

  test('RouteHealth 刚切到备用线遇二级故障可立刻切第三线，且仍拦截原线重切与冷却期内回切', () async {
    var clock = DateTime(2026, 12, 24, 12, 0, 0);
    const a = 'https://a.invalid';
    const b = 'https://b.invalid';
    const c = 'https://c.invalid';
    final healthy = <String>{b, c};
    final health = RouteHealth(
      [a, b, c],
      (url) async => healthy.contains(url),
      clock: () => clock,
    );

    // 1. A 故障 -> 切到 B
    expect(await health.choose(a), b);
    // 2. 5 秒内原线 A 的并发旧请求不能重复触发切换，回切也被冷却拦截
    clock = clock.add(const Duration(seconds: 5));
    expect(await health.choose(a), isNull);
    expect(await health.choose(b, recovery: true), isNull);
    // 3. 5 秒内新线路 B 也挂了 -> 允许立刻切往第三线 C
    healthy.remove(b);
    expect(await health.choose(b), c);
  });
}
