/// C1 模块 4 · 离线队列并发串行锁、批量入队与确定性 client_id 护栏。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/peer/peer_report_queue.dart';
import 'package:love_space/core/peer/peer_state_collector.dart';

class _AsyncAdapter implements HttpClientAdapter {
  _AsyncAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );

Dio _dio(_AsyncAdapter adapter) => Dio(BaseOptions(
      baseUrl: 'https://test.local',
      validateStatus: api.validateAppStatus,
    ))
      ..httpClientAdapter = adapter;

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('peer-queue-c1-');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  PendingReport makeUsage(int i) => PendingReport(
        scene: '',
        clientId: 'cid-$i',
        createdAt: 1796000000.0 + i,
        kind: 'usage.session',
        payload: {'app': 'App$i', 'pkg': 'com.ex.a$i', 'start': 100.0 + i, 'end': 120.0 + i, 'dur': 20},
        push: false,
      );

  test('20 concurrent enqueue calls preserve all 20 items without lost overwrite', () async {
    final outbox = ReportOutbox(dirProvider: () async => tempDir);
    await Future.wait(List.generate(20, (i) => outbox.enqueue(makeUsage(i))));

    final loaded = await outbox.load();
    expect(loaded.length, 20);
    expect(loaded.map((e) => e.clientId).toSet().length, 20);
  });

  test('enqueue during active flush triggers auto-continuation and delivers 20/20', () async {
    final outbox = ReportOutbox(dirProvider: () async => tempDir);
    await outbox.enqueueAll(List.generate(10, (i) => makeUsage(i)));

    final gate = Completer<void>();
    var firstReq = true;
    final delivered = <String>[];
    final adapter = _AsyncAdapter((opts) async {
      final data = opts.data as Map;
      delivered.add((data['client_id'] ?? '').toString());
      if (firstReq) {
        firstReq = false;
        await gate.future;
      }
      return _json({'ok': true, 'created': true, 'event': {'id': 'x'}});
    });

    final flushFuture = outbox.flush(_dio(adapter));
    // Give flush time to reach the first HTTP call, then enqueue 10 more concurrently.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await Future.wait(List.generate(10, (i) => outbox.enqueue(makeUsage(10 + i))));
    gate.complete();

    final res = await flushFuture;
    expect(res.sent, greaterThan(0));
    expect(await outbox.load(), isEmpty);
    expect(delivered.toSet().length, 20);
  });

  test('enqueueAll deduplicates within batch and against disk', () async {
    final outbox = ReportOutbox(dirProvider: () async => tempDir);
    await outbox.enqueueAll([makeUsage(1), makeUsage(1), makeUsage(2)]);
    await outbox.enqueueAll([makeUsage(2), makeUsage(3)]);

    final loaded = await outbox.load();
    expect(loaded.map((e) => e.clientId).toList(), ['cid-1', 'cid-2', 'cid-3']);
  });

  test('usageSessionClientId is deterministic and routes usage.snapshot cleanly', () async {
    final p = <String, Object?>{
      'pkg': kMaskedPkg,
      'app': '其他应用',
      'masked': true,
      'start': 1796000010.2,
      'end': 1796000090.8,
      'dur': 81,
    };
    expect(usageSessionClientId(p), usageSessionClientId(Map.of(p)));

    final outbox = ReportOutbox(dirProvider: () async => tempDir);
    await outbox.enqueue(PendingReport(
      scene: '',
      clientId: 'usage-snap-2026-12-01-100',
      createdAt: 1796000100.0,
      kind: 'usage.snapshot',
      payload: {'day': '2026-12-01', 'snapshot_end': 1796000100.0, 'screen_sec': 120},
      push: false,
    ));
    final adapter = _AsyncAdapter((opts) async => _json({'ok': true, 'updated': true}));
    final res = await outbox.flush(_dio(adapter));
    expect(res.sent, 1);
    expect(adapter.requests.single.path, '/api/peer/usage-snapshot');
    expect(await outbox.load(), isEmpty);
  });
}
