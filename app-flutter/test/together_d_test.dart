/* 「我们」页段 D 单测（条目 6 · 恋爱清单 + 账本 + 歌单）：
   ① 纯函数：questIdeas 40 条、ledgerSummary 汇总（对照数值逐项断言，算法
      逐字对齐 Web ledgerPage）、ledgerMoney（'¥'+toFixed(2)）、sortQuests 未完成在前
   ② 控制器：toggleQuestDone = 记录级 PUT body 翻转 done（非 check 子资源）
   ③ 恋爱清单页：进度卡数字、完成勾选 PUT、精选一键添加（POST title+category+done）、
      自定义输入添加
   ④ 账本页：汇总数字与纯函数同源（对照数值贴 UI）、金额边界（空拦/0 元/两位小数）、
      下月封顶
   ⑤ 歌单页：搜索→加入歌单（POST kind=music 带 song 字段）、试听走下载优先
      （GET /api/music/stream?u=，无 Range）、hub 三卡就位 */
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/audio/song_playback.dart' show SongPlaybackController;
import 'package:love_space/core/chat/chat_media.dart'
    show chatBaseProvider, mediaCookieHeadersProvider;
import 'package:love_space/core/together/together_data.dart';
import 'package:love_space/features/chat/chat_toast.dart' show ChatToastHost;
import 'package:love_space/features/together/ledger_page.dart';
import 'package:love_space/features/together/tool_pages.dart' show ToolTile;
import 'package:love_space/features/together/music_page.dart';
import 'package:love_space/features/together/music_login_sheet.dart';
import 'package:love_space/features/together/quest_page.dart';
import 'package:love_space/features/together/together_controller.dart';
import 'package:love_space/features/together/together_page.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);
  final ResponseBody Function(RequestOptions options, int callIndex) handler;
  final List<RequestOptions> requests = [];
  int calls = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    return handler(options, calls++);
  }
}

ResponseBody _json(Object data, [int status = 200]) => ResponseBody.fromString(
    jsonEncode(data), status,
    headers: {Headers.contentTypeHeader: const ['application/json']});

Map<String, Object> _toolRecord(String id, String kind,
        {Map<String, Object> body = const {}, String author = 'u1',
        List<Object> media = const []}) =>
    {
      'id': id, 'kind': kind, 'author': author,
      'body': body,
      'created': 1000.0, 'updated': 1000.0, 'client_id': '',
      'media': media,
      'likes': const <Object>[], 'comments': const <Object>[],
    };

String _cm() {
  final d = DateTime.now();
  return '${d.year}-${d.month.toString().padLeft(2, '0')}';
}

String _pm() {
  final d = DateTime.now();
  final p = DateTime(d.year, d.month - 1, 1);
  return '${p.year}-${p.month.toString().padLeft(2, '0')}';
}

Map<String, Object> _meFixture = {
  'user': {'id': 'u1', 'name': '我', 'username': 'u1'},
  'users': [
    {'id': 'u1', 'name': '我', 'username': 'u1'},
    {'id': 'u2', 'name': 'TA', 'username': 'u2'},
  ],
  'space': {}, 'unread': 0, 'chat_unread': 0,
};

_FakeAdapter _withMe(ResponseBody Function(RequestOptions, int) inner) =>
    _FakeAdapter((options, i) {
      if (options.uri.path == '/api/me') return _json(_meFixture);
      return inner(options, i);
    });

Future<ProviderContainer> _setup(_FakeAdapter adapter) async {
  final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
    ..httpClientAdapter = adapter;
  final container = ProviderContainer(overrides: [
    api.dioProvider.overrideWith((ref) async => dio),
  ]);
  addTearDown(container.dispose);
  await container.read(togetherControllerProvider.notifier).bootstrap();
  return container;
}

