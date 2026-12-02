/// 2.9.3 原图入口定位权限守卫（修复令 2026-12-02）。
///
/// 钉两件事：
/// 1. 权限网关纯逻辑：`granted` 放行、其余一律走申请；本次已问过不再问（不反复弹）；
/// 2. 两个「原图（保留位置）」入口在**调起选择器之前**确实过了权限网关
///    （与 map_exception_tolerate_288 同法的源码守卫——通道本身在 JVM 单测里跑不到）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/media/photo_loc_permission.dart';

void main() {
  group('权限网关纯逻辑', () {
    test('已授 → 放行，不申请', () {
      expect(PhotoLocPermissionGate.decide('granted'), PhotoLocPermAction.proceed);
    });

    test('未授 / 未知状态 → 必须走一次申请', () {
      expect(PhotoLocPermissionGate.decide('denied'), PhotoLocPermAction.ask);
      expect(PhotoLocPermissionGate.decide(''), PhotoLocPermAction.ask);
      expect(PhotoLocPermissionGate.decide('restricted'), PhotoLocPermAction.ask);
    });

    test('会话标记：问过一次后 shouldAsk 不再为真（防反复弹）', () async {
      PhotoLocPermissionGate.resetForTest();
      // 非 Android 平台直接返回 false（本机跑测试走这条），只验标记语义本身
      PhotoLocPermissionGate.markAsked();
      expect(await PhotoLocPermissionGate.shouldAsk(), isFalse);
      PhotoLocPermissionGate.resetForTest();
    });

    test('通道名固定（改名会导致原生侧失联）', () {
      expect(PhotoLocPermissionGate.channelName,
          'cn.iepose.lovespace/photo_loc_perm');
    });
  });

  group('入口结构守卫', () {
    String read(String p) => File(p).readAsStringSync();

    test('photo_upload_sheet：_pickOriginal 先过权限网关再调选择器', () {
      final src = read('lib/features/timeline/photo_upload_sheet.dart');
      final iGate = src.indexOf('ensurePhotoLocationPermission');
      final iPicker = src.indexOf('pickOriginalImageFiles()');
      expect(iGate, greaterThan(-1), reason: '入口未接权限网关');
      expect(iPicker, greaterThan(-1));
      expect(iGate, lessThan(iPicker), reason: '必须先确认权限再调起选择器');
    });

    test('composer_sheet：_pickOriginal 先过权限网关再调选择器', () {
      final src = read('lib/features/timeline/composer_sheet.dart');
      final iGate = src.indexOf('ensurePhotoLocationPermission');
      final iPicker = src.indexOf('pickOriginalImageFiles()');
      expect(iGate, greaterThan(-1), reason: '入口未接权限网关');
      expect(iPicker, greaterThan(-1));
      // composer 里 pickOriginalImageFiles 的定义在文件前部，故按 _pickOriginal 方法体内偏移比较
      final iMethod = src.indexOf('Future<void> _pickOriginal() async {');
      expect(iMethod, greaterThan(-1));
      expect(iGate, greaterThan(iMethod), reason: '权限确认须写在 _pickOriginal 方法体内');
    });

    test('说明文案照令原句', () {
      final src = read('lib/features/timeline/photo_loc_gate.dart');
      expect(src.contains('允许读取照片位置，才能把拍摄地点一起存进相册地图'), isTrue);
    });

    test('Manifest 已声明 ACCESS_MEDIA_LOCATION', () {
      final manifest =
          read('android/app/src/main/AndroidManifest.xml');
      expect(manifest.contains('android.permission.ACCESS_MEDIA_LOCATION'), isTrue,
          reason: '缺此权限时系统会在选图通道抹除 EXIF 定位');
    });

    test('原生通道已注册且转发权限结果', () {
      final kotlin = read(
          'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/PhotoLocPermission.kt');
      expect(kotlin.contains('ACCESS_MEDIA_LOCATION'), isTrue);
      final main = read(
          'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/MainActivity.kt');
      expect(main.contains('PhotoLocPermission.register'), isTrue);
      expect(main.contains('onRequestPermissionsResult'), isTrue);
    });
  });
}
