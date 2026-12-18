library;

import 'package:love_space/core/peer/peer_policy.dart';
import 'package:love_space/core/peer/peer_report_api.dart';
import 'package:love_space/core/peer/peer_state_collector.dart';

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:love_space/core/peer/peer_expected_state.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.dir);
  final String dir;

  @override
  Future<String?> getApplicationDocumentsPath() async => dir;
}

const _native = MethodChannel('peer_loc/native');
const _storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

/// 通道 mock：status 固定「未运行」，toggle 计数并返回成功。
class _NativeMock {
  int toggleCalls = 0;
  bool? lastEnable;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_native, (call) async {
      switch (call.method) {
        case 'applyPolicy':
        case 'toggleState':
          return {'ok': true};
        case 'toggle':
          toggleCalls++;
          lastEnable = (call.arguments as Map)['enable'] as bool?;
          return {
            'ok': true,
            'reason': '',
            'detail': {'fine': 'granted', 'background': 'granted'},
          };
        case 'status':
          return {'running': false, 'received': 0, 'queue': 0, 'reported': 0};
        case 'exportFatal':
          return {'path': '', 'content': ''};
        case 'batteryIgnored':
          return true;
        case 'requestIgnoreBattery':
          return true;
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storage, (call) async {
      if (call.method == 'read') {
        final key = (call.arguments as Map)['key'] as String?;
        if (key == 'love_session_token') return 'tok123';
        if (key == 'last_route') return 'https://test.local';
      }
      return null;
    });
  }

  void remove() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_native, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storage, null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  final mock = _NativeMock();

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('peer-expected-280-');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    mock
      ..toggleCalls = 0
      ..lastEnable = null
      ..install();
  });

  tearDown(() {
    mock.remove();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('默认全开不能替代本机授权，即使旧期望为开也不恢复', () async {
    SharedPreferences.setMockInitialValues({kPeerExpectedKey: true});
    var fetched = false;
    await peerStateCollectionAutoStart(dio: () async {
      fetched = true;
      throw StateError('unexpected fetch');
    });
    expect(fetched, isFalse);
    expect(mock.toggleCalls, 0);
    expect(await hasPeerConsent(), isFalse);
  });

  test('确认后启用，撤回后即使重新启动也不采集', () async {
    SharedPreferences.setMockInitialValues({});
    final session = await peerSessionDigest();
    expect(session, isNotNull);
    expect(await activatePeerSharing(const PeerShareSettings(), session!), isTrue);
    expect(await hasPeerConsent(), isTrue);
    expect(mock.toggleCalls, 1);
    await revokePeerConsent();
    expect(await hasPeerConsent(), isFalse);
    expect(await readPeerExpectedOn(), isFalse);
    await peerStateCollectionAutoStart(dio: () async => throw StateError('unexpected'));
    expect(mock.toggleCalls, 1);
  });

  test('停用、暂停、旧低档均不符合恢复条件', () {
    const full = PeerShareSettings();
    expect(fullPeerSharing(full), isTrue);
    expect(fullPeerSharing(full.copyWith(events: false)), isFalse);
    for (final p in [
      const PeerPolicy(globalOff: true),
      const PeerPolicy(pausedUntil: 4102444800),
      const PeerPolicy(locLevel: LocLevel.street),
      const PeerPolicy(usageLevel: UsageLevel.screenOnly),
      const PeerPolicy(appLevel: AppLevel.top5),
      const PeerPolicy(netLevel: NetLevel.typeOnly),
    ]) {
      expect(fullPeerSharing(full.copyWith(policy: p)), isFalse);
    }
  });

  test('期望态落盘/读回（独立模块）', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    expect(await readPeerExpectedOn(), isFalse, reason: '缺省按关');
    await writePeerExpectedOn(true);
    expect(await readPeerExpectedOn(), isTrue);
    await writePeerExpectedOn(false);
    expect(await readPeerExpectedOn(), isFalse);
  });
}
