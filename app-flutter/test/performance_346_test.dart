import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/api/route_health.dart';
import 'package:love_space/core/ui/motion_indexed_stack.dart';
import 'package:love_space/core/chat/local_video_poster.dart';
import 'package:love_space/core/sse/sse_client.dart';

void main() {
  testWidgets('首屏只挂载指定页，访问后保留输入状态', (tester) async {
    Widget app(int tab) => MaterialApp(
      home: Scaffold(
        body: MotionIndexedStack(
          index: tab,
          motion: false,
          lazy: true,
          children: const [Text('首页'), TextField(), Text('相册')],
        ),
      ),
    );
    await tester.pumpWidget(app(1));
    expect(find.text('首页', skipOffstage: false), findsNothing);
    expect(find.text('相册', skipOffstage: false), findsNothing);
    await tester.enterText(find.byType(TextField), '保留筛选');
    await tester.pumpWidget(app(2));
    expect(find.text('相册'), findsOneWidget);
    expect(find.byType(TextField, skipOffstage: false), findsOneWidget);
    await tester.pumpWidget(app(1));
    expect(find.text('保留筛选'), findsOneWidget);
  });


  test('自动选线不等慢线，先失败的探测不会抢占成功结果', () async {
    final slow = Completer<bool>();
    final winner = firstHealthyRoute({
      'slow': slow.future,
      'bad': Future.value(false),
      'fast': Future.value(true),
    });
    expect(await winner.timeout(const Duration(seconds: 1)), 'fast');
    slow.complete(true);
    expect(await firstHealthyRoute({'bad': Future.value(false)}), isNull);
    expect(await firstHealthyRoute({}), isNull);
  });

  test('手动线仍有优先权，失败时复用已成功的备线', () async {
    for (final ok in [true, false]) {
      final manual = Completer<bool>();
      final result = firstHealthyRoute({
        'fast': Future.value(true),
        'manual': manual.future,
      }, manual: 'manual');
      await Future<void>.delayed(Duration.zero);
      manual.complete(ok);
      expect(await result, ok ? 'manual' : 'fast');
    }
  });

  test('SSE 中文和表情跨字节分包保持完整', () async {
    const line = 'data: {"other":true,"text":"海边🌊"}\n\n';
    final bytes = utf8.encode(line);
    final source = Stream<List<int>>.fromIterable(bytes.map((b) => [b]));
    final decoded = await decodeSseBytes(source).join();
    expect(decoded, line);
    final event = parseSseChunk('', decoded).events.single;
    expect(event.other, isTrue);
    expect(event.raw, contains('海边🌊'));
  });

  testWidgets('后台启动不建流，短暂失焦不重连，真正暂停后恢复', (tester) async {
    final binding = tester.binding;
    final pending = Completer<Dio>();
    final container = ProviderContainer(overrides: [
      api.baseProvider.overrideWith((ref) async => 'https://test.local'),
      api.dioProvider.overrideWith((ref) => pending.future),
    ]);
    try {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      final client = container.read(sseProvider.notifier);
      client.startWithLifecycle(binding);
      expect(container.read(sseProvider).phase, SsePhase.idle);
      void resume() {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      resume();
      final first = container.read(sseProvider);
      expect(first.phase, SsePhase.connecting);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(container.read(sseProvider), same(first));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(container.read(sseProvider).phase, SsePhase.stopped);
      resume();
      expect(container.read(sseProvider).phase, SsePhase.connecting);
      client.stop();
      pending.complete(Dio());
      await tester.pump();
      expect(container.read(sseProvider).phase, SsePhase.stopped);
    } finally {
      container.dispose();
    }
  });

  test('封面缓存按字节和访问顺序淘汰，替换不重复计费', () {
    LocalVideoPosterCache.clear();
    addTearDown(LocalVideoPosterCache.clear);
    const half = LocalVideoPosterCache.maxBytes ~/ 2;
    LocalVideoPosterCache.put('a', Uint8List(half));
    LocalVideoPosterCache.put('b', Uint8List(half));
    LocalVideoPosterCache.put('b', Uint8List(half));
    expect(LocalVideoPosterCache.get('a'), isNotNull);
    LocalVideoPosterCache.put('c', Uint8List(1));
    expect(LocalVideoPosterCache.get('b'), isNull);
    expect(LocalVideoPosterCache.get('a'), isNotNull);
    LocalVideoPosterCache.put('huge', Uint8List(LocalVideoPosterCache.maxBytes + 1));
    expect(LocalVideoPosterCache.get('huge'), isNull);
    final slice = Uint8List.view(Uint8List(1024).buffer, 0, 5);
    LocalVideoPosterCache.put('small', slice);
    expect(LocalVideoPosterCache.get('small')!.buffer.lengthInBytes, 5);
  });
}
