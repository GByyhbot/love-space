import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/api/refresh_batch.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/settings/settings_state.dart';
import 'package:love_space/main.dart' show prepareStartup;

void main() {
  test('冷启动并行启动三项，通知未完成前不结束准备', () async {
    final started = <String>[];
    final notifications = Completer<void>();
    var finished = false;
    final ready = prepareStartup(
      shader: () async { started.add('shader'); },
      notifications: () {
        started.add('notifications');
        return notifications.future;
      },
      audio: () async { started.add('audio'); },
    ).then((_) { finished = true; });
    await Future<void>.delayed(Duration.zero);
    expect(started, unorderedEquals(['shader', 'notifications', 'audio']));
    expect(finished, isFalse);
    notifications.complete();
    await ready;
    expect(finished, isTrue);
  });

  test('通知插件同步异常不影响其余启动任务', () async {
    var audioReady = false;
    await prepareStartup(
      shader: () async {},
      notifications: () => throw StateError('plugin unavailable'),
      audio: () async { audioReady = true; },
    );
    expect(audioReady, isTrue);
  });

  test('20 次同时刷新及在途 20 次追加只请求两次 me，保留最后角标', () async {
    final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'));
    final entered = Completer<void>();
    final release = Completer<void>();
    var calls = 0;
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) async {
      final number = ++calls;
      if (number == 2) {
        entered.complete();
        await release.future;
      }
      handler.resolve(Response(
        requestOptions: options,
        statusCode: 200,
        data: <String, dynamic>{
          'user': {'id': 'a', 'name': 'A'},
          'unread': number,
        },
      ));
    }));
    final container = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
    ]);
    final oldOwner = api.offlineStore.owner;
    addTearDown(() {
      container.dispose();
      dio.close(force: true);
      api.offlineStore.owner = oldOwner;
    });
    final ready = Completer<void>();
    container.listen(authProvider, (_, next) {
      if (next == AuthPhase.authed && !ready.isCompleted) ready.complete();
    });
    await ready.future;
    expect(calls, 1);
    final auth = container.read(authProvider.notifier);
    final initial = List.generate(20, (_) => auth.reload());
    await entered.future;
    final trailing = List.generate(20, (_) => auth.reload());
    await Future<void>.delayed(Duration.zero);
    expect(calls, 2);
    release.complete();
    await Future.wait([...initial, ...trailing]);
    expect(calls, 3);
    expect(auth.me!.unread, 3);
  });

  test('页面释放后不再启动尾随刷新，已发请求可以结束', () async {
    final gate = Completer<void>();
    var calls = 0;
    final batch = RefreshBatch(() {
      calls++;
      return gate.future;
    });
    final first = batch.request();
    await Future<void>.delayed(Duration.zero);
    final trailing = batch.request();
    batch.clear();
    gate.complete();
    await Future.wait([first, trailing]);
    expect(calls, 1);
  });

  test('刷新抛错后可以重新发起，不遗留锁', () async {
    var calls = 0;
    final batch = RefreshBatch(() async {
      if (++calls == 1) throw StateError('offline');
    });
    await expectLater(batch.request(), throwsStateError);
    await batch.request();
    expect(calls, 2);
  });

  test('重复播种不通知根主题，预览、取消及动效切换仍生效', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    var rebuilds = 0;
    container.listen(effectiveAppearanceProvider, (_, _) { rebuilds++; });
    final appearance = container.read(spaceAppearanceProvider.notifier);
    for (var i = 0; i < 20; i++) {
      appearance.seed({'name': '空间$i'});
      await container.pump();
    }
    expect(rebuilds, 0);
    appearance.preview(theme: 'rose', customColor: '#ff0000', motion: false);
    await container.pump();
    expect(container.read(effectiveAppearanceProvider).motion, isFalse);
    appearance.cancel();
    await container.pump();
    expect(container.read(effectiveAppearanceProvider).motion, isTrue);
    appearance.seed({'motion': false});
    await container.pump();
    expect(rebuilds, 3);
  });
}