void main() {
  test('服务端忽略游标时拒绝返回重复的汇总数据', () async {
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
      ..httpClientAdapter = _withMe((o, _) => _json([_toolRecord('same', 'ledger')]));
    await expectLater(api.allRecordPages(dio, queryParameters: {
      'kind': 'ledger', 'limit': 1,
    }), throwsFormatException);
  });

  test('1000 首歌之后仍可读取同秒的旧账和纪念日', () async {
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
      ..httpClientAdapter = _withMe((o, _) {
        expect(o.queryParameters['kind'], 'music,ledger,anniversary');
        if (!o.queryParameters.containsKey('before')) {
          return _json(List.generate(1000, (i) => _toolRecord('m${1999-i}', 'music')));
        }
        expect(o.queryParameters['before'], 1000.0);
        expect(o.queryParameters['before_id'], 'm1000');
        return _json([_toolRecord('b', 'ledger'), _toolRecord('a', 'anniversary')]);
      });
    final r = await api.allRecordPages(dio, queryParameters: {
      'kind': 'music,ledger,anniversary', 'limit': 1000,
    });
    expect(api.readPayload<List>(r).length, 1002);
  });

  // 2.4.15：懒创建 handler 仅测试环境（生产走报错通道）
  SongPlaybackController.lazyHandlerForTest = true;
  group('① 纯函数', () {
    test('questIdeas：五组 40 条', () {
      expect(questIdeas.values.fold<int>(0, (s, l) => s + l.length), 40);
      expect(questIdeas.keys.toList(),
          ['日常', '旅行', '美食', '约会', '生活']);
    });

    test('ledgerMoney：\'¥\'+toFixed(2)（0 元、两位小数）', () {
      expect(ledgerMoney(0), '¥0.00');
      expect(ledgerMoney(12.5), '¥12.50');
      expect(ledgerMoney(100.5), '¥100.50');
    });

    test('ledgerSummary：汇总对照数值（算法逐字对齐 Web ledgerPage）', () {
      final cm = _cm(), pm = _pm();
      final items = [
        TogetherRecord.fromJson(_toolRecord('l1', 'ledger',
            body: {'amount': 100.5, 'date': '$cm-01', 'category': '餐饮'},
            author: 'u1').cast<String, dynamic>()),
        TogetherRecord.fromJson(_toolRecord('l2', 'ledger',
            body: {'amount': 49.5, 'date': '$cm-05', 'category': '交通'},
            author: 'u2').cast<String, dynamic>()),
        TogetherRecord.fromJson(_toolRecord('l3', 'ledger',
            body: {'amount': 30, 'date': '$pm-20', 'category': '礼物'},
            author: 'u1').cast<String, dynamic>()),
        TogetherRecord.fromJson(_toolRecord('l4', 'ledger',
            body: {'amount': 0, 'date': '$cm-15', 'category': '其他'},
            author: 'u2').cast<String, dynamic>()),
      ];
      final s = ledgerSummary(items, cm, ['u1', 'u2']);
      expect(s.monthTotal, 150.0, reason: '100.5+49.5+0（0 元入账不崩）');
      expect(s.allTotal, 180.0, reason: '含上月 30');
      expect(s.monthCount, 3);
      expect(s.byUser, [('u1', 100.5), ('u2', 49.5)],
          reason: '付款人=作者（当月）');
      expect(s.allByUser, [('u1', 130.5), ('u2', 49.5)], reason: '累计按人');
      expect(s.byCat.first, ('餐饮', 100.5), reason: '当月按分类降序');
      expect(s.trend.last, (cm, 150.0));
      expect(s.trend.any((t) => t.$1 == pm && t.$2 == 30.0), isTrue);
      expect(s.trend.length, 6, reason: '空月也占位');
    });

    test('sortQuests：未完成在前', () {
      final items = [
        TogetherRecord.fromJson(_toolRecord('q1', 'quest',
            body: {'title': 'A', 'done': true}).cast<String, dynamic>()),
        TogetherRecord.fromJson(_toolRecord('q2', 'quest',
            body: {'title': 'B'}).cast<String, dynamic>()),
      ];
      expect(sortQuests(items).map((r) => r.id).toList(), ['q2', 'q1']);
    });
  });

  group('② 控制器', () {
    test('toggleQuestDone：记录级 PUT body 翻转 done（非 check 子资源）', () async {
      final original = {'title': '一起看日出', 'category': '旅行', 'done': false};
      final captured = <String, dynamic>{};
      final adapter = _FakeAdapter((options, i) {
        if (options.method == 'PUT' && options.uri.path == '/api/records/q1') {
          captured.addAll((options.data as Map).cast<String, dynamic>());
          return _json(_toolRecord('q1', 'quest',
              body: (options.data['body'] as Map).cast<String, Object>()));
        }
        return _json([_toolRecord('q1', 'quest', body: original)]);
      });
      final container = await _setup(adapter);
      final rec = container.read(togetherControllerProvider).records.single;
      final err = await container
          .read(togetherControllerProvider.notifier)
          .toggleQuestDone(rec);
      expect(err, isNull);
      final put = adapter.requests.firstWhere((r) => r.method == 'PUT');
      expect(put.uri.path, '/api/records/q1', reason: '记录级 PUT');
      expect((put.data as Map)['kind'], 'quest');
      expect((put.data['body'] as Map)['done'], true);
      expect((put.data['body'] as Map)['category'], '旅行');
    });
  });

  group('③ 恋爱清单页', () {
    ProviderContainer widgetSetup(_FakeAdapter adapter) {
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      return ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith((ref) async => <String, String>{}),
      ]);
    }

    Future<void> pumpPage(WidgetTester tester, ProviderContainer container,
        {Widget page = const QuestPage()}) async {
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => Stack(children: [
            child ?? const SizedBox.shrink(),
            const Positioned(
                top: 0, left: 0, right: 0,
                child: IgnorePointer(child: SafeArea(child: ChatToastHost()))),
          ]),
          home: page,
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('进度卡数字 + 完成勾选 PUT + 精选一键添加', (tester) async {
      var postCount = 0;
      final adapter = _withMe((options, i) {
        if (options.method == 'POST' && options.uri.path == '/api/records') {
          postCount++;
          return _json(_toolRecord('qNew', 'quest',
              body: (options.data['body'] as Map).cast<String, Object>()));
        }
        if (options.method == 'PUT' && options.uri.path == '/api/records/q1') {
          return _json(_toolRecord('q1', 'quest',
              body: (options.data['body'] as Map).cast<String, Object>()));
        }
        return _json([
          _toolRecord('q1', 'quest',
              body: {'title': '一起看日出', 'category': '旅行', 'done': false}),
        ]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);

      expect(find.textContaining('一起完成 0 / 1'), findsOneWidget);
      expect(find.textContaining('精选清单里挑'), findsOneWidget);

      // 精选一键添加：POST title+category+done:false
      // （2.4.7 乙组 chips 化后卡片高度微差，chip 可能被推到视口边缘——先滚到可见再点）
      await tester.scrollUntilVisible(
          find.textContaining('＋ 一起看一次日出'), 100,
          scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('＋ 一起看一次日出'));
      await tester.pumpAndSettle();
      expect(postCount, 1);
      final post = adapter.requests
          .firstWhere((r) => r.method == 'POST' && r.uri.path == '/api/records');
      expect((post.data['body'] as Map)['title'], '一起看一次日出');
      expect((post.data['body'] as Map)['category'], '旅行');
      expect((post.data['body'] as Map)['done'], false);
      expect(find.text('已加入清单'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));

      // 完成勾选（双方可点）——精选 chip 点击前页面已下滚，先滚回顶部
      await tester.fling(
          find.byType(Scrollable).first, const Offset(0, 600), 1000);
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.radio_button_unchecked_rounded));
      await tester.pumpAndSettle();
      final put = adapter.requests.firstWhere((r) => r.method == 'PUT');
      expect((put.data['body'] as Map)['done'], true);
      // 顶部通知自动收起计时器走完，避免测试结束仍挂计时器
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('自定义输入添加（title+category 日常）', (tester) async {
      var postCount = 0;
      final adapter = _withMe((options, i) {
        if (options.method == 'POST' && options.uri.path == '/api/records') {
          postCount++;
          return _json(_toolRecord('qNew', 'quest',
              body: (options.data['body'] as Map).cast<String, Object>()));
        }
        return _json([]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);

      await tester.enterText(
          find.widgetWithText(TextFormField, '想一起做的一件小事…'), '一起去看海');
      await tester.tap(find.byTooltip('加入清单'));
      await tester.pumpAndSettle();
      expect(postCount, 1);
      final post = adapter.requests
          .firstWhere((r) => r.method == 'POST' && r.uri.path == '/api/records');
      expect((post.data['body'] as Map)['title'], '一起去看海');
      expect((post.data['body'] as Map)['category'], '日常');
      await tester.pump(const Duration(seconds: 3));
    });
  });

  group('④ 共同账本页', () {
    ProviderContainer widgetSetup(_FakeAdapter adapter) {
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      return ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith((ref) async => <String, String>{}),
      ]);
    }

    Future<void> pumpPage(WidgetTester tester, ProviderContainer container) async {
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => Stack(children: [
            child ?? const SizedBox.shrink(),
            const Positioned(
                top: 0, left: 0, right: 0,
                child: IgnorePointer(child: SafeArea(child: ChatToastHost()))),
          ]),
          home: const LedgerPage(),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('账本冲突保留输入，发送打开编辑器时的原值', (tester) async {
      final base = {'amount': 99, 'date': '${_cm()}-01', 'category': '餐饮'};
      final adapter = _withMe((o, _) {
        if (o.method == 'PUT') return _json({'detail': '对方也改了金额'}, 409);
        return _json([_toolRecord('bill', 'ledger', body: base)]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);
      await tester.scrollUntilVisible(find.byType(ToolTile), 250,
          scrollable: find.byType(Scrollable).first);
      tester.widget<ToolTile>(find.byType(ToolTile)).onEdit();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField).first, '129');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      final put = adapter.requests.singleWhere((o) => o.method == 'PUT');
      expect(put.data['base_body'], base);
      expect(put.data['body']['amount'], 129);
      expect(find.textContaining('对方也改了金额'), findsOneWidget);
      expect(find.text('129'), findsOneWidget);
    });

    testWidgets('汇总数字与纯函数同源（对照数值贴 UI）+ 下月封顶', (tester) async {
      final cm = _cm(), pm = _pm();
      final adapter = _withMe((options, i) {
        return _json([
          _toolRecord('l1', 'ledger',
              body: {'amount': 100.5, 'date': '$cm-01', 'category': '餐饮'},
              author: 'u1'),
          _toolRecord('l2', 'ledger',
              body: {'amount': 49.5, 'date': '$cm-05', 'category': '交通'},
              author: 'u2'),
          _toolRecord('l3', 'ledger',
              body: {'amount': 30, 'date': '$pm-20', 'category': '礼物'},
              author: 'u1'),
        ]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);

      // 对照数值（与 ledgerSummary 纯函数同一份数据）：月合计 150.00 / 累计 180.00
      expect(find.text('¥150.00'), findsOneWidget);
      expect(find.text('¥180.00'), findsOneWidget);
      expect(find.textContaining('这个月 2 笔'), findsOneWidget);
      expect(find.text('¥100.50'), findsNWidgets(2),
          reason: '当月按人 + 花在哪（餐饮）各一条');
      expect(find.text('¥49.50'), findsNWidgets(3),
          reason: '当月按人 + 累计按人 + 花在哪（交通）');
      expect(find.textContaining('累计谁花得多'), findsOneWidget);
      expect(find.textContaining('¥130.50'), findsOneWidget,
          reason: '累计按人：我 130.50');
      expect(find.textContaining('花在哪'), findsOneWidget);

      // 下月封顶：本月态下「下个月」禁用
      final nextBtn = tester.widget<IconButton>(find
          .widgetWithIcon(IconButton, Icons.chevron_right_rounded));
      expect(nextBtn.onPressed, isNull, reason: '本月时下月禁用（Web switcher 口径）');
      await tester.tap(find.byTooltip('上个月'));
      await tester.pumpAndSettle();
      expect(find.textContaining('上月'), findsNothing);
      // 上月标签精确断言（'10' 会同时命中年份/趋势列等多处，用整句）。
      // 🔴 2026-12-01 修复（跨月红灯）：原来把「10 月」写死，跨月必红；
      // 改为按当前日期动态推出"上个月"，断言口径不变（仍是整句精确匹配）。
      final nowLocal = DateTime.now();
      final prevMonth = nowLocal.month == 1 ? 12 : nowLocal.month - 1;
      expect(find.text('$prevMonth 月一起花了'), findsOneWidget);
      // 上月汇总数字变化：当月合计=0（上月只有 30 计入累计；按人两行也归零）
      expect(find.text('¥0.00'), findsWidgets);
    });

    testWidgets('金额边界：空拦 / 0 元可记 / 两位小数', (tester) async {
      var postCount = 0;
      final adapter = _withMe((options, i) {
        if (options.method == 'POST' && options.uri.path == '/api/records') {
          postCount++;
          return _json({
            ..._toolRecord('lNew$postCount', 'ledger',
                body: (options.data['body'] as Map).cast<String, Object>()),
            'client_id': options.data['client_id'],
          });
        }
        return _json([]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);

      Future<void> openAndSubmit(String? amount) async {
        await tester.tap(find.byTooltip('记一笔'));
        await tester.pumpAndSettle();
        if (amount != null) {
          await tester.enterText(find.byType(TextFormField).first, amount);
        }
        await tester.tap(find.text('记下来'));
        await tester.pumpAndSettle();
      }

      await openAndSubmit(null);
      expect(postCount, 0, reason: '空金额被拦（请填写金额）');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await openAndSubmit('12.5');
      expect(postCount, 1, reason: '两位小数可记');
      final post = adapter.requests
          .firstWhere((r) => r.method == 'POST' && r.uri.path == '/api/records');
      expect((post.data['body'] as Map)['amount'], 12.5);
      await tester.pump(const Duration(seconds: 3));

      await openAndSubmit('0');
      expect(postCount, 2, reason: '0 元合法（不崩）');
      final post2 = adapter.requests.lastWhere(
          (r) => r.method == 'POST' && r.uri.path == '/api/records');
      expect((post2.data['body'] as Map)['amount'], 0.0);
      expect(post.data['client_id'], isNotEmpty);
      expect(post2.data['client_id'], isNotEmpty);
      expect(post2.data['client_id'], isNot(post.data['client_id']));
      await tester.pump(const Duration(seconds: 3));
    });
  });

  group('⑤ 音乐页', () {
    ProviderContainer widgetSetup(_FakeAdapter adapter) {
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      return ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith((ref) async => <String, String>{}),
      ]);
    }

    Future<void> pumpPage(WidgetTester tester, ProviderContainer container,
        {Widget page = const MusicPage()}) async {
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => Stack(children: [
            child ?? const SizedBox.shrink(),
            const Positioned(
                top: 0, left: 0, right: 0,
                child: IgnorePointer(child: SafeArea(child: ChatToastHost()))),
          ]),
          home: page,
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('双方歌曲等高且都能纠错，只有自己的能删除，搜歌不覆盖列表', (tester) async {
      final container = widgetSetup(_withMe((options, i) => _json([
        _toolRecord('partner', 'music', author: 'u2', body: {
          'title': '你懂得',
          'song': {'src': 'https://example.org/song.mp3'},
        }),
        _toolRecord('own', 'music', body: {'title': '自己的歌'}),
      ])));
      addTearDown(container.dispose);
      container.read(authProvider.notifier).reload();
      await tester.pumpAndSettle();
      await pumpPage(tester, container);
      final partner = find.byKey(const ValueKey('partner'));
      final own = find.byKey(const ValueKey('own'));
      expect(tester.getSize(partner).height, tester.getSize(own).height);
      expect(tester.getRect(find.byType(ListView).first).bottom,
          lessThanOrEqualTo(tester.getRect(find.byTooltip('搜歌入单')).top));
      for (final tile in [partner, own]) {
        await tester.tap(find.descendant(
            of: tile, matching: find.byTooltip('更多操作')));
        await tester.pumpAndSettle();
        expect(find.text('更换音源'), findsOneWidget);
        expect(find.text('替换本地文件'), findsOneWidget);
        expect(find.text('删除'), tile == own ? findsOneWidget : findsNothing);
        if (tile == partner) expect(find.text('重新下载'), findsOneWidget);
        await tester.tapAt(const Offset(2, 2));
        await tester.pumpAndSettle();
      }
    });

    testWidgets('音乐设置可选择脚本，短信验证码随会话验证并关闭登录面板', (tester) async {
      final adapter = _withMe((options, i) {
        if (options.uri.path == '/api/music/config') {
          return _json({
            'lx_scripts': {'fish': 'Fish'},
            'login_methods': {'kugou': ['qr', 'sms']},
          });
        }
        if (options.uri.path == '/api/music/login') {
          return _json(options.data['action'] == 'sms'
              ? {'ticket': 'ticket-1'} : {'status': 'success'});
        }
        return _json([]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }
      await tap(find.byKey(const Key('music-settings-btn')));
      await tap(find.text('洛雪解析脚本'));
      await tap(find.text('Fish'));
      await tap(find.text('短信登录'));
      final fields = find.descendant(
          of: find.byType(MusicLoginSheet), matching: find.byType(TextField));
      await tester.enterText(fields.first, '13800000000');
      await tap(find.text('获取验证码'));
      await tester.enterText(fields.at(1), '123456');
      await tap(find.text('验证并登录'));
      expect(find.byType(MusicLoginSheet), findsNothing);
      final calls = adapter.requests.where((r) => r.uri.path == '/api/music/login');
      expect(calls.last.data['ticket'], 'ticket-1');
      expect(calls.last.data['code'], '123456');
      await tap(find.byKey(const Key('music-settings-save-btn')));
      final saved = adapter.requests.lastWhere((r) => r.method == 'PUT');
      expect(saved.data['lx_script'], 'fish');
      expect(saved.data.containsKey('code'), isFalse);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('同一关键词切换酷狗与酷我，入库使用新平台编号', (tester) async {
      final adapter = _withMe((options, i) {
        if (options.uri.path == '/api/music/search') {
          final source = options.queryParameters['source'];
          return _json({
            'provider': source,
            'items': [
              {'id': source == 'kuwo' ? '77' : 'abc', 'provider': source,
               'title': '你懂得-$source', 'artist': '小沈阳'},
            ],
          });
        }
        if (options.uri.path == '/api/music/import') return _json({'mid': 'song'});
        return _json([]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);
      await tester.tap(find.byTooltip('搜歌入单'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '你懂得');
      await tester.tap(find.text('酷狗'));
      await tester.pumpAndSettle();
      expect(find.text('你懂得-kugou'), findsOneWidget);
      await tester.tap(find.text('酷我'));
      await tester.pumpAndSettle();
      expect(find.text('你懂得-kugou'), findsNothing);
      expect(find.text('你懂得-kuwo'), findsOneWidget);
      await tester.tap(find.byTooltip('加入歌单'));
      await tester.pumpAndSettle();
      final request = adapter.requests.singleWhere((r) => r.uri.path == '/api/music/import');
      expect(request.data['provider'], 'kuwo');
      expect(request.data['song_id'], '77');
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('曲目校验失败不能绕过下载接口创建同名记录', (tester) async {
      final adapter = _withMe((options, i) {
        if (options.uri.path == '/api/music/search') {
          return _json({
            'items': [
              {'id': '123', 'provider': 'itunes', 'title': '你懂得',
               'artist': 'Xiao Shen Yang & 沈春阳', 'dur': 177},
            ],
          });
        }
        if (options.uri.path == '/api/music/import') {
          return _json({'detail': '音频文件中的歌手不符'}, 502);
        }
        return _json([]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);
      await tester.tap(find.byTooltip('搜歌入单'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '你懂得');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('加入歌单'));
      await tester.pumpAndSettle();
      final request = adapter.requests.singleWhere((r) => r.uri.path == '/api/music/import');
      expect(request.data['song_id'], '123');
      expect(request.data['provider'], 'itunes');
      expect(adapter.requests.where((r) => r.method == 'POST' && r.uri.path == '/api/records'), isEmpty);
      expect(find.byTooltip('加入歌单'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('搜索→加入歌单：POST kind=music 带 song 字段', (tester) async {
      var postCount = 0;
      final adapter = _withMe((options, i) {
        if (options.uri.path == '/api/music/search') {
          return _json({
            'items': [
              {'title': '晚安', 'artist': '颜人中', 'album': '晚安',
               'preview': 'https://audio-ssl.itunes.apple.com/a.m4a',
               'art': 'https://is1-ssl.mzstatic.com/a.jpg', 'dur': 30},
            ],
          });
        }
        if (options.method == 'POST' && options.uri.path == '/api/records') {
          postCount++;
          return _json(_toolRecord('mNew', 'music',
              body: (options.data['body'] as Map).cast<String, Object>()));
        }
        return _json([]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);

      await tester.tap(find.byTooltip('搜歌入单'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '晚安');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('晚安'), findsWidgets, reason: '搜索结果出现');

      await tester.tap(find.byTooltip('加入歌单'));
      await tester.pumpAndSettle();
      expect(postCount, 1);
      final post = adapter.requests
          .firstWhere((r) => r.method == 'POST' && r.uri.path == '/api/records');
      expect(post.data['kind'], 'music');
      final body = post.data['body'] as Map;
      expect(body['title'], '晚安');
      expect(body['content'], '颜人中');
      expect((body['song'] as Map)['src'],
          'https://audio-ssl.itunes.apple.com/a.m4a');
      expect((body['song'] as Map)['dur'], 30);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('试听走下载优先：GET /api/music/stream?u=（无 Range 流播）', (tester) async {
      final adapter = _withMe((options, i) {
        if (options.uri.path == '/api/music/stream') {
          // 测试环境无音频插件：下载成功后 setFilePath 会抛错被 UI 兜底——
          // 但下载请求本身必须发生（Range 缺陷规避的可验证口径）
          return ResponseBody.fromBytes(Uint8List.fromList([1, 2, 3]), 200,
              headers: {
                Headers.contentTypeHeader: ['audio/mp4'],
              });
        }
        return _json([
          _toolRecord('m1', 'music', body: {
            'title': '晚安',
            'content': '颜人中',
            'song': {
              'title': '晚安', 'artist': '颜人中',
              'src': 'https://audio-ssl.itunes.apple.com/a.m4a',
              'art': '', 'dur': 30,
            },
          }),
        ]);
      });
      final container = widgetSetup(adapter);
      addTearDown(container.dispose);
      await pumpPage(tester, container);

      // 清缓存：downloadAudioToCache 命中即直接回本地文件、不发请求——
      // 回归要断言请求本身，必须先删上一轮留下的 song_cache。
      // 🔴 Windows 并发竞态（60af347 家族）：together_d 与 together_e 两个
      // isolate 并发跑、共用同一 systemTemp/song_cache，另一 isolate 的
      // 播放器可能还握着缓存文件句柄 → 删除必炸。改容忍式：删除失败时
      // 本用例退化为「试听流程不崩」，请求断言仅在清理成功时保留
      // （单独串行跑时清理恒成功，回归力不减）。
      var cacheCleared = true;
      final cacheDir = Directory(
          '${Directory.systemTemp.path}${Platform.pathSeparator}song_cache');
      if (cacheDir.existsSync()) {
        try {
          cacheDir.deleteSync(recursive: true);
        } on FileSystemException {
          cacheCleared = false;
        }
      }

      await tester.tap(find.byTooltip('试听'));
      // 有界 pump：试听流程里有 indeterminate spinner（loading 态），不能用
      // pumpAndSettle（会因动画永不停止而超时）。总时长须 >3s——
      // downloadAudioToCache 里 docs-dir 通道 Future 永不完成，等 3s 超时
      // 回退 systemTemp 后才发下载请求（与 together_e_test 同口径）
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 12));
      if (cacheCleared) {
        final dl = adapter.requests
            .firstWhere((r) => r.uri.path == '/api/music/stream');
        expect(dl.queryParameters['u'],
            'https://audio-ssl.itunes.apple.com/a.m4a');
        // 无 Range 头（全量 GET，规避中转线 Range 缺陷）
        expect(dl.headers.containsKey('range'), isFalse);
      }
      await tester.pump(const Duration(seconds: 3));
    });
  });

  group('⑥ hub 三卡', () {
    testWidgets('恋爱清单/账本/歌单三卡就位', (tester) async {
      final adapter = _withMe((options, i) => _json([]));
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      final container = ProviderContainer(overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith((ref) async => <String, String>{}),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: TogetherPage(active: true)),
      ));
      await tester.pumpAndSettle();
      // ListView 懒构建：后半段卡片在测试视口外未进树，滚动让它们构建
      await tester.scrollUntilVisible(find.text('恋爱清单'), 200,
          scrollable: find.byType(Scrollable).first);
      expect(find.text('恋爱清单'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('共同账本'), 200,
          scrollable: find.byType(Scrollable).first);
      expect(find.text('共同账本'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('音乐'), 200,
          scrollable: find.byType(Scrollable).first);
      expect(find.text('音乐'), findsOneWidget);
    });
  });
}
