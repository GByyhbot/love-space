library;

import 'package:love_space/core/peer/peer_locator.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// path_provider 官方 override（test binding 下 Pigeon 通道无 mock 会永挂）。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

// PeerLocNative 原生通道 mock（fix4 契约面：toggle/status/exportFatal）
Future<void> mockNative(
  Future<Object?>? Function(MethodCall call) handler, {
  bool withCredentials = false,
}) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('peer_loc/native'),
          (call) async => handler(call));
  // secure_storage（凭据正本）：withCredentials=true 返回 token/route
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
    if (withCredentials && call.method == 'read') {
      final key = (call.arguments as Map)['key'] as String?;
      if (key == 'love_session_token') return 'tok123';
      if (key == 'last_route') return 'https://test.local';
    }
    return null;
  });
  // path_provider（卡片无持久化依赖，仅平台初始化兜底）
  PathProviderPlatform.instance = _FakePathProvider('/tmp/peer-verify-test');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('缺后台权限时保留原生细分原因', () async {
    await mockNative((call) async {
      switch (call.method) {
        case 'toggle':
          return {
            'ok': false,
            'reason': '定位权限已授「使用期间」，还需要「始终允许」：'
                '系统设置 → 应用 → 恋爱空间 → 位置 → 选择「始终允许」后重试',
            'detail': {'fine': 'granted', 'background': 'denied'},
          };
        case 'status':
          return {'running': false, 'received': 0, 'queue': 0, 'reported': 0};
        case 'exportFatal':
          return {'path': '', 'content': ''};
      }
      return null;
    }, withCredentials: true);

    final result = await peerVerifyToggle(true);
    expect(result.ok, isFalse);
    expect(result.reason, contains('始终允许'));
  });

  test('凭据为空时不开始采集', () async {
    var nativeToggleCalled = false;
    await mockNative((call) async {
      if (call.method == 'toggle') nativeToggleCalled = true;
      return {'ok': true, 'reason': '', 'detail': {}};
    });

    final result = await peerVerifyToggle(true);
    expect(result.ok, isFalse);
    expect(result.reason, contains('未登录'));
    expect(nativeToggleCalled, isFalse);
  });
}
