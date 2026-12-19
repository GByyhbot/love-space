import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/features/timeline/memories_page.dart';

class _Adapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  bool fail = false;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream,
      Future<void>? cancelFuture) async {
    requests.add(options);
    final q = options.queryParameters;
    if (options.path.endsWith('/stories')) {
      final month = q['month'] ?? '2024-02';
      final payload = {
        'month': month, 'months': ['2024-02', '2024-01'],
        'images': [], 'trips': [],
        'chapters': [
          for (final d in ['01', '02'])
            {
              'date': '$month-$d', 'title': '故事 $d', 'summary': '1 条动态',
              'quote': '春天', 'moods': [], 'places': [], 'pictures': [],
            },
        ],
      };
      return ResponseBody.fromString(jsonEncode(payload), fail ? 500 : 200,
          headers: {Headers.contentTypeHeader: ['application/json']});
    }
    if (options.path.endsWith('/annual')) {
      final year = q['year'] ?? 2024;
      final payload = {
        'year': year, 'years': [2024, 2023],
        'days': year == 2024 ? 2 : 1, 'both_days': 1,
        'months': [1, if (year == 2024) 1 else 0, ...List.filled(10, 0)],
        'posts': 1, 'photos': 2, 'moods': 1, 'anniversaries': 0,
        'top_moods': [{'emoji': '🥰', 'count': 1}],
        'journeys': [
          {'id': 't1', 'title': '旅行', 'date': '$year-01-01', 'visits': 2, 'photos': 2},
        ],
        'visits': 2, 'top_places': [{'name': '海边', 'count': 2}],
        'highlight': null,
      };
      return ResponseBody.fromString(jsonEncode(payload), fail ? 500 : 200,
          headers: {Headers.contentTypeHeader: ['application/json']});
    }
    final more = q.containsKey('before');
    final result = q.containsKey('day')
        ? {'items': [], 'next': null}
        : {
            'months': ['2024-02', '2024-01'],
            'places': ['海边'],
            'total': 2,
            'days': [
              {
                'date': more ? '2024-01-01' : '2024-02-29',
                'title': more ? '元旦' : '第一次旅行',
                'summary': '1 段旅记 · 1 条动态',
                'quote': '一起去看海',
                'moods': ['🥰'],
                'places': ['海边'],
                'covers': [],
              }
            ],
            'next': more ? null : '2024-02-29',
          };
    return ResponseBody.fromString(jsonEncode(fail ? {} : result), fail ? 500 : 200,
        headers: {Headers.contentTypeHeader: ['application/json']});
  }
}

void main() {
  Future<void> open(WidgetTester tester, _Adapter adapter) async {
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))..httpClientAdapter = adapter;
    await tester.pumpWidget(ProviderScope(
      retry: (_, _) => null,
      overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        sseEventsProvider.overrideWith((ref) => const Stream<SseEvent>.empty()),
      ],
      child: const MaterialApp(home: MemoriesPage()),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('回忆卡片翻页和按日回看', (tester) async {
    final adapter = _Adapter();
    await open(tester, adapter);
    expect(find.text('第一次旅行'), findsOneWidget);
    await tester.tap(find.text('查看更多'));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters['before'], '2024-02-29');
    expect(find.text('元旦'), findsOneWidget);
    expect(find.text('第一次旅行'), findsOneWidget);
    await tester.tap(find.text('第一次旅行'));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters, {'day': '2024-02-29'});
    expect(find.text('这一天的记录已删除或不再共享'), findsOneWidget);
  });

  testWidgets('重试与月份、地点组合筛选', (tester) async {
    final adapter = _Adapter()..fail = true;
    await open(tester, adapter);
    adapter.fail = false;
    await tester.tap(find.text('暂时无法读取回忆，点此重试'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部月份'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2024-02'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅记地点'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('selection-海边')));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters, {'month': '2024-02', 'place': '海边'});
  });

  testWidgets('年度回忆按年切换，按月回看不带上一次筛选条件', (tester) async {
    final adapter = _Adapter();
    await open(tester, adapter);
    await tester.tap(find.byTooltip('双人年度回忆'));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.path, '/api/memories/annual');
    expect(find.text('2 天回忆'), findsOneWidget);
    expect(find.text('1 段旅记 · 到访 2 次'), findsOneWidget);
    await tester.tap(find.text('2024 年 ▾'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('selection-2023')));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters, {'year': 2023});
    expect(find.text('1 天回忆'), findsOneWidget);
    await tester.ensureVisible(find.text('1 月'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1 月'));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters, {'month': '2023-01'});
  });

  testWidgets('年度回忆失败可重试', (tester) async {
    final adapter = _Adapter();
    await open(tester, adapter);
    adapter.fail = true;
    await tester.tap(find.byTooltip('双人年度回忆'));
    await tester.pumpAndSettle();
    adapter.fail = false;
    await tester.tap(find.text('暂时无法读取年度回忆，点此重试'));
    await tester.pumpAndSettle();
    expect(find.text('2 天回忆'), findsOneWidget);
  });

  testWidgets('故事滑动、切换自动相册保留日期、回看原记录', (tester) async {
    final adapter = _Adapter();
    await open(tester, adapter);
    await tester.tap(find.byTooltip('回忆故事与自动相册'));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.path, '/api/memories/stories');
    expect(find.text('故事 01'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-650, 0));
    await tester.pumpAndSettle();
    expect(find.text('第 2 / 2 天'), findsOneWidget);
    await tester.tap(find.text('自动相册'));
    await tester.pumpAndSettle();
    expect(find.text('这个月还没有共享照片'), findsOneWidget);
    await tester.tap(find.text('看故事'));
    await tester.pumpAndSettle();
    expect(find.text('故事 02'), findsOneWidget);
    await tester.tap(find.text('回看这一天'));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters, {'day': '2024-02-02'});
  });

  testWidgets('故事读取失败可重试，切月后从第一天开始', (tester) async {
    final adapter = _Adapter();
    await open(tester, adapter);
    adapter.fail = true;
    await tester.tap(find.byTooltip('回忆故事与自动相册'));
    await tester.pumpAndSettle();
    adapter.fail = false;
    await tester.tap(find.text('暂时无法读取故事，点此重试'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('下一天'));
    await tester.pumpAndSettle();
    expect(find.text('故事 02'), findsOneWidget);
    await tester.tap(find.text('2024-02'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('selection-2024-01')));
    await tester.pumpAndSettle();
    expect(adapter.requests.last.queryParameters, {'month': '2024-01'});
    expect(find.text('故事 01'), findsOneWidget);
  });
}
