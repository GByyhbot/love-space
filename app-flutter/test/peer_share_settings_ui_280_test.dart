library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/features/chat/chat_toast.dart'
    show ChatToastController, ChatToastMessage, ChatToastTone, chatToastProvider;
import 'package:love_space/features/settings/peer_share_settings_page.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions options) handler;
  final List<RequestOptions> requests = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    return handler(options);
  }

  Iterable<RequestOptions> get puts =>
      requests.where((r) => r.method == 'PUT');
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {
        Headers.contentTypeHeader: const ['application/json'],
      },
    );

class _NoTimerToastController extends ChatToastController {
  @override
  void show(String text, {ChatToastTone tone = ChatToastTone.info}) {
    state = ChatToastMessage(id: 1, text: text, tone: tone);
  }
}

const _native = MethodChannel('peer_loc/native');

Map<String, Object?> settingsJson({
  bool events = true,
  String loc = 'exact',
  String usage = 'full',
  String app = 'stream',
  String net = 'ssid',
  bool globalOff = false,
  double? pausedUntil,
}) =>
    {
      'location': loc != 'off',
      'track': loc != 'off',
      'events': events,
      'usage': usage != 'off',
      'policy': {
        'global_off': globalOff,
        'paused_until': pausedUntil,
        'location_level': loc,
        'usage_level': usage,
        'app_level': app,
        'network_level': net,
        'battery': true,
        'battery_alert': true,
        'sensitive_pkgs': <String>[],
        'fold_short': true,
      },
    };

