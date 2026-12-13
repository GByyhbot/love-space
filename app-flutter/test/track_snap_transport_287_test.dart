import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:love_space/core/ui/motion_indexed_stack.dart';
import 'package:love_space/core/peer/peer_report_data.dart'
    show haversineMeters;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/peer/peer_track_data.dart';
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/together/amap_track_map.dart';
import 'package:love_space/features/together/peer_report_page.dart';
import 'package:love_space/features/together/peer_track_page.dart';
import 'package:love_space/features/chat/chat_toast.dart'
    show
        ChatToastController,
        ChatToastMessage,
        ChatToastTone,
        chatToastProvider;
import 'package:love_space/features/personal/personal_controller.dart'
    show personalCurrentUserProvider;
import 'package:shared_preferences/shared_preferences.dart';

class _NoTimerToast extends ChatToastController {
  @override
  void show(String text, {ChatToastTone tone = ChatToastTone.info}) {
    state = ChatToastMessage(id: 1, text: text, tone: tone);
  }
}

class _FakeAuth extends AuthNotifier {
  @override
  AuthPhase build() {
    me = MeData(
      user: const SpaceUser(id: 'me', name: '我', username: 'me'),
      users: const [
        SpaceUser(id: 'me', name: '我', username: 'me'),
        SpaceUser(id: 'ta', name: 'TA', username: 'ta'),
      ],
      spaceName: '我们',
      spaceRaw: <String, dynamic>{},
      spaceSince: '2024-01-01',
    );
    return AuthPhase.authed;
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);
  final ResponseBody Function(RequestOptions options) handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return handler(options);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
  jsonEncode(data),
  status,
  headers: {
    Headers.contentTypeHeader: const ['application/json'],
  },
);

Map<String, dynamic> _trackWithTransport() => {
  'date': '2026-11-28',
  'mine': {'closed_off': false, 'level': 'exact', 'points': [], 'stays': []},
  'peer': {
    'closed_off': false,
    'level': 'exact',
    'distance_m': 11027.0,
    'display_distance_m': 11272.0,
    'snapped': true,
    'points': [
      {'ts': 1000, 'lat': 36.6600, 'lng': 101.5200, 'speed': 1.5},
      {'ts': 1060, 'lat': 36.6630, 'lng': 101.5220, 'speed': 1.5},
      {'ts': 1100, 'lat': 36.6900, 'lng': 101.5600, 'speed': 12.0},
    ],
    'display_points': [
      {'ts': 1000, 'lat': 36.6600, 'lng': 101.5200, 'speed': 1.5},
      {'ts': 1060, 'lat': 36.6630, 'lng': 101.5220, 'speed': 1.5},
      {'ts': 1080, 'lat': 36.6750, 'lng': 101.5400, 'speed': 11.0},
      {'ts': 1100, 'lat': 36.6900, 'lng': 101.5600, 'speed': 12.0},
    ],
    'stays': [
      {
        'lat': 36.6600,
        'lng': 101.5200,
        'arrived_at': 900,
        'left_at': 1000,
        'duration_sec': 100,
        'place_name': '家',
      },
    ],
    'transport_segments': [
      {
        'transport': 'walk',
        'start_ts': 1000,
        'end_ts': 1060,
        'distance_m': 420.0,
        'raw_distance_m': 420.0,
        'snapped': false,
        'point_start_idx': 0,
        'point_end_idx': 1,
      },
      {
        'transport': 'car',
        'start_ts': 1060,
        'end_ts': 1100,
        'distance_m': 10852.0,
        'raw_distance_m': 10607.0,
        'snapped': true,
        'point_start_idx': 1,
        'point_end_idx': 3,
      },
    ],
    'transport_summary': {'walk_m': 420.0, 'bike_m': 0.0, 'car_m': 10852.0},
  },
};

