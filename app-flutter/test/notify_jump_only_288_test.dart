import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/notify/notify_decision.dart';
import 'package:love_space/features/chat/chat_toast.dart'
    show ChatToastController, ChatToastHost, ChatToastMessage, ChatToastTone,
        chatToastProvider;
import 'package:love_space/features/notify/notices_page.dart';
import 'package:love_space/features/shell/shell_nav_state.dart'
    show shellTabRequestProvider;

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
  ) async =>
      handler(options);
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(data),
      status,
      headers: {
        Headers.contentTypeHeader: const <String>['application/json'],
      },
    );

class _NoTimerToast extends ChatToastController {
  @override
  void show(String text, {ChatToastTone tone = ChatToastTone.info}) {
    state = ChatToastMessage(id: 1, text: text, tone: tone);
  }
}

void main() {
  group('2.8.8 通知点击全量审计：只转跳不展开、条件内容不绕过', () {
    test('全事件类型与全 record.kind 均映射至明确业务页（绝无页内弹层）', () {
      const directExpected = <String, String>{
        'chat': '/messages',
        'peer': '/together/peer-report',
        'peer_alert': '/together/peer-report',
        'peer_report': '/together/peer-report',
        'peer_battery_low': '/together/peer-report',
        'note': '/together/note',
        'habit': '/together/habit',
        'anniversary': '/together/anniversary',
        'period': '/period',
        'wish': '/together/wish',
        'question': '/together/question',
        'mood': '/together/mood',
        'quest': '/together/quest',
        'ledger': '/together/ledger',
        'music': '/together/music',
        'backup': '/backups',
        'storage': '/backups',
        'system': '/settings',
      };
      for (final e in directExpected.entries) {
        for (final rid in const ['', 'rec-1']) {
          final t = noticeTargetOf(e.key, rid);
          expect(t.kind, NoticeTargetKind.route, reason: '${e.key}/$rid');
          expect(t.route, e.value, reason: '${e.key}/$rid');
        }
      }

      // surprise 已公开变成 post → 跳时光页；未公开 surprise → 跳角落定时惊喜页签
      final pubSurprise = noticeTargetOf('surprise', 'rec-s', 'post');
      expect(pubSurprise.route, '/home');
      expect(pubSurprise.shellTab, 1);

      final lockedSurprise = noticeTargetOf('surprise', 'rec-s', 'surprise');
      expect(lockedSurprise.route, '/home');
      expect(lockedSurprise.shellTab, 4);
      expect(lockedSurprise.personalSubTab, 2);

      // personal_wish → 跳角落个人心愿页签（保持密码锁）
      final pw = noticeTargetOf('activity', 'rec-pw', 'personal_wish');
      expect(pw.route, '/home');
      expect(pw.shellTab, 4);
      expect(pw.personalSubTab, 4);
    });

    testWidgets('悄悄留言 & 共同打卡：点击后只跳转到目标页，不在通知页展开正文或评论区',
        (tester) async {
      final notices = <Map<String, dynamic>>[
        {
          'id': 'n-note',
          'event': 'note',
          'title': '对方留了一条留言：……',
          'record_id': 'rec-note',
          'created': 1731667200.0,
          'seen': 0,
        },
        {
          'id': 'n-habit',
          'event': 'habit',
          'title': '「每天早睡」今天还没打卡',
          'record_id': 'rec-habit',
          'created': 1731667100.0,
          'seen': 0,
        },
      ];
      var fetchedRecord = false;
      final dio = Dio(BaseOptions(
          baseUrl: 'https://test.local',
          validateStatus: api.validateAppStatus))
        ..httpClientAdapter = _Adapter((o) {
          if (o.uri.path == '/api/notices') return _json(notices);
          if (o.uri.path.startsWith('/api/records/')) {
            fetchedRecord = true;
            return _json({'id': 'rec-note', 'kind': 'note'});
          }
          if (o.uri.path == '/api/notices/read') return _json({'ok': true});
          if (o.uri.path == '/api/me') {
            return _json({
              'user': {'id': 'u1', 'name': '我', 'username': 'u1'},
              'users': [
                {'id': 'u1', 'name': '我', 'username': 'u1'},
                {'id': 'u2', 'name': 'TA', 'username': 'u2'},
              ],
              'space': {'name': '小家'},
              'unread': 2,
              'chat_unread': 0,
            });
          }
          return _json({});
        });

      final router = GoRouter(
        initialLocation: '/notices',
        routes: [
          GoRoute(path: '/notices', builder: (_, _) => const NoticesPage()),
          GoRoute(
              path: '/together/note',
              builder: (_, _) =>
                  const Scaffold(body: Center(child: Text('LANDED-NOTE')))),
          GoRoute(
              path: '/together/habit',
              builder: (_, _) =>
                  const Scaffold(body: Center(child: Text('LANDED-HABIT')))),
        ],
      );
      addTearDown(router.dispose);

      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        api.baseProvider.overrideWith((ref) async => 'https://test.local'),
        chatToastProvider.overrideWith(_NoTimerToast.new),
      ]);
      addTearDown(c.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp.router(routerConfig: router),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('notice-card-n-note')));
      await tester.pumpAndSettle();
      expect(find.text('LANDED-NOTE'), findsOneWidget);
      expect(fetchedRecord, isFalse, reason: 'note 通知直接跳转，绝不拉取正文在通知页展开');

      router.pop();
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('notice-card-n-habit')));
      await tester.pumpAndSettle();
      expect(find.text('LANDED-HABIT'), findsOneWidget);
      expect(find.text('写下第一条评论'), findsNothing,
          reason: 'habit 通知直接跳转共同打卡页，绝不内联展开评论区');
    });

    testWidgets('未解锁个人心愿 / 未揭晓问答 / 未到期定时惊喜：通知路径绝不绕过锁定态',
        (tester) async {
      final notices = <Map<String, dynamic>>[
        {
          'id': 'n-pw',
          'event': 'activity',
          'title': '对方许下了一份个人心愿',
          'record_id': 'rec-pw',
          'created': 1731667300.0,
          'seen': 0,
        },
        {
          'id': 'n-unmatured',
          'event': 'activity',
          'title': '有一份待公开的内容',
          'record_id': 'rec-sur-locked',
          'created': 1731667250.0,
          'seen': 0,
        },
      ];
      final dio = Dio(BaseOptions(
          baseUrl: 'https://test.local',
          validateStatus: api.validateAppStatus))
        ..httpClientAdapter = _Adapter((o) {
          if (o.uri.path == '/api/notices') return _json(notices);
          if (o.uri.path == '/api/records/rec-pw') {
            return _json({
              'id': 'rec-pw',
              'kind': 'personal_wish',
              'author': 'u2',
              'body': {'title': '心愿标题', 'locked': true},
            });
          }
          if (o.uri.path == '/api/records/rec-sur-locked') {
            return _json({'detail': '记录不存在'}, 404);
          }
          if (o.uri.path == '/api/notices/read') return _json({'ok': true});
          if (o.uri.path == '/api/me') {
            return _json({
              'user': {'id': 'u1', 'name': '我', 'username': 'u1'},
              'users': [
                {'id': 'u1', 'name': '我', 'username': 'u1'},
                {'id': 'u2', 'name': 'TA', 'username': 'u2'},
              ],
              'space': {'name': '小家'},
              'unread': 2,
              'chat_unread': 0,
            });
          }
          return _json({});
        });

      final router = GoRouter(
        initialLocation: '/notices',
        routes: [
          GoRoute(path: '/notices', builder: (_, _) => const NoticesPage()),
          GoRoute(
              path: '/home',
              builder: (_, _) =>
                  const Scaffold(body: Center(child: Text('LANDED-HOME-TAB')))),
        ],
      );
      addTearDown(router.dispose);

      final c = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        api.baseProvider.overrideWith((ref) async => 'https://test.local'),
        chatToastProvider.overrideWith(_NoTimerToast.new),
      ]);
      addTearDown(c.dispose);

      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp.router(
          routerConfig: router,
          builder: (_, child) => Stack(children: [
            child ?? const SizedBox.shrink(),
            const Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(child: SafeArea(child: ChatToastHost()))),
          ]),
        ),
      ));
      await tester.pumpAndSettle();

      // 1) 未到期/不可见记录 404 → 中性提示、不展露内容
      await tester.tap(find.byKey(const ValueKey('notices-expand-activity')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('notice-card-n-unmatured')));
      await tester.pumpAndSettle();
      expect(find.text('这条记录已不存在'), findsOneWidget);
      expect(find.text('LANDED-HOME-TAB'), findsNothing);

      // 2) 未解锁个人心愿 → 跳到角落个人心愿子页签（不暴露弹层）
      await tester.tap(find.byKey(const Key('notice-card-n-pw')));
      await tester.pumpAndSettle();
      expect(find.text('LANDED-HOME-TAB'), findsOneWidget);
      expect(find.text('心愿标题'), findsNothing);
      final req = c.read(shellTabRequestProvider);
      expect(req?.tab, 4);
      expect(req?.personalSubTab, 4);
    });
  });
}
