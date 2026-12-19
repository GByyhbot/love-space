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
}