Map<String, dynamic> _trackLegacy() => {
  'date': '2026-11-28',
  'mine': {'closed_off': false, 'level': 'exact', 'points': [], 'stays': []},
  'peer': {
    'closed_off': false,
    'level': 'exact',
    'distance_m': 820.0,
    'points': [
      {'ts': 1000, 'lat': 36.6600, 'lng': 101.5200, 'speed': 1.2},
      {'ts': 1060, 'lat': 36.6650, 'lng': 101.5250, 'speed': 1.6},
      {'ts': 1120, 'lat': 36.6690, 'lng': 101.5290, 'speed': 1.1},
    ],
    'stays': [],
  },
};

Map<String, dynamic> _statusJson() => {
  'revision': 9,
  'mine': {
    'settings': {'events': true},
    'location': {'user': 'me', 'lat': 36.66, 'lng': 101.52, 'acc': 10.0},
    'enabled': true,
  },
  'peer': {
    'settings': {'events': true},
    'location': {'user': 'ta', 'lat': 36.66, 'lng': 101.52, 'acc': 10.0},
    'enabled': true,
    'closed_off': false,
  },
};

Map<String, dynamic> _usageJson() => {
  'date': '2026-11-28',
  'mine': {'screen_sec': 0, 'unlocks': 0},
  'peer': {'screen_sec': 1200, 'unlocks': 5, 'closed_off': false},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    AmapTrackMapWidget.resetKeyCacheForTest();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('cn.iepose.lovespace/amap_config'),
      null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('peer_loc/native'),
      null,
    );
  });

  group('道路吸附 + 交通方式分档前端表现', () {
    test('同一密集日的 479 点只留起终点和既有停留标记', () {
      final points = [
        for (var i = 0; i < 479; i++)
          PeerTrackPoint(
            ts: 60.0 * i,
            lat: 31,
            lng: 121 + i * 0.001,
            speed: 1.5,
          ),
      ];
      const stay = PeerTrackStay(lat: 31, lng: 121.024, arrivedAt: 1440);
      final side = PeerTrackSide(
        level: 'exact',
        points: points,
        stays: const [stay],
      );
      expect(
        clusterFootprintPoints(side.footprintPoints, side.stays),
        hasLength(479),
      );
      final markers = trackMapMarkers(side).toList();
      expect(markers.map((marker) => marker.label), ['起点', '终点']);
      expect(markers.first.point, same(points.first));
      expect(markers.last.point, same(points.last));
      expect(trackPolylineSpans(side), hasLength(1));
      expect(side.stays.single, same(stay));
    });

    test('移动采样抖动及档位交界的迟到点仍在同一段', () {
      final points = [
        for (final (ts, speed) in [
          (0, 3),
          (30, 3),
          (90, 3),
          (180, 3),
          (280, 1),
          (310, 3),
        ])
          PeerTrackPoint(
            ts: ts.toDouble(),
            lat: 31,
            lng: 121 + ts / 100000,
            speed: speed.toDouble(),
          ),
      ];
      final side = PeerTrackSide(level: 'exact', points: points);
      final display = trackPresentation(side);
      expect(display.runs.single, points);
      expect(display.singles, isEmpty);
    });

    test('慢速与缺失速度的间隔在 150 秒处保留，151 秒断开', () {
      final points = [
        for (final (ts, speed) in [
          (0, 1.0),
          (150, null),
          (301, 1.0),
          (331, 1.0),
        ])
          PeerTrackPoint(
            ts: ts.toDouble(),
            lat: 31,
            lng: 121 + ts / 100000,
            speed: speed,
          ),
      ];
      final side = PeerTrackSide(level: 'exact', points: points);
      expect(trackPresentation(side).runs, [points.take(2), points.skip(2)]);
    });

    test('移动缺口按原始样本断开，吸附添点无法掩盖缺口', () {
      PeerTrackPoint point(double ts, {double speed = 3}) =>
          PeerTrackPoint(ts: ts, lat: 31, lng: 121 + ts / 100000, speed: speed);
      final raw = [
        point(0),
        point(45),
        point(135),
        point(315),
        point(345),
        point(436),
      ];
      final side = PeerTrackSide(
        level: 'exact',
        points: raw,
        trackRuns: [
          [...raw.take(3), point(195), point(255), ...raw.skip(3)],
        ],
      );
      final display = trackPresentation(side);
      expect(display.runs.map((run) => run.map((p) => p.ts)), [
        [0, 45, 135],
        [315, 345],
      ]);
      expect(display.singles.map((point) => point.ts), [436]);
      expect(trackMapMarkers(side).map((m) => m.label), [
        '起点',
        '终点',
        '起点',
        '终点',
        '定位点',
      ]);
      expect(trackPolylineSpans(side).map((line) => line.points.length), [
        3,
        2,
      ]);
      expect(side.continuousRuns.single, hasLength(8));
    });

    test('同一停留簇的近零速端点允许心跳间隔，出簇或过窗断开', () {
      const stay = PeerTrackStay(lat: 31, lng: 121, arrivedAt: 0, leftAt: 2000);
      final points = [
        for (final ts in [0.0, 300.0, 1200.0, 2101.0])
          PeerTrackPoint(ts: ts, lat: 31, lng: 121, speed: 0.5),
      ];
      final side = PeerTrackSide(
        level: 'exact',
        points: points,
        stays: const [stay],
        trackRuns: [points],
      );
      expect(trackPresentation(side).runs.single.map((p) => p.ts), [
        0,
        300,
        1200,
      ]);
      expect(trackPresentation(side).singles.single.ts, 2101);
      const away = PeerTrackPoint(ts: 300, lat: 31.01, lng: 121, speed: 0);
      final outside = PeerTrackSide(
        level: 'exact',
        points: [points.first, away],
        stays: const [stay],
      );
      expect(trackPresentation(outside).runs, isEmpty);
      expect(trackPresentation(outside).singles, hasLength(2));
    });

    test('圆角保持每段的端点，曲线离原折线小于 10 米', () {
      const start = PeerTrackPoint(ts: 1, lat: 31, lng: 121);
      const corner = PeerTrackPoint(ts: 2, lat: 31, lng: 121.01);
      const end = PeerTrackPoint(ts: 3, lat: 31.01, lng: 121.01);
      final side = PeerTrackSide(level: 'exact', points: [start, corner, end]);
      final curve = trackPolylineSpans(side).single.points;
      expect(curve.first, same(start));
      expect(curve.last, same(end));
      expect(curve, hasLength(11));
      for (final p in curve.skip(1).take(9)) {
        expect(
          haversineMeters(p.lat, p.lng, corner.lat, corner.lng),
          lessThanOrEqualTo(10.01),
        );
      }
    });

    test('混合历史响应按触发点与长缺口断线，里程仅累计连续段', () {
      Map<String, Object> point(int ts, double lng, [String trigger = '']) => {
        'ts': ts,
        'lat': 31.0,
        'lng': lng,
        'trigger': trigger,
      };

      final raw = [
        point(100, 121.0),
        point(160, 121.001),
        point(200, 122.0, 'timer'),
        point(260, 123.0),
        point(320, 123.001),
        point(2121, 124.0),
        point(2180, 124.001),
      ];
      final payload = {
        'points': raw,
        'display_points': raw,
        'display_distance_m': 1e6,
      };
      final old = PeerTrackSide.fromJson(payload);
      expect(old.continuousRuns.map((run) => run.first.ts), [100, 260, 2121]);
      expect(old.footprintPoints.single.trigger, 'timer');
      expect(old.continuousDistanceM, lessThan(400));
      expect(trackPolylineSpans(old), hasLength(3));

      final explicit = PeerTrackSide.fromJson({
        ...payload,
        'display_points': raw.where((p) => p['trigger'] == '').toList(),
        'display_distance_m': 285,
        'track_runs': [
          for (final start in [0, 2, 4]) {'start_idx': start, 'point_count': 2},
        ],
      });
      expect(explicit.continuousRuns.map((run) => run.first.ts), [
        100,
        260,
        2121,
      ]);
      expect(explicit.continuousDistanceM, 285);
      final sparse = PeerTrackSide.fromJson({
        'points': [raw[2]],
        'display_points': [],
        'track_runs': [],
      });
      expect(sparse.footprintPoints.single.trigger, 'timer');
      expect(sparse.continuousDistanceM, isNull);
      final street = PeerTrackSide.fromJson({...payload, 'level': 'street'});
      expect(street.continuousRuns, isEmpty);
    });

    test('PeerTrackSide 解析高版本分档字段与低版本无缝回落', () {
      final parsed = PeerTrackSide.fromJson(_trackWithTransport()['peer']);
      expect(parsed.snapped, isTrue);
      expect(parsed.transportSegments.length, 2);
      expect(parsed.transportSegments[0].transport, 'walk');
      expect(parsed.transportSegments[1].transport, 'car');
      expect(parsed.transportSegments[1].snapped, isTrue);
      expect(parsed.transportSummary, isNotNull);
      expect(
        parsed.transportSummary!.formatTransportSummaryZh(),
        '驾车 10.9 公里 · 步行 420 米',
      );

      final legacy = PeerTrackSide.fromJson(_trackLegacy()['peer']);
      expect(legacy.snapped, isFalse);
      expect(legacy.transportSegments, isEmpty);
      expect(legacy.transportSummary, isNull);
      expect(legacy.effectiveDistanceM, 820.0);
    });

    testWidgets('高版本：三色图例 + 全屏 HUD/零 BackdropFilter + 今日足迹分档副行', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final trackJson = _trackWithTransport();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('cn.iepose.lovespace/amap_config'),
        (call) async => call.method == 'hasApiKey' ? false : null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('peer_loc/native'),
        (call) async => call.method == 'status'
            ? {'running': true, 'received': 4, 'queue': 0}
            : (call.method == 'batteryIgnored' ? true : null),
      );

      final dio = Dio(BaseOptions(baseUrl: 'http://test'))
        ..httpClientAdapter = _Adapter((o) {
          if (o.path.contains('/api/peer/track')) return _json(trackJson);
          if (o.path.contains('/api/peer/status')) return _json(_statusJson());
          if (o.path.contains('/api/peer/state-daily')) {
            return _json(_usageJson());
          }
          if (o.path.contains('/api/peer/report-presets')) return _json([]);
          return _json({
            'date': '2026-11-28',
            'mine': [],
            'peer': {'closed_off': false, 'events': []},
          });
        });

      final c = ProviderContainer(
        overrides: [
          api.dioProvider.overrideWith((ref) async => dio),
          sseEventsProvider.overrideWith(
            (ref) => const Stream<SseEvent>.empty(),
          ),
          personalCurrentUserProvider.overrideWith((ref) => 'me'),
          authProvider.overrideWith(_FakeAuth.new),
          chatToastProvider.overrideWith(_NoTimerToast.new),
        ],
      );
      addTearDown(c.dispose);

      final tab = ValueNotifier(0);
      addTearDown(tab.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            home: Scaffold(
              body: ValueListenableBuilder<int>(
                valueListenable: tab,
                builder: (_, index, _) => MotionIndexedStack(
                  index: index,
                  children: const [PeerTrackPage(), SizedBox.shrink()],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('track-legend-pill')), findsNothing);
      expect(find.textContaining('11.3 公里'), findsWidgets);

      await tester.tap(find.byKey(const Key('track-fullscreen-enter')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('track-fullscreen-hud')), findsOneWidget);
      final slider = find.byKey(const Key('track-replay-slider'));
      expect(slider, findsOneWidget);
      await tester.tap(find.byTooltip('播放轨迹'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.widget<Slider>(slider).value, greaterThan(0));
      final position = tester.widget<Slider>(slider).value;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 600));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(tester.widget<Slider>(slider).value, position);
      await tester.tap(find.byTooltip('播放轨迹'));
      await tester.pump();
      tab.value = 1;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      tab.value = 0;
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(slider).value, position);
      await tester.tap(find.byTooltip('播放轨迹'));
      await tester.pump();
      await tester.tap(find.byTooltip('暂停回放'));
      await tester.pump();
      expect(find.byTooltip('播放轨迹'), findsOneWidget);
      expect(find.byKey(const Key('track-legend-pill')), findsNothing);
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.textContaining('家'), findsNothing);

      // 退回小窗后滚出足迹时间线卡片
      await tester.tap(find.byKey(const Key('track-fullscreen-exit')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('track-timeline')),
        200,
      );
      expect(find.byKey(const Key('track-timeline')), findsOneWidget);

      // 今日足迹卡分档副行
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(393, 2400);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: Scaffold(body: PeerReportPage())),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('peer-footprint-line')), findsOneWidget);
      expect(find.byKey(const Key('peer-footprint-transport')), findsOneWidget);
      expect(find.text('驾车 10.9 公里 · 步行 420 米'), findsOneWidget);
    });

    testWidgets('低版本后端无新字段：无缝回退两档图例且不渲染分档副行', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final legacyJson = _trackLegacy();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('cn.iepose.lovespace/amap_config'),
        (call) async => call.method == 'hasApiKey' ? false : null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('peer_loc/native'),
        (call) async => call.method == 'status'
            ? {'running': true, 'received': 4, 'queue': 0}
            : (call.method == 'batteryIgnored' ? true : null),
      );

      final dio = Dio(BaseOptions(baseUrl: 'http://test'))
        ..httpClientAdapter = _Adapter((o) {
          if (o.path.contains('/api/peer/track')) return _json(legacyJson);
          if (o.path.contains('/api/peer/status')) return _json(_statusJson());
          if (o.path.contains('/api/peer/state-daily')) {
            return _json(_usageJson());
          }
          if (o.path.contains('/api/peer/report-presets')) return _json([]);
          return _json({
            'date': '2026-11-28',
            'mine': [],
            'peer': {'closed_off': false, 'events': []},
          });
        });

      final c = ProviderContainer(
        overrides: [
          api.dioProvider.overrideWith((ref) async => dio),
          sseEventsProvider.overrideWith(
            (ref) => const Stream<SseEvent>.empty(),
          ),
          personalCurrentUserProvider.overrideWith((ref) => 'me'),
          authProvider.overrideWith(_FakeAuth.new),
          chatToastProvider.overrideWith(_NoTimerToast.new),
        ],
      );
      addTearDown(c.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: Scaffold(body: PeerTrackPage())),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('track-legend-pill')), findsNothing);
      await tester.scrollUntilVisible(
        find.byKey(const Key('track-timeline')),
        200,
      );
      expect(find.byKey(const Key('track-timeline')), findsOneWidget);

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(393, 2400);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: Scaffold(body: PeerReportPage())),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('peer-footprint-line')), findsOneWidget);
      expect(find.byKey(const Key('peer-footprint-transport')), findsNothing);
    });

    testWidgets('Android 原生 Map 同时接收交通色折线与足迹标记', (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('cn.iepose.lovespace/amap_config'),
            (call) async => call.method == 'hasApiKey' ? true : null,
          );

      final side = PeerTrackSide.fromJson(_trackWithTransport()['peer']);
      final widget = AmapTrackMapWidget(
        side: side,
        pathColor: Colors.blue,
        forceAndroidForTest: true,
        fallbackBuilder: (_) => const SizedBox.shrink(),
      );
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: widget)));
      await tester.pump();

      final androidView = tester.widget<AndroidView>(
        find.byKey(const Key('track-amap-view')),
      );
      final params = (androidView.creationParams as Map)
          .cast<String, dynamic>();
      final lines = (params['lines'] as List).cast<Map>();
      expect(lines, hasLength(2));
      expect(lines.map((line) => line['color']).toSet(), hasLength(2));
      final markers = (params['markers'] as List).cast<Map>();
      expect(markers, isNotEmpty);
      expect(markers.map((m) => m['title']), ['起点', '终点']);
      expect(params['stays'], hasLength(1));
    });
  });
}
