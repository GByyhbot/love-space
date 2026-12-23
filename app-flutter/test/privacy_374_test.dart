import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/config.dart';
import 'package:love_space/features/auth/auth_state.dart';

class _BrokenJar implements CookieJar {
  @override
  Future<void> deleteAll() async => throw StateError('fixture');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('清除旧文件，只从安全存储恢复，退出后旧线路也没有 Cookie', () async {
    final tmp = await Directory.systemTemp.createTemp('privacy374');
    addTearDown(() => tmp.delete(recursive: true));
    final old = await Directory('${tmp.path}/.cookies').create();
    await File('${old.path}/old').writeAsString('fixture');
    final jar = await api.createCookieJar(documents: tmp);
    expect(await old.exists(), isFalse);
    await api.storeSessionToken('fixture');
    final routes = AppConfig.effectiveRoutes;
    await api.ensureSessionCookie(jar, routes.first);
    for (final base in routes) {
      final cookies = await jar.loadForRequest(Uri.parse('$base/'));
      final session = cookies.singleWhere((c) => c.name == AppConfig.sessionCookieName);
      expect(session.value, 'fixture');
      expect(session.secure, Uri.parse(base).scheme == 'https');
    }
    expect(tmp.listSync(), isEmpty);
    final retired = Uri.parse('https://old.invalid/');
    await jar.saveFromResponse(retired, [Cookie('other', 'test')..path = '/']);
    await api.clearSessionEverywhere(jar);
    expect(await api.readSessionToken(), isNull);
    await api.ensureSessionCookie(jar, routes.last);
    expect(await jar.loadForRequest(retired), isEmpty);
    for (final base in routes) {
      expect(await jar.loadForRequest(Uri.parse('$base/')), isEmpty);
    }
  });

  test('Cookie 清理失败仍删除安全存储凭据', () async {
    await api.storeSessionToken('fixture');
    await expectLater(api.clearSessionEverywhere(_BrokenJar()), throwsStateError);
    expect(await api.readSessionToken(), isNull);
  });

  test('冷启动 me 返回 401 后清理所有线路', () async {
    final jar = CookieJar();
    await api.storeSessionToken('fixture');
    await api.seedSessionToAllRoutes(jar, 'fixture');
    final dio = api.buildDio(AppConfig.effectiveRoutes.first, jar);
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      handler.resolve(Response<dynamic>(
        requestOptions: options, statusCode: 401, data: {'detail': '请先登录'},
      ));
    }));
    final c = ProviderContainer(overrides: [
      api.cookieJarProvider.overrideWith((ref) async => jar),
      api.dioProvider.overrideWith((ref) async => dio),
    ]);
    addTearDown(c.dispose);
    expect(c.read(authProvider), AuthPhase.checking);
    for (var i = 0; i < 100 && await api.readSessionToken() != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(c.read(authProvider), AuthPhase.out);
    expect(await api.readSessionToken(), isNull);
    for (final base in AppConfig.effectiveRoutes) {
      expect(await jar.loadForRequest(Uri.parse('$base/')), isEmpty);
    }
  });
}
