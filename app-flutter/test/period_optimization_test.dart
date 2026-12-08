/// 生理期全面优化回归单测：
/// ① 超过 6 次周期时 predictionSampleCount 上限为 6 且 cycleSpread 只看近 6 次；
/// ② 有历史周期且今天刚点「今天来了」（length=1）时，平均经期不被拉低；
/// ③ 碎片合并后 dayInCycleActual / phaseCursorActual 锚定合并段起点且超期不截断；
/// ④ accuratePhaseSegments 无论长短周期，四段之和严格等于 cycle；
/// ⑤ 未来日期选中态提示「未来预测」并禁止误补录经期。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/features/chat/chat_toast.dart' show ChatToastHost;
import 'package:love_space/features/period/period_engine.dart';
import 'package:love_space/features/period/period_meta.dart';
import 'package:love_space/features/period/period_page.dart';
import 'package:love_space/features/personal/personal_controller.dart';

double _ts(String iso) =>
    DateTime.parse('${iso}T12:00:00+08:00').millisecondsSinceEpoch / 1000.0;

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this.records);
  final List<Map<String, dynamic>> records;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? requestStream,
      Future<void>? cancelFuture) async {
    if (o.method == 'GET' && o.uri.path == '/api/records') {
      return _json(records);
    }
    if (o.method == 'GET' && o.uri.path == '/api/me') {
      return _json({
        'user': {'id': 'u1', 'name': '我', 'username': 'u1'},
      });
    }
    return _json(<Object>[]);
  }
}

void main() {
  group('生理期计算引擎优化', () {
    test('超过 6 个周期时，predictionSampleCount 上限为 6 且 cycleSpread 只计近 6 次',
        () {
      // 9 段 → 8 个有效间隔：最早 2 次 22 天（与中位数 28 差 6 天，不被离群剔除），
      // 最近 6 次稳定 28 天。旧实现会把最早的 22 天算进 cycleSpread=6 且报近 8 次校准。
      final starts = <String>[
        '2026-01-01',
        '2026-01-23', // +22
        '2026-02-14', // +22
        '2026-03-14', // +28
        '2026-04-11', // +28
        '2026-05-09', // +28
        '2026-06-06', // +28
        '2026-07-04', // +28
        '2026-08-01', // +28
      ];
      final rows = <PeriodRow>[
        for (var i = 0; i < starts.length; i++)
          PeriodRow(
            id: 'p$i',
            author: 'u1',
            body: {'start': starts[i], 'length': 5},
            updated: _ts(starts[i]),
          ),
      ];
      final d = periodData(rows, today: '2026-08-15');
      expect(d.cycle, 28);
      expect(d.predictionSampleCount, 6);
      expect(d.cycleSpread, 0);
    });

    test('有历史周期时，今天刚点「今天来了」（length=1）不拉低平均经期', () {
      final rows = <PeriodRow>[
        PeriodRow(
          id: 'p1',
          author: 'u1',
          body: const {'start': '2026-08-01', 'length': 5},
          updated: _ts('2026-08-06'),
        ),
        PeriodRow(
          id: 'p2',
          author: 'u1',
          body: const {'start': '2026-08-29', 'length': 5},
          updated: _ts('2026-09-03'),
        ),
        PeriodRow(
          id: 'p3',
          author: 'u1',
          body: const {'start': '2026-09-26', 'length': 1},
          updated: _ts('2026-09-26'),
        ),
      ];
      final d = periodData(rows, today: '2026-09-26');
      expect(d.inWindow, isTrue);
      expect(d.dayOfPeriod, 1);
      expect(d.length, 5, reason: '刚新建的第 1 天尚未定稿，不应把历史平均经期 5 天拉低');
    });

    test('碎片合并后 dayInCycleActual 锚定合并段起点且超期不截断', () {
      final rows = <PeriodRow>[
        PeriodRow(
          id: 'f1',
          author: 'u1',
          body: const {'start': '2026-10-01', 'length': 2, 'cycle': 28},
          updated: _ts('2026-10-03'),
        ),
        PeriodRow(
          id: 'f2',
          author: 'u1',
          body: const {'start': '2026-10-03', 'length': 2, 'cycle': 28},
          updated: _ts('2026-10-05'),
        ),
      ];
      // 合并后 lastEp.start = 10-01，而 last.start = 10-03
      final dMid = periodData(rows, today: '2026-10-10');
      expect(dayInCycleActual(dMid), 10);
      expect(phaseCursorActual(dMid), greaterThan(30));

      // 超期第 32 天不截断在 28
      final dLate = periodData(rows, today: '2026-11-01');
      expect(dayInCycleActual(dLate), 32);
      expect(heroPercentActual(dLate), 100);
    });

    test('accuratePhaseSegments 无论常规还是短周期，总天数严格等于 cycle', () {
      for (final spec in [
        (cycle: 18, length: 5),
        (cycle: 21, length: 6),
        (cycle: 26, length: 4),
        (cycle: 28, length: 5),
        (cycle: 35, length: 7),
      ]) {
        final d = PeriodData(
          items: const [],
          episodes: const [],
          gaps: const [],
          cycle: spec.cycle,
          length: spec.length,
          last: null,
          lastEp: null,
          lastLen: spec.length,
          nextStart: null,
          todayN: dayNum('2026-11-01'),
          inWindow: false,
          dayOfPeriod: 0,
          untilNext: null,
          estimated: true,
        );
        final segs = accuratePhaseSegments(d);
        final sum = segs.fold<int>(0, (acc, s) => acc + s.days);
        expect(sum, spec.cycle,
            reason: 'cycle=${spec.cycle}, len=${spec.length} 四段总和必须等于 cycle');
        for (final s in segs) {
          expect(s.days, greaterThan(0));
        }
      }
    });
  });

  group('生理期界面与按钮优化', () {
    testWidgets('空态 Hero 卡自带「今天来了」快捷按钮；选中未来日期禁用误补录',
        (tester) async {
      final dio = Dio(BaseOptions(
        baseUrl: 'https://test.local',
        validateStatus: api.validateAppStatus,
      ))..httpClientAdapter = _StubAdapter([]);
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
        personalCurrentUserProvider.overrideWith((ref) => 'u1'),
      ]);
      addTearDown(container.dispose);

      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          routerConfig: GoRouter(
            initialLocation: '/period',
            routes: [
              GoRoute(path: '/period', builder: (_, _) => const PeriodPage()),
            ],
          ),
          builder: (context, child) => Stack(children: [
            child ?? const SizedBox.shrink(),
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(child: SafeArea(child: ChatToastHost())),
            ),
          ]),
        ),
      ));
      await tester.pumpAndSettle();

      // 空态 Hero 卡直接有「今天来了」快捷主按钮
      expect(find.byKey(const Key('period-hero-start')), findsOneWidget);

      // 翻到下个月并点选 1 号（必然是未来日期）
      await tester.tap(find.byTooltip('下个月'));
      await tester.pumpAndSettle();
      final nextMonthFirst = find.text('1').first;
      await tester.tap(nextMonthFirst);
      await tester.pumpAndSettle();

      expect(find.textContaining('未来预测'), findsOneWidget);
      expect(find.text('未来日期暂不支持记录经期'), findsOneWidget);
      expect(find.byKey(const Key('period-log-start')), findsNothing);
    });
  });
}
