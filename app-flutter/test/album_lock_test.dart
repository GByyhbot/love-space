// 加密相册单测与 Widget 回归守卫（共享加密 + 个人私密 + 系统生物识别）。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/album/album_data.dart';
import 'package:love_space/core/album/album_lock_service.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/api/offline_store.dart' show OfflineStore;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/features/album/album_page.dart';
import 'package:love_space/features/album/album_controller.dart';
import 'package:love_space/features/album/album_privacy_gate.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final ResponseBody Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {
        Headers.contentTypeHeader: const ['application/json']
      },
    );

class _FakeBiometric implements AlbumBiometricChannel {
  final BiometricAvailability availability = const BiometricAvailability(
    available: true,
    hasFingerprint: true,
    hasFace: true,
    label: '指纹或人脸',
  );
  BiometricAuthResult nextResult = const BiometricAuthResult(ok: true, code: 'ok');
  int authCalls = 0;
  Completer<BiometricAuthResult>? pending;

  @override
  Future<BiometricAvailability> checkAvailability() async => availability;

  @override
  Future<BiometricAuthResult> authenticate({
    required String title,
    String subtitle = '',
    String negativeButtonText = '使用相册密码',
  }) async {
    authCalls++;
    if (pending != null) return pending!.future;
    return nextResult;
  }
}

