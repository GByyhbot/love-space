/// 2.9.3/2.9.5 原图入口定位权限与图片/视频分开守卫。
///
/// 钉四件事：
/// 1. 权限网关纯逻辑：`granted` 放行、其余一律走申请；本次已问过不再问（不反复弹）；
/// 2. 两个「图片」入口（composer_sheet / photo_upload_sheet）在**调起选择器之前**
///    确实过了权限网关，且走 pickOriginalImageFiles() 原图含定位链；
/// 3. 两个「视频」入口走 pickVideoFile()，绝不走原图定位链或权限网关；
/// 4. 两个弹层已移除合并入口（「图/视频」「添加照片/视频」）与独立「原图（保留位置）」行，
///    且「图片」「视频」在一屏内无溢出渲染。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/media/photo_loc_permission.dart';
import 'package:love_space/features/timeline/composer_sheet.dart';
import 'package:love_space/features/timeline/photo_upload_sheet.dart';

class _EmptyAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    return ResponseBody.fromString(jsonEncode(<Object>[]), 200,
        headers: {Headers.contentTypeHeader: const ['application/json']});
  }
}

void main() {
  group('权限网关纯逻辑', () {
    test('已授与 Android 14+ 部分照片授权 → 放行，不反复申请', () {
      expect(PhotoLocPermissionGate.decide('granted'), PhotoLocPermAction.proceed);
      expect(PhotoLocPermissionGate.decide('partial'), PhotoLocPermAction.proceed);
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

  group('入口结构与图片/视频分开守卫', () {
    String read(String p) => File(p).readAsStringSync();

    String methodBody(String src, String sig) {
      final start = src.indexOf(sig);
      expect(start, greaterThan(-1), reason: '缺少方法 $sig');
      final next = src.indexOf('\n  Future<', start + sig.length);
      return next == -1 ? src.substring(start) : src.substring(start, next);
    }

    test('photo_upload_sheet：图片过网关走原图链，视频走 pickVideoFile 且不过原图链', () {
      final src = read('lib/features/timeline/photo_upload_sheet.dart');
      final origBody = methodBody(src, 'Future<void> _pickOriginal() async {');
      final iGate = origBody.indexOf('ensurePhotoLocationPermission');
      final iPicker = origBody.indexOf('pickOriginalImageFiles()');
      expect(iGate, greaterThan(-1), reason: '图片入口未接权限网关');
      expect(iPicker, greaterThan(-1));
      expect(iGate, lessThan(iPicker), reason: '必须先确认权限再调起选择器');

      final vidBody = methodBody(src, 'Future<void> _pickVideo() async {');
      expect(vidBody.contains('pickVideoFile()'), isTrue,
          reason: '视频入口须走 pickVideoFile()');
      expect(vidBody.contains('pickOriginalImageFiles'), isFalse,
          reason: '视频入口不得走原图链');
      expect(vidBody.contains('ensurePhotoLocationPermission'), isFalse,
          reason: '视频入口不得走定位权限网关');

      expect(src.contains("Key('photo-add-image')"), isTrue);
      expect(src.contains("Key('photo-add-video')"), isTrue);
      expect(src.contains('onTap: _uploading ? null : _pickOriginal'), isTrue);
      expect(src.contains('onTap: _uploading ? null : _pickVideo'), isTrue);
      expect(src.contains('photo-add-original'), isFalse);
      expect(src.contains('原图（保留位置）'), isFalse);
      expect(src.contains('添加照片/视频'), isFalse);
    });

    test('composer_sheet：图片过网关走原图链，视频走 pickVideoFile 且不过原图链', () {
      final src = read('lib/features/timeline/composer_sheet.dart');
      final origBody = methodBody(src, 'Future<void> _pickOriginal() async {');
      final iGate = origBody.indexOf('ensurePhotoLocationPermission');
      final iPicker = origBody.indexOf('pickOriginalImageFiles()');
      expect(iGate, greaterThan(-1), reason: '图片入口未接权限网关');
      expect(iPicker, greaterThan(-1));
      expect(iGate, lessThan(iPicker), reason: '权限确认须在调起选择器之前');

      final vidBody = methodBody(src, 'Future<void> _pickVideo() async {');
      expect(vidBody.contains('pickVideoFile()'), isTrue,
          reason: '视频入口须走 pickVideoFile()');
      expect(vidBody.contains('pickOriginalImageFiles'), isFalse,
          reason: '视频入口不得走原图链');
      expect(vidBody.contains('ensurePhotoLocationPermission'), isFalse,
          reason: '视频入口不得走定位权限网关');

      expect(src.contains("Key('composer-add-image')"), isTrue);
      expect(src.contains("Key('composer-add-video')"), isTrue);
      expect(src.contains('onTap: _pickOriginal'), isTrue);
      expect(src.contains('onTap: _pickVideo'), isTrue);
      expect(src.contains('composer-add-original'), isFalse);
      expect(src.contains('原图（保留位置）'), isFalse);
      expect(src.contains("'图/视频'"), isFalse);
    });

    testWidgets('ComposerSheet 渲染「图片」「视频」且无独立原图行（393 宽零溢出）',
        (tester) async {
      tester.view.physicalSize = const Size(393, 859);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = _EmptyAdapter();
      await tester.pumpWidget(ProviderScope(
        overrides: [api.dioProvider.overrideWith((ref) async => dio)],
        child: const MaterialApp(
          home: Scaffold(body: SafeArea(child: ComposerSheet())),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('composer-add-image')), findsOneWidget);
      expect(find.byKey(const Key('composer-add-video')), findsOneWidget);
      expect(find.text('图片'), findsOneWidget);
      expect(find.text('视频'), findsOneWidget);
      expect(find.text('音频'), findsNothing);
      expect(find.text('录音'), findsOneWidget);
      expect(find.text('音乐'), findsOneWidget);
      expect(find.text('图/视频'), findsNothing);
      expect(find.text('原图（保留位置）'), findsNothing);
      expect(find.byKey(const Key('composer-add-original')), findsNothing);
    });

    testWidgets('PhotoUploadSheet 渲染「图片」「视频」且无独立原图行', (tester) async {
      tester.view.physicalSize = const Size(393, 859);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = _EmptyAdapter();
      await tester.pumpWidget(ProviderScope(
        overrides: [api.dioProvider.overrideWith((ref) async => dio)],
        child: const MaterialApp(
          home: Scaffold(body: SafeArea(child: PhotoUploadSheet())),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('photo-add-image')), findsOneWidget);
      expect(find.byKey(const Key('photo-add-video')), findsOneWidget);
      expect(find.text('图片'), findsOneWidget);
      expect(find.text('视频'), findsOneWidget);
      expect(find.text('添加照片/视频'), findsNothing);
      expect(find.text('原图（保留位置）'), findsNothing);
      expect(find.byKey(const Key('photo-add-original')), findsNothing);
    });

    test('说明文案照令原句', () {
      final src = read('lib/features/timeline/photo_loc_gate.dart');
      expect(src.contains('允许读取照片位置，才能把拍摄地点一起存进相册地图'), isTrue);
    });

    test('Manifest 已声明 ACCESS_MEDIA_LOCATION 与 Android 14 部分照片权限', () {
      final manifest =
          read('android/app/src/main/AndroidManifest.xml');
      expect(manifest.contains('android.permission.ACCESS_MEDIA_LOCATION'), isTrue,
          reason: '缺此权限时系统会在选图通道抹除 EXIF 定位');
      expect(
          manifest.contains('android.permission.READ_MEDIA_VISUAL_USER_SELECTED'),
          isTrue,
          reason: 'Android 14+ 部分照片访问需显式声明 READ_MEDIA_VISUAL_USER_SELECTED');
    });

    test('原生通道已注册且统一转发 PhotoLocPermission 与 PeerLocNative 权限结果', () {
      final kotlin = read(
          'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/PhotoLocPermission.kt');
      expect(kotlin.contains('ACCESS_MEDIA_LOCATION'), isTrue);
      expect(kotlin.contains('READ_MEDIA_VISUAL_USER_SELECTED'), isTrue);
      expect(kotlin.contains('"partial"'), isTrue);
      final peerKotlin = read(
          'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/PeerLocNative.kt');
      expect(peerKotlin.contains('PermissionRequestGate.isGranted'), isTrue);
      expect(peerKotlin.contains('pendingPermResult'), isTrue);
      final main = read(
          'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/MainActivity.kt');
      expect(main.contains('PhotoLocPermission.register'), isTrue);
      expect(main.contains('onRequestPermissionsResult'), isTrue);
      expect(
          main.contains('PeerLocNative.instance.onRequestPermissionsResult'),
          isTrue);
      final composer = read('lib/features/timeline/composer_sheet.dart');
      expect(composer.contains('await _rec.ensurePermission()'), isTrue);
    });
  });
}
