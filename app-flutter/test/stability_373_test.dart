import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/features/notify/notify_api.dart';
import 'package:love_space/features/notify/notify_models.dart';
import 'package:love_space/features/notify/notices_page.dart';
import 'package:love_space/features/period/period_controller.dart';
import 'package:love_space/features/personal/personal_controller.dart';
import 'package:love_space/features/settings/settings_widgets.dart';
import 'package:love_space/features/together/together_controller.dart';

void main() {
  late Dio dio;
  late List<RequestOptions> requests;
  late Completer<void> started;
  late Completer<void> gate;
  late ProviderContainer container;

  setUp(() {
    requests = [];
    started = Completer<void>();
    gate = Completer<void>();
    dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) async {
      requests.add(options);
      if (!started.isCompleted) started.complete();
      await gate.future;
      handler.resolve(Response(
        requestOptions: options,
        statusCode: 200,
        data: options.method == 'GET' ? [] : {'ok': true},
      ));
    }));
    container = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
      personalCurrentUserProvider.overrideWith((ref) => 'a'),
    ]);
  });

  tearDown(() {
    if (!gate.isCompleted) gate.complete();
    container.dispose();
    dio.close(force: true);
  });

  test('没有关联记录的系统提醒只能按通知编号已读', () async {
    gate.complete();
    final service = NotifyApi(dio);
    final item = NoticeItem.fromJson({'id': 'n1', 'event': 'period'});
    expect(await service.markOneRead(item), isNull);
    expect(requests.single.path, '/api/notices/n1/read');
    expect(await service.markOneRead(NoticeItem.fromJson({'event': 'period'})), isNotNull);
    expect(await service.markOneRead(NoticeItem.fromJson({'id': 'n2', 'event': 'chat'})), isNotNull);
    expect(await service.markNoticesRead(recordId: ''), isNotNull);
    expect(await service.markNoticesRead(event: ' '), isNotNull);
    expect(requests, hasLength(1));
  });

  test('经期批量删除第一笔在途时换号，不继续删除剩余记录', () async {
    final controller = container.read(periodControllerProvider.notifier);
    final result = controller.deleteEpisode(['first', 'second']);
    await started.future;
    container.invalidate(api.sessionScopeProvider);
    container.read(periodControllerProvider);
    gate.complete();
    expect(await result, isNotNull);
    expect(requests.single.path, '/api/records/first');
  });

  test('共同打卡在途时换号，不能触发成功动效或新会话刷新', () async {
    final controller = container.read(togetherControllerProvider.notifier);
    var accepted = false;
    final result = controller.checkHabit('h1', onAccepted: () => accepted = true);
    await started.future;
    container.invalidate(api.sessionScopeProvider);
    container.read(togetherControllerProvider);
    gate.complete();
    expect(await result, isNotNull);
    expect(accepted, isFalse);
    expect(requests, hasLength(1));
  });

  test('个人心愿提交等待网络客户端时换号，不发送旧内容', () async {
    final client = Completer<Dio>();
    final other = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) => client.future),
      personalCurrentUserProvider.overrideWith((ref) => 'a'),
    ]);
    addTearDown(other.dispose);
    final controller = other.read(personalControllerProvider.notifier);
    final result = controller.addPersonalWish('标题', '内容', 'sample-test');
    other.invalidate(api.sessionScopeProvider);
    gate.complete();
    client.complete(dio);
    expect(await result, isNotNull);
    expect(requests, isEmpty);
  });

  testWidgets('通知页退出后列表迟到，不再通过已销毁的 ref 刷新角标', (tester) async {
    // 在 widget 测试的虚拟时钟内创建依赖与请求闸门。
    gate.complete();
    gate = Completer<void>();
    started = Completer<void>();
    await tester.pumpWidget(ProviderScope(
      overrides: [api.dioProvider.overrideWith((ref) async => dio)],
      child: const MaterialApp(home: NoticesPage()),
    ));
    for (var i = 0; i < 10 && !started.isCompleted; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(started.isCompleted, isTrue);
    expect(requests.single.path, '/api/notices');
    await tester.pumpWidget(const SizedBox.shrink());
    gate.complete();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(requests, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧表单回调不能关闭上层弹窗，退场后不再刷新已销毁的控件', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    late VoidCallback finish;
    late StateSetter repaint;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      home: const Scaffold(body: Text('底页')),
    ));
    final result = showFormSheet(
      tester.element(find.text('底页')),
      title: '表单',
      saveLabel: '保存',
      builder: (_) => const Text('输入内容'),
      onSave: (close, update) {
        finish = close;
        repaint = update;
      },
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    unawaited(showDialog<void>(
      context: navigator.currentState!.overlay!.context,
      builder: (_) => const AlertDialog(title: Text('上层确认')),
    ));
    await tester.pumpAndSettle();
    finish();
    await tester.pumpAndSettle();
    expect(find.text('上层确认'), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    finish();
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    repaint(() => fail('不应执行迟到的更新'));
    finish();
    expect(find.text('底页'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
