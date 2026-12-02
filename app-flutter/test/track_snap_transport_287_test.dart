import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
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
    show ChatToastController, ChatToastMessage, ChatToastTone, chatToastProvider;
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
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    return handler(options);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {Headers.contentTypeHeader: const ['application/json']},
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
          {'ts': 1400, 'lat': 36.6630, 'lng': 101.5220, 'speed': 1.5},
          {'ts': 2000, 'lat': 36.6900, 'lng': 101.5600, 'speed': 12.0},
        ],
        'display_points': [
          {'ts': 1000, 'lat': 36.6600, 'lng': 101.5200, 'speed': 1.5},
          {'ts': 1400, 'lat': 36.6630, 'lng': 101.5220, 'speed': 1.5},
          {'ts': 1700, 'lat': 36.6750, 'lng': 101.5400, 'speed': 11.0},
          {'ts': 2000, 'lat': 36.6900, 'lng': 101.5600, 'speed': 12.0},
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
            'end_ts': 1400,
            'distance_m': 420.0,
            'raw_distance_m': 420.0,
            'snapped': false,
            'point_start_idx': 0,
            'point_end_idx': 1,
          },
          {
            'transport': 'car',
            'start_ts': 1400,
            'end_ts': 2000,
            'distance_m': 10852.0,
            'raw_distance_m': 10607.0,
            'snapped': true,
            'point_start_idx': 1,
            'point_end_idx': 3,
          },
        ],
        'transport_summary': {
          'walk_m': 420.0,
          'bike_m': 0.0,
          'car_m': 10852.0,
        },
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
          {'ts': 1600, 'lat': 36.6650, 'lng': 101.5250, 'speed': 1.6},
          {'ts': 2200, 'lat': 36.6690, 'lng': 101.5290, 'speed': 1.1},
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
        const MethodChannel('cn.iepose.lovespace/amap_config'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('peer_loc/native'), null);
  });

  group('道路吸附 + 交通方式分档前端表现', () {
    test('PeerTrackSide 解析高版本分档字段与低版本无缝回落', () {
      final parsed = PeerTrackSide.fromJson(_trackWithTransport()['peer']);
      expect(parsed.snapped, isTrue);
      expect(parsed.transportSegments.length, 2);
      expect(parsed.transportSegments[0].transport, 'walk');
      expect(parsed.transportSegments[1].transport, 'car');
      expect(parsed.transportSegments[1].snapped, isTrue);
      expect(parsed.transportSummary, isNotNull);
      expect(parsed.transportSummary!.formatTransportSummaryZh(),
          '驾车 10.9 公里 · 步行 420 米');

      final legacy = PeerTrackSide.fromJson(_trackLegacy()['peer']);
      expect(legacy.snapped, isFalse);
      expect(legacy.transportSegments, isEmpty);
      expect(legacy.transportSummary, isNull);
      expect(legacy.effectiveDistanceM, 820.0);
    });

    testWidgets('高版本：三色图例 + 全屏 HUD/零 BackdropFilter + 今日足迹分档副行',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final trackJson = _trackWithTransport();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          const MethodChannel('cn.iepose.lovespace/amap_config'),
          (call) async => call.method == 'hasApiKey' ? false : null);
      messenger.setMockMethodCallHandler(
          const MethodChannel('peer_loc/native'),
          (call) async => call.method == 'status'
              ? {'running': true, 'received': 4, 'queue': 0}
              : (call.method == 'batteryIgnored' ? true : null));

      final dio = Dio(BaseOptions(baseUrl: 'http://test'))
        ..httpClientAdapter = _Adapter((o) {
          if (o.path.contains('/api/peer/track')) return _json(trackJson);
          if (o.path.contains('/api/peer/status')) return _json(_statusJson());
          if (o.path.contains('/api/peer/state-daily')) return _json(_usageJson());
          if (o.path.contains('/api/peer/report-presets')) return _json([]);
          return _json({'date': '2026-11-28', 'mine': [], 'peer': {'closed_off': false, 'events': []}});
        });

      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
        personalCurrentUserProvider.overrideWith((ref) => 'me'),
        authProvider.overrideWith(_FakeAuth.new),
        chatToastProvider.overrideWith(_NoTimerToast.new),
      ]);
      addTearDown(c.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: PeerTrackPage())),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('track-legend-pill')), findsNothing);
      expect(find.textContaining('11.3 公里'), findsWidgets);

      await tester.tap(find.byKey(const Key('track-fullscreen-enter')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('track-fullscreen-hud')), findsOneWidget);
      expect(find.byKey(const Key('track-legend-pill')), findsNothing);
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.textContaining('家'), findsNothing);

      // 退回小窗后滚出足迹时间线卡片
      await tester.tap(find.byKey(const Key('track-fullscreen-exit')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.byKey(const Key('track-timeline')), 200);
      expect(find.byKey(const Key('track-timeline')), findsOneWidget);

      // 今日足迹卡分档副行
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(393, 2400);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: PeerReportPage())),
      ));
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
          (call) async => call.method == 'hasApiKey' ? false : null);
      messenger.setMockMethodCallHandler(
          const MethodChannel('peer_loc/native'),
          (call) async => call.method == 'status'
              ? {'running': true, 'received': 4, 'queue': 0}
              : (call.method == 'batteryIgnored' ? true : null));

      final dio = Dio(BaseOptions(baseUrl: 'http://test'))
        ..httpClientAdapter = _Adapter((o) {
          if (o.path.contains('/api/peer/track')) return _json(legacyJson);
          if (o.path.contains('/api/peer/status')) return _json(_statusJson());
          if (o.path.contains('/api/peer/state-daily')) return _json(_usageJson());
          if (o.path.contains('/api/peer/report-presets')) return _json([]);
          return _json({'date': '2026-11-28', 'mine': [], 'peer': {'closed_off': false, 'events': []}});
        });

      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
        personalCurrentUserProvider.overrideWith((ref) => 'me'),
        authProvider.overrideWith(_FakeAuth.new),
        chatToastProvider.overrideWith(_NoTimerToast.new),
      ]);
      addTearDown(c.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: PeerTrackPage())),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('track-legend-pill')), findsNothing);
      await tester.scrollUntilVisible(find.byKey(const Key('track-timeline')), 200);
      expect(find.byKey(const Key('track-timeline')), findsOneWidget);

      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(393, 2400);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: Scaffold(body: PeerReportPage())),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const Key('peer-footprint-line')), findsOneWidget);
      expect(find.byKey(const Key('peer-footprint-transport')), findsNothing);
    });

    testWidgets('Android 原生 Map 接收足迹点位 markers（无连续 polylines）',
        (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('cn.iepose.lovespace/amap_config'),
              (call) async => call.method == 'hasApiKey' ? true : null);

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
      final params = (androidView.creationParams as Map).cast<String, dynamic>();
      expect(params.containsKey('polylines'), isFalse);
      final markers = (params['markers'] as List).cast<Map>();
      expect(markers, isNotEmpty);
      expect(markers.first['title'].toString(), contains('#1'));
    });
  });
}
