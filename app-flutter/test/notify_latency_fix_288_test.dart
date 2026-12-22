import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/notify/notified_store.dart';
import 'package:love_space/core/notify/notify_latency_log.dart';
import 'package:love_space/core/notify/notify_task.dart';
import 'package:love_space/core/notify/notify_session.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('notify_latency_288_');
    latencyLogFileOverride = () async =>
        File('${tempDir.path}${Platform.pathSeparator}notify-latency.log');
    screenInteractiveOverride = () async => 'false';
  });

  tearDown(() async {
    latencyLogFileOverride = null;
    screenInteractiveOverride = null;
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  NotifyTaskHandler buildHandler(
    NotifiedStore store, {
    required DateTime Function() nowFn,
    int lastUnread = 0,
  }) {
    final handler = NotifyTaskHandler()..nowOverride = nowFn;
    handler.configureForTest(
      base: 'https://example.invalid',
      token: 'tok-test',
      myId: 'u1',
      partnerName: '小张',
      store: store,
      lastEventAt: nowFn(),
      lastUnread: lastUnread,
      foreground: false,
    );
    handler.sendToMainOverride = (_) {};
    handler.fetchChatOverride = () async => const <Map<String, dynamic>>[];
    handler.fetchNoticesOverride = () async => const <Map<String, dynamic>>[];
    return handler;
  }

  NotifyTaskHandler noticeHandler(NotifiedStore store) {
    final handler = buildHandler(store, nowFn: DateTime.now);
    handler.fetchNoticesOverride = () async => [
      {
        'id': 'n1', 'event': 'note', 'title': '留言',
        'created': DateTime.now().millisecondsSinceEpoch / 1000,
        'seen': false, 'record_id': 'r1',
      },
    ];
    return handler;
  }

  const signal = '{"other":true}';

  test('查询亮屏期间退出账号，不再发起旧通知', () async {
    final store = NotifiedStore('${tempDir.path}/screen.json');
    final handler = noticeHandler(store);
    final started = Completer<void>();
    final screen = Completer<String>();
    screenInteractiveOverride = () {
      started.complete();
      return screen.future;
    };
    var calls = 0;
    handler.showItemOverride = (_) async {
      calls++;
      return true;
    };
    final pending = handler.handleDataForTest(signal);
    await started.future.timeout(const Duration(seconds: 2));
    handler.onReceiveData({'type': 'sessionCleared'});
    screen.complete('false');
    await pending;
    expect(calls, 0);
    expect(store.contains('notice:n1'), isFalse);
  });

  test('系统弹窗未完成时收到重复事件只投递一次', () async {
    final store = NotifiedStore('${tempDir.path}/duplicate.json');
    final handler = noticeHandler(store);
    final started = Completer<void>();
    final result = Completer<bool>();
    var calls = 0;
    handler.showItemOverride = (_) {
      calls++;
      if (!started.isCompleted) started.complete();
      return result.future;
    };
    final pending = handler.handleDataForTest(signal);
    await started.future.timeout(const Duration(seconds: 2));
    await handler.handleDataForTest(signal).timeout(const Duration(seconds: 2));
    result.complete(true);
    await pending;
    expect(calls, 1);
    expect(store.contains('notice:n1'), isTrue);
    await handler.onDestroy(DateTime.now(), false);
  });

  test('服务停止后迟到的失败不回退主界面，迟到的确认不写入', () async {
    final store = NotifiedStore('${tempDir.path}/late.json');
    final handler = noticeHandler(store);
    final started = Completer<void>();
    final result = Completer<bool>();
    final messages = <Map<String, dynamic>>[];
    handler.sendToMainOverride = messages.add;
    handler.showItemOverride = (_) {
      started.complete();
      return result.future;
    };
    final pending = handler.handleDataForTest(signal);
    await started.future.timeout(const Duration(seconds: 2));
    await handler.onDestroy(DateTime.now(), false);
    result.complete(false);
    await pending;
    handler.onReceiveData({'type': 'notify_ack', 'keys': ['notice:n1']});
    expect(messages.where((m) => m['type'] == 'notify'), isEmpty);
    expect(store.contains('notice:n1'), isFalse);
  });

  test('上一轮补拉迟到不能污染重启后的服务或继续触发未读补拉', () async {
    final old = NotifiedStore('${tempDir.path}/old.json');
    final handler = noticeHandler(old);
    final gate = Completer<List<Map<String, dynamic>>>();
    handler.fetchChatOverride = () => gate.future;
    var pulls = 0;
    handler.fetchNoticesOverride = () async {
      pulls++;
      return [];
    };
    final pending = handler.handleDataForTest('{"chat":true,"other":true}');
    await handler.onDestroy(DateTime.now(), false);
    final next = NotifiedStore('${tempDir.path}/new.json');
    handler.configureForTest(base: 'https://example.invalid', token: 'new',
        myId: 'u3', store: next);
    gate.complete([]);
    await pending;
    expect(pulls, 0);
    await handler.handleDataForTest(signal);
    expect(pulls, 1);
    await handler.onDestroy(DateTime.now(), false);
  });

  test('并发保存期间新增的聊天和通知去重键在重启后都能读回', () async {
    final path = '${tempDir.path}/seen.json';
    final store = NotifiedStore(path);
    store.addAll(['chat:0']);
    final first = store.save();
    for (var i = 1; i <= 100; i++) {
      store.addAll(['notice:$i', 'chat:$i']);
      expect(store.save(), same(first));
    }
    await first;
    expect(store.dirty, isFalse);
    final restored = NotifiedStore(path);
    await restored.load();
    expect(restored.contains('chat:0'), isTrue);
    for (var i = 1; i <= 100; i++) {
      expect(restored.contains('chat:$i'), isTrue);
      expect(restored.contains('notice:$i'), isTrue);
    }
    expect(File('$path.tmp').existsSync(), isFalse);
  });

  test('建连失败解除重入锁，退避结束自动重试', () async {
    final handler = buildHandler(NotifiedStore('${tempDir.path}/retry.json'),
        nowFn: DateTime.now);
    final stream = StreamController<List<int>>.broadcast();
    final recovered = Completer<void>();
    var attempts = 0;
    handler.connectStreamOverride = (_) async {
      if (++attempts == 1) throw const SocketException('offline');
      recovered.complete();
      return stream.stream;
    };
    try {
      await handler.connectForTest();
      expect(handler.isConnecting, isFalse);
      await recovered.future.timeout(kReconnectBase + const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(attempts, 2);
      expect(handler.hasActiveStream, isTrue);
    } finally {
      await handler.onDestroy(DateTime.now(), false);
      await stream.close();
    }
  });

  test('后台探针返回前心跳恢复，不重建健康连接', () async {
    var now = DateTime.utc(2026, 12, 19);
    final handler = buildHandler(NotifiedStore('${tempDir.path}/probe.json'),
        nowFn: () => now);
    final stream = StreamController<List<int>>.broadcast(sync: true);
    final probe = Completer<int>();
    var calls = 0;
    handler.statusProbeOverride = () => probe.future;
    handler.connectStreamOverride = (_) async {
      calls++;
      return stream.stream;
    };
    try {
      await handler.connectForTest();
      now = now.add(const Duration(seconds: 26));
      final pending = handler.probeForTest();
      stream.add(utf8.encode(': heartbeat\n\n'));
      probe.complete(200);
      await pending;
      expect(calls, 1);
      expect(handler.hasActiveStream, isTrue);
    } finally {
      await handler.onDestroy(now, false);
      await stream.close();
    }
  });

  test('会话失效暂停后台探测，收到新会话后重新建立连接', () async {
    final handler = buildHandler(NotifiedStore('${tempDir.path}/session.json'),
        nowFn: DateTime.now);
    final stream = StreamController<List<int>>.broadcast();
    var calls = 0;
    var probes = 0;
    handler.statusProbeOverride = () async {
      probes++;
      return 200;
    };
    handler.connectStreamOverride = (_) async {
      if (++calls == 1) {
        final request = RequestOptions(path: '/api/events');
        throw DioException(requestOptions: request,
            response: Response(requestOptions: request, statusCode: 401));
      }
      return stream.stream;
    };
    try {
      await handler.connectForTest();
      await handler.probeForTest();
      expect(probes, 0);
      handler.readSessionOverride = () async =>
          const NotifySession('https://example.invalid', 'tok-test', 'u1', '对方');
      handler.onReceiveData({'type': 'session', 'token': 'ignored'});
      handler.onReceiveData({'type': 'foreground', 'value': true});
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1, reason: '拒绝通道注入和已失效会话');
      handler.readSessionOverride = () async =>
          const NotifySession('https://example.invalid', 'new-session', 'u2', '对方');
      handler.onReceiveData({'type': 'session'});
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1, reason: '不能跨账号接管旧服务');
      handler.readSessionOverride = () async =>
          const NotifySession('https://example.invalid', 'new-session', 'u1', '对方');
      handler.onReceiveData({'type': 'session'});
      await Future<void>.delayed(Duration.zero);
      expect(calls, 2);
      expect(handler.hasActiveStream, isTrue);
    } finally {
      await handler.onDestroy(DateTime.now(), false);
      await stream.close();
    }
  });

  test('死链自愈：24s 不重连；>=25s 即使 _sseSub 非空也强掐重连；并发 _connect 仅发起 1 条',
      () async {
    var now = DateTime.utc(2026, 11, 29, 12, 0, 0);
    final store = NotifiedStore('${tempDir.path}${Platform.pathSeparator}s1.json');
    final handler = buildHandler(store, nowFn: () => now);

    final firstConnGate = Completer<Stream<List<int>>?>();
    final stream1Controller = StreamController<List<int>>();
    final listening = Completer<void>();
    final stream2Controller = StreamController<List<int>>(
      onListen: () => listening.complete(),
    );
    addTearDown(() async {
      await stream1Controller.close();
      await stream2Controller.close();
    });

    final cancelTokens = <CancelToken>[];
    var connectCalls = 0;
    handler.connectStreamOverride = (token) async {
      connectCalls += 1;
      cancelTokens.add(token);
      if (connectCalls == 1) {
        return firstConnGate.future;
      }
      return stream2Controller.stream;
    };

    var probeCalls = 0;
    handler.statusProbeOverride = () async {
      probeCalls += 1;
      return 200;
    };

    // 并发重入：首个 _connect 尚未返回时，第二次调用直接被 _connecting 挡住
    final f1 = handler.connectForTest();
    final f2 = handler.connectForTest();
    expect(handler.isConnecting, isTrue);
    expect(connectCalls, 1);

    firstConnGate.complete(stream1Controller.stream);
    await Future.wait([f1, f2]);
    expect(handler.isConnecting, isFalse);
    expect(handler.hasActiveStream, isTrue);

    // 24s 未到 25s 阈值：_probe 直接早退，不触发重连
    now = now.add(const Duration(seconds: 24));
    await handler.probeForTest();
    expect(probeCalls, 0);
    expect(connectCalls, 1);
    expect(cancelTokens.first.isCancelled, isFalse);

    // 25s 到达且探针 200：即便 _sseSub 非空也必须 CancelToken 强掐并重建流
    now = now.add(const Duration(seconds: 1));
    await handler.probeForTest();
    expect(probeCalls, 1);
    expect(cancelTokens.first.isCancelled, isTrue);
    expect(connectCalls, 2);
    // 探针只发起重连，等待新流实际订阅后再验证连接状态。
    await listening.future.timeout(const Duration(seconds: 2));
    expect(handler.hasActiveStream, isTrue);
  });

  test('未读持平（unread==1 且 other=true）仍拉取通知，并由 NotifiedStore 去重不重弹',
      () async {
    var now = DateTime.utc(2026, 11, 29, 12, 10, 0);
    final store = NotifiedStore('${tempDir.path}${Platform.pathSeparator}s2.json');
    final handler = buildHandler(store, nowFn: () => now, lastUnread: 1);

    final shownIds = <String>[];
    var fetchCount = 0;
    var noticeList = <Map<String, dynamic>>[
      {
        'id': 'n-old',
        'event': 'note',
        'title': '旧留言',
        'created': 1795950000.0,
        'seen': false,
        'record_id': 'r-old',
      },
    ];
    handler.fetchNoticesOverride = () async {
      fetchCount += 1;
      return noticeList;
    };
    handler.showItemOverride = (item) async {
      shownIds.add(item.recordId);
      return true;
    };

    // 首条 unread=1 + other=true → 弹 n-old，记录 lastUnread=1
    await handler.handleDataForTest(
        jsonEncode({'refresh': true, 'unread': 1, 'other': true, 'ts': 1000}));
    expect(fetchCount, 1);
    expect(shownIds, ['r-old']);

    // 模拟“读1来1”后 unread 仍为 1 且 other=true
    noticeList = <Map<String, dynamic>>[
      ...noticeList,
      {
        'id': 'n-new',
        'event': 'note',
        'title': '新留言',
        'created': 1795950020.0,
        'seen': false,
        'record_id': 'r-new',
      },
    ];
    await handler.handleDataForTest(
        jsonEncode({'refresh': true, 'unread': 1, 'other': true, 'ts': 2000}));
    expect(fetchCount, 2);
    expect(shownIds, ['r-old', 'r-new']);
  });

  test('直弹失败不写 NotifiedStore；仅直弹成功或 notify_ack 后写盘并追加 <=30 条延迟日志',
      () async {
    var now = DateTime.utc(2026, 11, 29, 12, 20, 0);
    final store = NotifiedStore('${tempDir.path}${Platform.pathSeparator}s3.json');
    final handler = buildHandler(store, nowFn: () => now, lastUnread: 0);

    final sentToMain = <Map<String, dynamic>>[];
    handler.sendToMainOverride = sentToMain.add;
    handler.fetchChatOverride = () async => [
          {
            'id': 'c-1',
            'author': 'u2',
            'created': 1795950000.0,
            'updated': 1795950000.0,
            'body': {'content': '下班了吗'},
          },
        ];

    // 1) 直弹失败 → 回退主 isolate，且此时不得标记 chat:c-1 已通知
    handler.showItemOverride = (_) async => false;
    await handler.handleDataForTest(jsonEncode({
      'refresh': true,
      'chat': true,
      'unread': 0,
      'ts': now.millisecondsSinceEpoch - 50,
    }));
    expect(store.contains('chat:c-1'), isFalse);
    expect(
      sentToMain.any((m) => m['type'] == 'notify'),
      isTrue,
    );
    expect(await readNotifyLatencyLog(), isEmpty);

    // 2) 主 isolate 回传 notify_ack → 才记入 NotifiedStore 并落延迟日志
    now = now.add(const Duration(milliseconds: 120));
    handler.onReceiveData({
      'type': 'notify_ack',
      'keys': ['chat:c-1'],
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(store.contains('chat:c-1'), isTrue);
    final logAfterAck = await readNotifyLatencyLog();
    expect(logAfterAck, contains('c-1'));
    expect(logAfterAck, contains('false'));

    // 3) 直弹成功（35 条依次落盘）→ 直接写入 NotifiedStore 并按 30 条环形裁剪
    handler.showItemOverride = (_) async => true;
    for (var i = 1; i <= 35; i++) {
      now = now.add(const Duration(seconds: 1));
      final recId = 'c-ring-$i';
      handler.fetchChatOverride = () async => [
            {
              'id': recId,
              'author': 'u2',
              'created': 1795950100.0 + i,
              'updated': 1795950100.0 + i,
              'body': {'content': 'msg $i'},
            },
          ];
      await handler.handleDataForTest(jsonEncode({
        'refresh': true,
        'chat': true,
        'unread': 0,
        'ts': now.millisecondsSinceEpoch - 20,
      }));
      expect(store.contains('chat:$recId'), isTrue);
    }

    final finalLog = await readNotifyLatencyLog();
    final lines =
        finalLog.split('\n').where((l) => l.trim().isNotEmpty).toList();
    expect(lines.length, kMaxLatencyLogEntries);
    expect(lines.first, contains('c-ring-6'));
    expect(lines.last, contains('c-ring-35'));
  });
}