void main() {
  setUp(() {
    api.offlineStore.owner = 'u1';
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() => api.offlineStore.owner = null);

  testWidgets('旧设备开关不授予权限，必须先验证密码，再绑定本机和账号', (tester) async {
    SharedPreferences.setMockInitialValues({'album_lock_bio_personal': true});
    final bio = _FakeBiometric();
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
      ..httpClientAdapter = _FakeAdapter((o) => _json({
        'personal_configured': true, 'shared_configured': true, 'ok': true,
      }));
    final c = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
      albumBiometricChannelProvider.overrideWithValue(bio),
    ]);
    addTearDown(c.dispose);
    const mode = AlbumLockMode.personal;
    final lock = c.read(albumLockProvider.notifier);
    await tester.runAsync(() async {
      await lock.refreshStatus();
      expect((await lock.authenticateBiometric(mode)).ok, isFalse);
      expect(await lock.setBiometricEnabled(mode, true), isFalse);
      expect(bio.authCalls, 0);
      expect(await lock.verifyPassword(mode, 'fixture'), isNull);
      expect(await lock.setBiometricEnabled(mode, true), isTrue);
      lock.lockAll();
      expect((await lock.authenticateBiometric(mode)).ok, isTrue);
      expect((await lock.authenticateBiometric(AlbumLockMode.shared)).ok, isFalse);
      api.offlineStore.owner = 'u2';
      c.invalidate(api.sessionScopeProvider);
      final other = c.read(albumLockProvider.notifier);
      await other.refreshStatus();
      expect((await other.authenticateBiometric(mode)).ok, isFalse);
      expect(c.read(albumLockProvider).unlockedScopes, isEmpty);
      expect(bio.authCalls, 2);
    });
  });

  testWidgets('缺失成功标志或作用域不匹配时不解锁', (tester) async {
    for (final data in [
      {'ok': false, 'personal_configured': true},
      {'ok': true, 'shared_configured': true},
      {'personal_configured': true},
    ]) {
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = _FakeAdapter((o) => _json(data));
      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
      ]);
      addTearDown(c.dispose);
      final lock = c.read(albumLockProvider.notifier);
      final result = lock.setPassword(AlbumLockMode.personal, password: 'fixture');
      await tester.pumpAndSettle();
      expect(await result, isNotNull);
      expect(c.read(albumLockProvider).unlockedScopes, isEmpty);
    }
  });

  testWidgets('应用隐藏后迟到的生物识别回调不能重新解锁', (tester) async {
    SharedPreferences.setMockInitialValues({
      'album_lock_bio_shared_${OfflineStore.hash('u1')}': true,
    });
    final bio = _FakeBiometric()..pending = Completer<BiometricAuthResult>();
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
      ..httpClientAdapter = _FakeAdapter((_) => _json({'shared_configured': true}));
    final scope = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
      albumBiometricChannelProvider.overrideWithValue(bio),
    ]);
    addTearDown(scope.dispose);
    final lock = scope.read(albumLockProvider.notifier);
    final refresh = lock.refreshStatus();
    await tester.pumpAndSettle();
    await refresh;
    final attempt = lock.authenticateBiometric(AlbumLockMode.shared);
    expect(bio.authCalls, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    bio.pending!.complete(const BiometricAuthResult(ok: true));
    expect((await attempt).ok, isFalse);
    expect(scope.read(albumLockProvider).unlockedScopes, isEmpty);
  });

  testWidgets('隐藏后清空私密网格和二级预览，短暂 inactive 不撤销验证', (tester) async {
    final adapter = _FakeAdapter((o) {
      if (o.uri.path == '/api/album-lock/verify') return _json({'ok': true});
      if (o.queryParameters['kind'] == 'album') {
        return _json([{
          'id': 'secret', 'kind': 'album', 'author': 'u1',
          'body': {'title': '秘密', 'lock_mode': 'personal'},
        }]);
      }
      if (o.uri.path == '/api/photos' && o.queryParameters['album'] == 'secret') {
        return _json([{'id': 'p1', 'mime': 'image/jpeg'}]);
      }
      return _json([]);
    });
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))..httpClientAdapter = adapter;
    final scope = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
      albumBiometricChannelProvider.overrideWithValue(_FakeBiometric()),
    ]);
    addTearDown(scope.dispose);
    final ctrl = scope.read(albumControllerProvider.notifier);
    final verify = scope.read(albumLockProvider.notifier)
        .verifyPassword(AlbumLockMode.personal, 'fixture');
    await tester.pumpAndSettle();
    expect(await verify, isNull);
    final selection = ctrl.selectAlbum('secret');
    await tester.pumpAndSettle();
    await selection;
    expect(scope.read(albumControllerProvider).photos, hasLength(1));
    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope,
      child: const MaterialApp(home: AlbumPrivacyGate(
        albumId: 'secret', child: Text('私密原图'),
      )),
    ));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.text('私密原图'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    expect(scope.read(albumControllerProvider).photos, isEmpty);
    expect(scope.read(albumControllerProvider).selectedAlbum, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('私密原图'), findsNothing);
    expect(find.textContaining('相册已锁定'), findsOneWidget);
  });

  group('① 数据层：加密相册模型与视频隐藏过滤', () {
    test('AlbumInfo.fromRecord 正确解析 lock_mode', () {
      final normal = AlbumInfo.fromRecord({
        'id': 'a1',
        'author': 'u1',
        'body': {'title': '日常'},
      });
      final shared = AlbumInfo.fromRecord({
        'id': 'a2',
        'author': 'u1',
        'body': {'title': '共享秘密', 'lock_mode': 'shared'},
      });
      final personal = AlbumInfo.fromRecord({
        'id': 'a3',
        'author': 'u1',
        'body': {'title': '我的私密', 'lock_mode': 'personal'},
      });
      expect(normal.lockMode, AlbumLockMode.none);
      expect(normal.isLocked, isFalse);
      expect(shared.lockMode, AlbumLockMode.shared);
      expect(shared.isSharedLocked, isTrue);
      expect(personal.lockMode, AlbumLockMode.personal);
      expect(personal.isPersonal, isTrue);
    });

    test('videosForAlbum 在全部照片模式下隐藏加密相册视频', () {
      const vids = [
        PhotoItem(id: 'v1', mime: 'video/mp4', album: 'a_normal'),
        PhotoItem(id: 'v2', mime: 'video/mp4', album: 'a_locked'),
      ];
      final visible = videosForAlbum(vids, '', hiddenAlbums: const {'a_locked'});
      expect(visible.map((e) => e.id).toList(), ['v1']);
      final inLocked =
          videosForAlbum(vids, 'a_locked', hiddenAlbums: const {'a_locked'});
      expect(inLocked.map((e) => e.id).toList(), ['v2']);
    });
  });

  group('② 相册页交互：密码解锁 + 系统指纹/人脸解锁 + 新建加密相册', () {
    testWidgets('点击已加密相册弹出密码解锁层，输入正确密码后解锁并展示已解锁横幅',
        (tester) async {
      final bio = _FakeBiometric();
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == '/api/album-lock/status') {
          return _json(
              {'shared_configured': true, 'personal_configured': false});
        }
        if (o.uri.path == '/api/album-lock/verify') {
          final pwd = (o.data as Map)['password'];
          return _json(
              pwd == '1234' ? {'ok': true} : {'ok': false, 'detail': '密码不正确'});
        }
        if (o.uri.path == '/api/records' &&
            o.queryParameters['kind'] == 'album') {
          return _json([
            {
              'id': 'a_shared',
              'kind': 'album',
              'author': 'u1',
              'body': {
                'title': '共享秘密',
                'media': <Object>['m1'],
                'lock_mode': 'shared',
              },
              'created': 1.0,
              'updated': 1.0,
              'media': <Object>[],
            }
          ]);
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
        albumBiometricChannelProvider.overrideWithValue(bio),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage(active: true)),
      ));
      await tester.pumpAndSettle();

      // 加密相册显示锁徽标
      expect(find.byKey(const Key('album-lock-badge-a_shared')), findsOneWidget);

      // 点进共享加密相册 → 未开启生物识别时只显示密码验证
      await tester.tap(find.text('共享秘密'));
      await tester.pumpAndSettle();
      expect(find.text('解锁「共享秘密」'), findsOneWidget);
      expect(find.byKey(const Key('album-lock-bio-btn')), findsNothing);

      // 输入正确密码并点「解锁」
      await tester.enterText(
          find.byKey(const Key('album-lock-unlock-input')), '1234');
      await tester.tap(find.text('解锁'));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(
        adapter.requests.any((r) => r.uri.path == '/api/album-lock/verify'),
        isTrue,
        reason: '应触发 /api/album-lock/verify 请求，实际请求：${adapter.requests.map((r) => r.uri.path).toList()}',
      );
      expect(
          container.read(albumLockProvider).isUnlocked(AlbumLockMode.shared),
          isTrue,
          reason: '验证通过后应标记 shared 已解锁');
      // 解锁成功：展示已解锁横幅，支持一键上锁
      expect(find.byKey(const Key('album-unlocked-banner')), findsOneWidget);

      await tester.tap(find.text('上锁'));
      await tester.pumpAndSettle();
      expect(
          container.read(albumLockProvider).isUnlocked(AlbumLockMode.shared),
          isFalse);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('本机已开启指纹/人脸时，点加密相册直接调起系统生物识别并解锁',
        (tester) async {
      SharedPreferences.setMockInitialValues({
        'album_lock_bio_personal_${OfflineStore.hash('u1')}': true,
      });
      final bio = _FakeBiometric();
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == '/api/album-lock/status') {
          return _json(
              {'shared_configured': false, 'personal_configured': true});
        }
        if (o.uri.path == '/api/records' &&
            o.queryParameters['kind'] == 'album') {
          return _json([
            {
              'id': 'a_personal',
              'kind': 'album',
              'author': 'u1',
              'body': {
                'title': '个人小黑屋',
                'media': <Object>[],
                'lock_mode': 'personal',
              },
              'created': 1.0,
              'updated': 1.0,
              'media': <Object>[],
            }
          ]);
        }
        return _json([]);
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => ''),
        mediaCookieHeadersProvider
            .overrideWith((ref) async => const <String, String>{}),
        albumBiometricChannelProvider.overrideWithValue(bio),
      ]);
      addTearDown(container.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AlbumPage(active: true)),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('个人小黑屋'));
      await tester.pumpAndSettle();

      expect(bio.authCalls, 1);
      expect(
          container.read(albumLockProvider).isUnlocked(AlbumLockMode.personal),
          isTrue);
      expect(find.byKey(const Key('album-unlocked-banner')), findsOneWidget);
    });
  });
}
