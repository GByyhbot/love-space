import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/offline_store.dart';
import 'package:love_space/core/api/session_keys.dart';
import 'package:love_space/core/config.dart';
import 'package:love_space/core/notify/notified_store.dart';
import 'package:love_space/core/notify/notify_session.dart';
import 'package:love_space/core/notify/notify_task.dart';

class _Vault implements FlutterSecureStorage {
  final values = <String, String>{};
  int reads = 0;
  int failures = 0;
  Completer<String?>? gate;

  @override
  dynamic noSuchMethod(Invocation call) {
    final key = call.namedArguments[#key] as String;
    switch (call.memberName) {
      case #read:
        reads++;
        if (failures > 0) {
          failures--;
          return Future<String?>.error(StateError('busy'));
        }
        return gate?.future ?? Future<String?>.value(values[key]);
      case #write:
        values[key] = call.namedArguments[#value] as String;
        return Future<void>.value();
      case #delete:
        values.remove(key);
        return Future<void>.value();
    }
    return super.noSuchMethod(call);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final base = AppConfig.effectiveRoutes.first;
  late _Vault vault;
  late OfflineStore store;
  setUp(() {
    vault = _Vault();
    store = OfflineStore(vault, () async => 'test');
  });

  test('并发读取仅解密一次，独立解码，完成后不缓存明文', () async {
    await store.save('a', 'trip', [1]);
    final pages = await Future.wait(
      List.generate(8, (_) => store.get('a', 'trip')),
    );
    expect(vault.reads, 1);
    (pages.first as List).add(2);
    expect(pages.last, [1]);
    expect(await store.get('a', 'trip'), [1]);
    expect(vault.reads, 2);
  });

  test('同一会话覆盖快照后，迟到的旧读取不能覆盖新内容', () async {
    final gate = vault.gate = Completer<String?>();
    final pending = store.get('a', 'trip');
    vault.gate = null;
    await store.save('a', 'trip', [2]);
    gate.complete(jsonEncode([DateTime.now().millisecondsSinceEpoch, [1]]));
    expect(await pending, isNull);
    expect(await store.get('a', 'trip'), [2]);
  });

  test('退出时作废未完成的读取，旧响应不能影响后续读写', () async {
    final gate = vault.gate = Completer<String?>();
    final pending = store.get('a', 'trip');
    store.resetSession();
    vault.gate = null;
    await store.save('a', 'trip', [2]);
    gate.complete(jsonEncode([DateTime.now().millisecondsSinceEpoch, [1]]));
    expect(await pending, isNull);
    expect(await store.get('a', 'trip'), [2]);
  });

  test('共享读取失败后下次可正常读取，各槽位独立', () async {
    await store.save('a', 'trip', [1]);
    await store.save('b', 'trip', [2]);
    vault.failures = 1;
    expect(await Future.wait([store.get('a', 'trip'), store.get('a', 'trip')]),
        [null, null]);
    expect(await Future.wait([store.get('a', 'trip'), store.get('b', 'trip')]),
        [[1], [2]]);
    expect(vault.reads, 3);
  });

  test('安全存储短暂不可用可恢复，清除后不重试空会话', () async {
    vault.values[SessionKeys.token] = 'test';
    vault.values[SessionKeys.lastRoute] = base;
    final sessions = NotifySessionStore(storage: vault);
    expect(await sessions.bind('a', '对方'), isTrue);
    vault.failures = 2;
    expect((await sessions.read())?.myId, 'a');
    await sessions.clear();
    final before = vault.reads;
    expect(await sessions.read(), isNull);
    expect(vault.reads, before + 1);
  });

  test('安全存储持续失败时最多读取三次', () async {
    vault.failures = 10;
    expect(await NotifySessionStore(storage: vault).read(), isNull);
    expect(vault.reads, 3);
  });

  for (final restored in [false, true]) {
    test('401 后仅本地复核，拒绝旧身份和其他账号，同账号刷新=$restored', () async {
      final handler = NotifyTaskHandler();
      handler.configureForTest(
        base: base,
        token: 'old',
        myId: 'a',
        store: NotifiedStore('unused'),
      );
      var calls = 0;
      var checks = 0;
      var probes = 0;
      handler.sendToMainOverride = (_) {};
      handler.statusProbeOverride = () async {
        probes++;
        return 200;
      };
      handler.connectStreamOverride = (_) async {
        if (++calls == 1) {
          final r = RequestOptions(path: '/api/events');
          throw DioException(
            requestOptions: r,
            response: Response(requestOptions: r, statusCode: 401),
          );
        }
        return null;
      };
      handler.readSessionOverride = () async {
        checks++;
        if (checks == 1) return NotifySession(base, 'old', 'a', '对方');
        if (checks == 2) return NotifySession(base, 'new', 'b', '对方');
        return restored ? NotifySession(base, 'new', 'a', '对方') : null;
      };
      await handler.connectForTest();
      for (var i = 0; i < (restored ? 3 : 6); i++) {
        await handler.probeForTest();
      }
      expect(checks, 3);
      expect(calls, restored ? 2 : 1);
      expect(probes, 0);
      await handler.onDestroy(DateTime.now(), false);
    });
  }
}
