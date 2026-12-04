import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/peer/peer_permissions.dart';
import 'package:love_space/core/peer/peer_policy.dart';
import 'package:love_space/core/peer/peer_track_data.dart';
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/features/chat/chat_toast.dart'
    show ChatToastController, ChatToastMessage, ChatToastTone, chatToastProvider;
import 'package:love_space/features/personal/personal_controller.dart'
    show personalCurrentUserProvider;
import 'package:love_space/features/settings/peer_share_settings_page.dart';
import 'package:love_space/features/together/peer_preview.dart';
import 'package:love_space/features/together/peer_track_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

class _NoTimerToast extends ChatToastController {
  @override
  void show(String text, {ChatToastTone tone = ChatToastTone.info}) {
    state = ChatToastMessage(id: 1, text: text, tone: tone);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('peer_loc/native'), null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('cn.iepose.lovespace/amap_config'), null);
  });

  group('甲：展示线塌缩数据与预览口径', () {
    test('PeerTrackSide 优先采用 display_points/display_distance_m，缺省时兼容老服务端回退 points',
        () {
      final v2 = PeerTrackSide.fromJson({
        'closed_off': false,
        'level': 'exact',
        'points': [
          {'ts': 100, 'lat': 31.2300, 'lng': 121.4700},
          {'ts': 500, 'lat': 31.2330, 'lng': 121.4730},
          {'ts': 900, 'lat': 31.2300, 'lng': 121.4700},
        ],
        'stays': [
          {
            'lat': 31.2305,
            'lng': 121.4705,
            'arrived_at': 100,
            'left_at': null,
            'duration_sec': 800,
            'place_name': '矿区宿舍',
          },
        ],
        'distance_m': 491.0,
        'display_points': [
          {'ts': 100, 'lat': 31.2305, 'lng': 121.4705, 'speed': 0.0},
          {'ts': 900, 'lat': 31.2305, 'lng': 121.4705, 'speed': 0.0},
        ],
        'display_segments': [
          {'type': 'still', 'start_ts': 100, 'end_ts': 900, 'distance_m': 0.0},
        ],
        'display_distance_m': 0.0,
      });

      expect(v2.points.length, 3);
      expect(v2.effectivePoints.length, 2);
      expect(v2.effectivePoints.first.lat, 31.2305);
      expect(v2.effectiveDistanceM, 0.0);
      expect(v2.effectiveSegments.single.type, 'still');
      expect(v2.stays.single.lat, v2.effectivePoints.first.lat);
      expect(v2.stays.single.lng, v2.effectivePoints.first.lng);

      // Legacy server without display_* keys still works via points/distance_m.
      final legacy = PeerTrackSide.fromJson({
        'closed_off': false,
        'level': 'exact',
        'points': [
          {'ts': 100, 'lat': 31.2300, 'lng': 121.4700},
          {'ts': 200, 'lat': 31.2310, 'lng': 121.4700},
        ],
        'distance_m': 111.0,
      });
      expect(legacy.effectivePoints.length, 2);
      expect(legacy.effectiveDistanceM, 111.0);
    });

    test('previewTrack 在 street 档同时清空 displayPoints 与 displayDistanceM', () {
      const full = PeerTrackSide(
        level: 'exact',
        points: [
          PeerTrackPoint(ts: 1, lat: 31.23, lng: 121.47),
          PeerTrackPoint(ts: 2, lat: 31.24, lng: 121.48),
        ],
        displayPoints: [
          PeerTrackPoint(ts: 1, lat: 31.23, lng: 121.47),
          PeerTrackPoint(ts: 2, lat: 31.24, lng: 121.48),
        ],
        distanceM: 1500,
        displayDistanceM: 1400,
        stays: [
          PeerTrackStay(lat: 31.2301, lng: 121.4701, arrivedAt: 1, durationSec: 600),
        ],
      );
      final street = previewTrack(
        full,
        PeerPolicy.defaults.copyWith(locLevel: LocLevel.street),
      );
      expect(street.effectivePoints, isEmpty);
      expect(street.effectiveDistanceM, isNull);
    });

    test('C2 足迹聚类：同 80m/15min 内点位合并并按时间倒序展示，保留触发标签', () {
      const pts = [
        PeerTrackPoint(ts: 100, lat: 31.2305, lng: 121.4705, placeName: '家里', trigger: 'timer'),
        PeerTrackPoint(ts: 400, lat: 31.2306, lng: 121.4705, trigger: 'unlock'),
        PeerTrackPoint(ts: 2000, lat: 31.2380, lng: 121.4780, placeName: '公司', trigger: 'sig_motion'),
      ];
      final nodes = clusterFootprintPoints(pts, const []);
      expect(nodes.length, 2);
      // 倒序返回：最新「公司」在最前，orderIndex=2
      expect(nodes.first.displayPlace, '公司');
      expect(nodes.first.orderIndex, 2);
      expect(triggerLabelZh(nodes.first.trigger), '到新地点');
      expect(nodes.last.displayPlace, '家里');
      expect(nodes.last.pointCount, 2);
      expect(triggerLabelZh(nodes.last.trigger), '定时更新');
    });
  });

  group('甲：轨迹页展示线渲染与影子评估自检展示', () {
    testWidgets('PeerTrackPage 显示展示线里程「已移动 0 米」而非 491 米', (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('cn.iepose.lovespace/amap_config'),
        (call) async => call.method == 'hasApiKey' ? false : null,
      );

      final adapter = _Adapter((o) {
        if (o.uri.path == '/api/peer/track') {
          return _json({
            'date': '2026-11-28',
            'mine': {'closed_off': false, 'level': 'exact', 'points': []},
            'peer': {
              'closed_off': false,
              'level': 'exact',
              'distance_m': 491.0,
              'display_distance_m': 0.0,
              'points': [
                {'ts': 1000, 'lat': 31.2300, 'lng': 121.4700},
                {'ts': 1900, 'lat': 31.2320, 'lng': 121.4720},
                {'ts': 2800, 'lat': 31.2305, 'lng': 121.4705},
              ],
              'display_points': [
                {'ts': 1000, 'lat': 31.2305, 'lng': 121.4705, 'speed': 0.0},
                {'ts': 2800, 'lat': 31.2305, 'lng': 121.4705, 'speed': 0.0},
              ],
              'stays': [
                {
                  'lat': 31.2305,
                  'lng': 121.4705,
                  'arrived_at': 1000,
                  'left_at': null,
                  'duration_sec': 8000,
                  'place_name': '矿区宿舍',
                },
              ],
            },
          });
        }
        return _json({'items': const [], 'events': const [], 'mine': const [], 'peer': const {}});
      });

      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
        personalCurrentUserProvider.overrideWith((ref) => 'u1'),
        chatToastProvider.overrideWith(_NoTimerToast.new),
      ]);
      addTearDown(c.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: PeerTrackPage(embedded: true)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('已移动 0 米'), findsOneWidget);
      expect(find.textContaining('491'), findsNothing);
      expect(find.textContaining('矿区宿舍'), findsWidgets);
    });

    testWidgets('PeerDiagnosticsSnapshot 与采集自检卡片展示换源诊断（影子评估已拆除）', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('peer_loc/native'),
          (call) async {
        switch (call.method) {
          case 'status':
            return <String, Object?>{'running': true, 'received': 10};
          case 'permissions':
            return <String, Object?>{
              'fine': true,
              'background': true,
              'usage': true,
              'notification': true,
              'batteryIgnored': true,
            };
          case 'diagnostics':
            return <String, Object?>{
              'location': <String, Object?>{'running': true, 'received': 10},
              // 2.9.0：换源诊断三项在顶层
              'locationSource': 'amap',
              'amapNewFixes': 12,
              'amapDropped': 1,
              'state': <String, Object?>{'enabled': true, 'emitted': 2},
              'usage': <String, Object?>{'granted': true, 'enabled': true},
              'permissions': <String, Object?>{
                'fine': true,
                'background': true,
                'usage': true,
                'notification': true,
                'batteryIgnored': true,
              },
            };
          default:
            return <String, Object?>{};
        }
      });

      final snap = await peerDiagnosticsStatus();
      // 2.9.0：影子评估链已拆除（amapShadow 段不再产出），改验换源诊断三项
      expect(snap.locationSource, 'amap');
      expect(snap.amapNewFixes, 12);
      expect(snap.amapDropped, 1);

      final adapter = _Adapter((o) {
        if (o.uri.path == '/api/peer/settings') {
          return _json({
            'location': true,
            'track': true,
            'events': true,
            'usage': true,
            'policy': {
              'location_level': 'exact',
              'usage_level': 'full',
              'app_level': 'stream',
              'network_level': 'ssid',
            },
          });
        }
        return _json({'items': const []});
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
        personalCurrentUserProvider.overrideWith((ref) => 'u1'),
        chatToastProvider.overrideWith(_NoTimerToast.new),
      ]);
      addTearDown(c.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: PeerShareSettingsPage()),
        ),
      );
      await tester.pumpAndSettle();

      final card = find.byKey(const Key('peer-diagnostics-card'));
      await tester.scrollUntilVisible(card, 300);
      await tester.pumpAndSettle();

      // 2.9.0：影子行已拆，改为验证换源两行在面板上真实可见
      expect(find.text('定位源'), findsOneWidget);
      expect(find.text('高德（主源）'), findsOneWidget);
      expect(find.text('高德新解 / 护栏丢弃'), findsOneWidget);
      expect(find.text('12 / 1'), findsOneWidget);
      expect(find.text('高德影子评估'), findsNothing);
    });
  });
}