/// PUT 回写：用提交的 policy 原样回一张 GET 形态（模拟后端落库后返回）。
Map<String, Object?> echo(RequestOptions o) {
  final data = (o.data as Map).cast<String, dynamic>();
  final pol = (data['policy'] as Map).cast<String, dynamic>();
  return {
    'location': (pol['location_level'] ?? 'exact') != 'off',
    'track': (pol['location_level'] ?? 'exact') != 'off',
    'events': data['events'] != false,
    'usage': (pol['usage_level'] ?? 'full') != 'off',
    'policy': pol,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storage, (call) async =>
            call.method == 'read' ? 'test-session' : null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_native, (call) async {
      if (call.method == 'status') {
        return {'running': true, 'received': 1, 'queue': 0};
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storage, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_native, null);
  });

  ProviderContainer makeContainer(_Adapter adapter) {
    final dio = Dio(BaseOptions(
      baseUrl: 'https://test.local',
      validateStatus: api.validateAppStatus,
    ))..httpClientAdapter = adapter;
    final c = ProviderContainer(overrides: [
      api.dioProvider.overrideWith((ref) async => dio),
      chatToastProvider.overrideWith(_NoTimerToastController.new),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  Future<void> pumpPage(WidgetTester tester, ProviderContainer c) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(393, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: PeerShareSettingsPage()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
  }

  _Adapter okAdapter(Object? body) => _Adapter((o) async {
        if (o.path == '/api/peer/settings') {
          return o.method == 'PUT' ? _json(echo(o)) : _json(body ?? settingsJson());
        }
        if (o.path == '/api/peer/policy-audit') {
          return _json({'items': <Object?>[]});
        }
        return _json({});
      });

  final enable = find.byKey(const Key('peer-consent-enable'));
  final stop = find.byKey(const Key('peer-consent-stop'));
  final confirm = find.byKey(const Key('peer-consent-confirm'));

  testWidgets('旧版停用不会自动开启，也不再展示分项或诊断', (tester) async {
    final adapter = okAdapter(settingsJson(globalOff: true));
    await pumpPage(tester, makeContainer(adapter));
    expect(adapter.puts, isEmpty);
    expect(find.text('已停止共享'), findsOneWidget);
    expect(find.byType(ChoiceChip), findsNothing);
    expect(find.text('采集自检'), findsNothing);
    await tester.tap(enable);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(adapter.puts, isEmpty);
  });

  testWidgets('加载失败时只允许重试', (tester) async {
    final adapter = _Adapter((o) async => _json({}, 500));
    await pumpPage(tester, makeContainer(adapter));
    expect(find.text('重试'), findsOneWidget);
    expect(enable, findsNothing);
  });

  testWidgets('确认后才提交完整设置，保留隐私清单且防止连点', (tester) async {
    final gate = Completer<void>();
    final adapter = _Adapter((o) async {
      if (o.method == 'PUT') {
        await gate.future;
        return _json({}, 500);
      }
      final body = settingsJson(loc: 'street', usage: 'off', events: false);
      (body['policy'] as Map)['sensitive_pkgs'] = ['private.app'];
      return _json(body);
    });
    final c = makeContainer(adapter);
    await pumpPage(tester, c);
    await tester.tap(enable);
    await tester.pumpAndSettle();
    expect(adapter.puts, isEmpty);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    final data = adapter.puts.single.data as Map;
    for (final k in ['location', 'track', 'events', 'usage']) {
      expect(data[k], isTrue);
    }
    final policy = data['policy'] as Map;
    expect(policy['global_off'], isFalse);
    expect(policy['location_level'], 'exact');
    expect(policy['usage_level'], 'full');
    expect(policy['app_level'], 'stream');
    expect(policy['network_level'], 'ssid');
    expect(policy['sensitive_pkgs'], ['private.app']);
    expect(tester.widget<FilledButton>(enable).onPressed, isNull);
    gate.complete();
    await tester.pumpAndSettle();
    expect(c.read(chatToastProvider)?.text, contains('未保存'));
    expect(adapter.puts.length, 1);
  });

  for (final entry in const {'home': '家', 'work': '单位'}.entries) {
    testWidgets('${entry.value}地图选点只保存最后一次确认的坐标', (tester) async {
      final binding = tester.binding.defaultBinaryMessenger;
      const config = MethodChannel('cn.iepose.lovespace/amap_config');
      const channel = MethodChannel('cn.iepose.lovespace/amap_track_view_341');
      binding.setMockMethodCallHandler(config, (call) async => true);
      binding.setMockMethodCallHandler(channel, (call) async => true);
      addTearDown(() {
        binding.setMockMethodCallHandler(config, null);
        binding.setMockMethodCallHandler(channel, null);
      });
      final adapter = _Adapter((o) async {
        if (o.path != '/api/peer/places') {
          return _json(o.path == '/api/peer/settings' ? settingsJson() : {'items': []});
        }
        return _json({
          'home': {'lat': 31, 'lng': 121},
          'work': null,
          'center': {'lat': 30, 'lng': 120},
          'arrival': false,
          if (o.method == 'PUT') entry.key: (o.data as Map)['point'],
        });
      });
      await pumpPage(tester, makeContainer(adapter));
      await tester.pumpAndSettle();
      final tile = find.byKey(Key('peer-place-${entry.key}'));
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      final map = tester.widget<AndroidView>(find.byType(AndroidView));
      expect((map.creationParams as Map)['lat'], entry.key == 'home' ? 31 : 30);
      map.onPlatformViewCreated!(341);
      await tester.pump();
      final save = find.widgetWithText(FilledButton, '保存为${entry.value}');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      for (final lat in [30.1, 30.2]) {
        await binding.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('onPlacePicked', {'lat': lat, 'lng': 120.25}),
          ),
          (_) {},
        );
        await tester.pump();
      }
      expect(adapter.puts, isEmpty);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(adapter.puts.single.path, '/api/peer/places');
      expect(adapter.puts.single.data, {
        'kind': entry.key,
        'point': {'lat': 30.2, 'lng': 120.25},
      });
    });
  }

  testWidgets('家和单位分别选点，取消删除不写入，删除家同步关闭提醒', (tester) async {
    final adapter = _Adapter((o) async {
      if (o.path == '/api/peer/places') {
        final deleted = o.method == 'PUT';
        return _json({
          'home': deleted ? null : {'lat': 31, 'lng': 121},
          'work': null,
          'arrival': !deleted,
        });
      }
      return _json(o.path == '/api/peer/settings' ? settingsJson() : {'items': []});
    });
    await pumpPage(tester, makeContainer(adapter));
    await tester.pumpAndSettle();
    final alert = find.byKey(const Key('peer-home-alert'));
    final remove = find.byTooltip('删除家的位置');
    expect(find.byKey(const Key('peer-place-work')), findsOneWidget);
    expect(tester.widget<SwitchListTile>(alert).value, isTrue);
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(adapter.puts, isEmpty);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(adapter.puts.single.data, {'kind': 'home', 'delete': true});
    expect(tester.widget<SwitchListTile>(alert).value, isFalse);
    expect(tester.widget<SwitchListTile>(alert).onChanged, isNull);
  });

  testWidgets('主动停止必须二次确认', (tester) async {
    final adapter = okAdapter(settingsJson());
    await pumpPage(tester, makeContainer(adapter));
    await tester.tap(stop);
    await tester.pumpAndSettle();
    expect(confirm, findsOneWidget);
    expect(adapter.puts, isEmpty);
  });
}
