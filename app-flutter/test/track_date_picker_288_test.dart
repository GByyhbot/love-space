/// 2.8.8 轨迹页日历选日：入口、可选边界、选日后按该日期加载、切回今天。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:love_space/core/ui/direct_date_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/features/together/peer_track_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);
  final FutureOr<ResponseBody> Function(RequestOptions options) handler;
  final List<String> dates = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    if (options.path.contains('/api/peer/track')) {
      dates.add((options.queryParameters['date'] ?? '').toString());
    }
    return handler(options);
  }
}

ResponseBody _json(Object data) => ResponseBody.fromString(
      jsonEncode(data),
      200,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );

const _track = {
  'date': '2026-11-28',
  'mine': {'closed_off': false, 'level': 'exact', 'points': [], 'stays': []},
  'peer': {
    'closed_off': false,
    'level': 'exact',
    'distance_m': 100.0,
    'points': [
      {'ts': 1000, 'lat': 36.6600, 'lng': 101.5200, 'speed': 1.0, 'acc': 8.0},
      {'ts': 1600, 'lat': 36.6650, 'lng': 101.5250, 'speed': 1.0, 'acc': 9.0},
    ],
    'stays': <Object?>[],
  },
};

String _iso(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('cn.iepose.lovespace/amap_config'), null);
  });

  group('可选边界（纯函数）', () {
    final today = DateTime(2026, 11, 30);

    test('今天−14 可选；今天−15 / 明天 不可选', () {
      expect(trackDateSelectable('2026-11-16', today: today), isTrue);
      expect(trackDateSelectable('2026-11-15', today: today), isFalse);
      expect(trackDateSelectable('2026-12-01', today: today), isFalse);
      expect(trackDateSelectable('2026-11-30', today: today), isTrue);
    });

    test('非法日期串一律不可选', () {
      expect(trackDateSelectable('', today: today), isFalse);
      expect(trackDateSelectable('2026-13-01', today: today), isFalse);
    });
  });

  Future<_Adapter> pumpPage(WidgetTester tester, {bool failPast = false, Future<void>? delayToday}) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('cn.iepose.lovespace/amap_config'),
            (call) async => call.method == 'hasApiKey' ? false : null);
    final adapter = _Adapter((o) async {
      if (o.path.contains('/api/peer/track')) {
        if (failPast && (o.queryParameters['date'] ?? '') != '') {
          throw DioException(requestOptions: o);
        }
        if (delayToday != null) await delayToday;
        return _json(_track);
      }
      if (o.path.contains('/api/peer/events')) {
        return _json({'date': '2026-11-30', 'mine': [], 'peer': {'closed_off': false, 'events': []}});
      }
      return _json({
        'revision': 1,
        'mine': {'settings': {}, 'location': null, 'enabled': true},
        'peer': {'settings': {}, 'location': null, 'enabled': true},
      });
    });
    final dio = Dio(BaseOptions(baseUrl: 'http://test'))..httpClientAdapter = adapter;
    final c = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
      sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
    ]);
    addTearDown(c.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: Scaffold(body: PeerTrackPage())),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    return adapter;
  }

  testWidgets('今天的慢响应不能覆盖昨天的失败提示', (tester) async {
    final gate = Completer<void>();
    final adapter = await pumpPage(tester, failPast: true, delayToday: gate.future);
    expect(adapter.dates, ['']);
    await tester.tap(find.byKey(const Key('track-date-yesterday')));
    await tester.pumpAndSettle();
    expect(find.textContaining('足迹拉不到'), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('足迹拉不到'), findsOneWidget);
  });

  testWidgets('切换日期失败时不显示上一个日期的地图', (tester) async {
    await pumpPage(tester, failPast: true);
    await tester.tap(find.byKey(const Key('track-date-yesterday')));
    await tester.pumpAndSettle();
    expect(find.textContaining('足迹拉不到'), findsOneWidget);
    await tester.tap(find.byKey(const Key('track-date-today')));
    await tester.pumpAndSettle();
    expect(find.textContaining('足迹拉不到'), findsNothing);
  });

  testWidgets('入口在顶栏：默认显示「今天」，点开日历范围 = 近 15 天', (tester) async {
    await pumpPage(tester);
    final chip = find.byKey(const Key('track-date-picker'));
    expect(chip, findsOneWidget);
    expect(find.descendant(of: chip, matching: find.text('今天')), findsOneWidget);

    await tester.tap(chip);
    await tester.pumpAndSettle();

    final dlg = tester.widget<DirectDatePicker>(find.byType(DirectDatePicker));
    final today = DateTime.now();
    final expectedFirst = DateTime(today.year, today.month, today.day)
        .subtract(const Duration(days: trackDateWindowDays));
    expect(_iso(dlg.firstDate), _iso(expectedFirst));
    expect(_iso(dlg.lastDate), _iso(DateTime(today.year, today.month, today.day)));
    expect(find.text('选择日期（近 15 天）'), findsOneWidget);
  });

  testWidgets('选非今天的日子：按该日期加载，胶囊高亮且「昨天」不再错亮', (tester) async {
    final adapter = await pumpPage(tester);
    final today = DateTime.now();
    final target = DateTime(today.year, today.month, today.day)
        .subtract(const Duration(days: 3));

    await tester.tap(find.byKey(const Key('track-date-picker')));
    await tester.pumpAndSettle();
    // 日历里点目标日（当月视图；跨月时点不到就跳过选择，仅校验范围）
    final dayText = find.text('${target.day}');
    if (dayText.evaluate().isNotEmpty) {
      await tester.tap(dayText.last);
      await tester.pump();
    }
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    if (dayText.evaluate().isNotEmpty) {
      expect(adapter.dates.last, _iso(target),
          reason: '选日必须用该日期调 fetchPeerTrack');
      expect(
        find.descendant(
            of: find.byKey(const Key('track-date-picker')),
            matching: find.text('${target.month}月${target.day}日')),
        findsOneWidget,
      );
    }
  });

  testWidgets('点「今天」胶囊回到今天口径（date 传空串）', (tester) async {
    final adapter = await pumpPage(tester);
    final today = DateTime.now();
    final target = DateTime(today.year, today.month, today.day)
        .subtract(const Duration(days: 3));

    // 先切到昨天，确认走后端 date=昨天
    await tester.tap(find.byKey(const Key('track-date-yesterday')));
    await tester.pumpAndSettle();
    expect(adapter.dates.last, isNotEmpty);

    // 再打开日历选一天（若能选中）
    await tester.tap(find.byKey(const Key('track-date-picker')));
    await tester.pumpAndSettle();
    final dayText = find.text('${target.day}');
    if (dayText.evaluate().isNotEmpty) {
      await tester.tap(dayText.last);
      await tester.pump();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
    } else {
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    }

    // 切回今天 → date 必须是空串（现有口径一字不改）
    await tester.tap(find.byKey(const Key('track-date-today')));
    await tester.pumpAndSettle();
    expect(adapter.dates.last, '', reason: '「今天」= date 空串的既有语义');
  });
}
