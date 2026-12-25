import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/peer/peer_locator.dart' show peerLogoutReset;
import 'package:love_space/core/peer/peer_state_collector.dart';
import 'package:love_space/core/peer/peer_usage_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('syncUsageDays 未接受样本时直接拦截返回 0，不触发原生通道', () async {
    const channel = MethodChannel('peer_loc/native');
    var calls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'syncUsageDays') calls++;
      return const {'days': 7};
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    await peerLogoutReset();
    final n = await syncUsageDays(days: 7);
    expect(n, 0);
    expect(calls, 0);
  });

  test('PeerCurrentApp.fromJson 兼容后端 live.start 与 since 字段', () {
    final fromStart = PeerCurrentApp.fromJson(const {
      'app': '微信',
      'start': 1700000100,
      'sec': 120,
    });
    expect(fromStart?.since, 1700000100.0);

    final fromSince = PeerCurrentApp.fromJson(const {
      'app': '微信',
      'since': 1700000200,
      'sec': 60,
    });
    expect(fromSince?.since, 1700000200.0);
  });

  test('L1 源码护栏：看门狗校验后台定位权限并切主线程，422/401 清理凭据并取消看门狗', () {
    final peerLoc = File(
      'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/PeerLocNative.kt',
    ).readAsStringSync();
    final watchdog = File(
      'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/LocationWatchdog.kt',
    ).readAsStringSync();
    final app = File(
      'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/LoveSpaceApplication.kt',
    ).readAsStringSync();

    expect(peerLoc, contains('internal fun resumeFromWatchdog('));
    expect(peerLoc, contains('L1SecureStore.clearAll(ctx)'));
    expect(peerLoc, contains('LocationWatchdog.cancelWatchdog(ctx)'));
    expect(peerLoc, contains('if (code == 401)'));
    expect(watchdog, contains('withContext(Dispatchers.Main)'));
    expect(watchdog, contains('collector.resumeFromWatchdog(ctx)'));
    expect(app, contains('DeviceStateChannel.registerForFgsOnce(this)'));
  });
}
