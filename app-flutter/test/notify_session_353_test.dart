import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/session_keys.dart';
import 'package:love_space/core/config.dart';
import 'package:love_space/core/notify/notified_store.dart';
import 'package:love_space/core/notify/notify_session.dart';
import 'package:love_space/core/notify/notify_task.dart';

class _BrokenStorage implements FlutterSecureStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unavailable');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const vault = FlutterSecureStorage();
  late NotifySessionStore sessions;
  const token = 'test-session-only-353';
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({
      SessionKeys.token: token,
      SessionKeys.lastRoute: AppConfig.effectiveRoutes.first,
    });
    sessions = NotifySessionStore(storage: vault);
  });

  test('通知引擎重启只读加密正本，配置没有复制凭据，所有内置线路可用', () async {
    expect(await sessions.bind('a', '搭档'), isTrue);
    final raw = await vault.read(key: NotifySessionStore.profileKey);
    expect(raw, isNot(contains(token)));
    final engine = NotifySessionStore(storage: vault);
    for (final base in AppConfig.effectiveRoutes) {
      await vault.write(key: SessionKeys.lastRoute, value: base);
      final restored = await engine.read();
      expect(restored?.myId, 'a');
      expect(restored?.partner, '搭档');
      expect(restored?.base, base);
      expect(restored?.token, token);
    }
  });

  test('旧版字段只删除，单键错误不打断其余清理', () async {
    final keys = <String>[];
    await NotifySessionStore.removeLegacy(
      remove: (key) async {
        keys.add(key);
        if (key == 'notify_token') throw StateError('unavailable');
      },
    );
    expect(keys, [
      'notify_token',
      'notify_base',
      'notify_myid',
      'notify_partner',
    ]);
    expect(await sessions.read(), isNull);
    for (final path in ['notify_task', 'notify_service', 'notify_session']) {
      final source = File('lib/core/notify/$path.dart').readAsStringSync();
      expect(source, isNot(contains('FlutterForegroundTask.saveData')));
      expect(source, isNot(contains('FlutterForegroundTask.getData')));
    }
  });

  test('会话更换、缺少正本或安全存储不可用时拒绝恢复', () async {
    await sessions.bind('a', '搭档');
    await vault.write(key: SessionKeys.token, value: 'different');
    expect(await sessions.read(), isNull);
    expect(await sessions.bind('b', '新搭档'), isTrue);
    expect((await sessions.read())?.myId, 'b');
    await vault.delete(key: SessionKeys.token);
    expect(await sessions.read(), isNull);
    final broken = NotifySessionStore(storage: _BrokenStorage());
    expect(await broken.read(), isNull);
    expect(await broken.bind('b', '搭档'), isFalse);
    await broken.clear();
  });

  test('拒绝外部地址、损坏的身份配置和非法凭据', () async {
    await sessions.bind('a', '搭档');
    for (final base in [
      'https://example.invalid',
      '${AppConfig.effectiveRoutes.first}/x',
    ]) {
      await vault.write(key: SessionKeys.lastRoute, value: base);
      expect(await sessions.read(), isNull);
    }
    await vault.write(
      key: SessionKeys.lastRoute,
      value: AppConfig.effectiveRoutes.first,
    );
    await vault.write(key: NotifySessionStore.profileKey, value: '{');
    expect(await sessions.read(), isNull);
    await vault.write(key: SessionKeys.token, value: 'bad\r\nvalue');
    expect(await sessions.bind('a', '搭档'), isFalse);
  });

  test('退出优先于尚未完成的绑定，仅清通知配置', () async {
    final pending = sessions.bind('a', '搭档');
    await sessions.clear();
    expect(await pending, isFalse);
    expect(await sessions.read(), isNull);
    expect(await vault.read(key: SessionKeys.token), token);
    await sessions.bind('a', '搭档');
    await sessions.clear();
    expect(await sessions.read(), isNull);
  });

  test('退出期间的异步刷新与线路变化不会重启连接', () async {
    final handler = NotifyTaskHandler();
    handler.configureForTest(
      base: AppConfig.effectiveRoutes.first,
      token: token,
      myId: 'a',
      store: NotifiedStore('unused'),
    );
    final gate = Completer<NotifySession?>();
    handler.readSessionOverride = () => gate.future;
    var calls = 0;
    handler.connectStreamOverride = (_) async {
      calls++;
      return null;
    };
    handler.onReceiveData({'type': 'route', 'base': 'https://example.invalid'});
    handler.onReceiveData({'type': 'session'});
    handler.onReceiveData({'type': 'sessionCleared'});
    gate.complete(
      NotifySession(AppConfig.effectiveRoutes.first, 'new', 'a', '搭档'),
    );
    await Future<void>.delayed(Duration.zero);
    await handler.probeForTest();
    expect(calls, 0);
    expect(handler.hasActiveStream, isFalse);
  });
}
