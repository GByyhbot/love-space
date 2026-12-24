import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:love_space/core/audio/song_audio_handler.dart';
import 'package:love_space/core/notify/notified_store.dart';
import 'package:love_space/core/notify/notify_task.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/main.dart' show routerProvider;

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final stateController = StreamController<PlayerState>.broadcast();
  final eventController = StreamController<PlaybackEvent>.broadcast();
  bool disposed = false;

  @override
  Stream<PlayerState> get playerStateStream => stateController.stream;

  @override
  Stream<PlaybackEvent> get playbackEventStream => eventController.stream;

  @override
  bool get playing => false;

  @override
  ProcessingState get processingState => ProcessingState.idle;

  @override
  Duration get position => Duration.zero;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  Future<void> dispose() async {
    disposed = true;
    await stateController.close();
    await eventController.close();
  }
}

class _StaticAuth extends AuthNotifier {
  @override
  AuthPhase build() => AuthPhase.out;
}

void main() {
  test('NotifyTaskHandler 离线探针连续失败指数退避，切回前台与成功探测立即重置', () async {
    final tmp = await Directory.systemTemp.createTemp('notify_backoff_378_');
    addTearDown(() => tmp.delete(recursive: true));
    final store = NotifiedStore('${tmp.path}${Platform.pathSeparator}notified.json');

    var now = DateTime(2026, 12, 24, 2, 0, 0);
    var probeCalls = 0;
    var probeStatus = 503;

    final handler = NotifyTaskHandler();
    handler.nowOverride = () => now;
    handler.statusProbeOverride = () async {
      probeCalls++;
      return probeStatus;
    };
    handler.connectStreamOverride = (_) async => null;
    handler.sendToMainOverride = (_) {};
    addTearDown(() => handler.onDestroy(now, false));

    handler.configureForTest(
      base: 'https://love.example.test',
      token: 'tok',
      myId: 'u1',
      store: store,
      lastEventAt: now.subtract(const Duration(seconds: 60)),
    );

    // 第 1 次失败 → 退避 10s
    await handler.probeForTest();
    expect(probeCalls, 1);
    expect(handler.probeFailCount, 1);

    // 5 秒后仍在退避期内 → 跳过（不发请求）
    now = now.add(const Duration(seconds: 5));
    await handler.probeForTest();
    expect(probeCalls, 1);

    // 10 秒到期 → 第 2 次探测失败 → 退避 20s
    now = now.add(const Duration(seconds: 5));
    await handler.probeForTest();
    expect(probeCalls, 2);
    expect(handler.probeFailCount, 2);

    // 15 秒后仍跳过
    now = now.add(const Duration(seconds: 15));
    await handler.probeForTest();
    expect(probeCalls, 2);

    // 切回前台 → 立即重置退避，允许马上探测
    handler.onReceiveData({'type': 'foreground', 'value': true});
    expect(handler.probeFailCount, 0);
    probeStatus = 200;
    await handler.probeForTest();
    expect(probeCalls, 3);
    expect(handler.probeFailCount, 0);
  });

  test('SongAudioHandler.dispose 释放全部流订阅、休眠定时器与播放器', () async {
    final fakePlayer = _FakeAudioPlayer();
    final handler = SongAudioHandler(player: fakePlayer);
    handler.observe((_) async => '/tmp/song.m4a');
    handler.setSleep(const Duration(minutes: 10));

    expect(fakePlayer.stateController.hasListener, isTrue);
    expect(fakePlayer.eventController.hasListener, isTrue);
    expect(handler.sleepAt, isNotNull);

    await handler.dispose();

    expect(fakePlayer.disposed, isTrue);
    expect(fakePlayer.stateController.hasListener, isFalse);
    expect(fakePlayer.eventController.hasListener, isFalse);
    expect(handler.sleepAt, isNull);
  });

  test('routerProvider 随容器销毁释放 GoRouter 且不抛异常', () {
    final container = ProviderContainer(overrides: [
      authProvider.overrideWith(_StaticAuth.new),
    ]);
    final router = container.read(routerProvider);
    expect(router.configuration.routes, isNotEmpty);
    expect(() => container.dispose(), returnsNormally);
  });
}
