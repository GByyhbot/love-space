import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:love_space/core/watch/watch_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/chat/chat_media.dart';
import 'package:love_space/core/watch/watch_api.dart';
import 'package:love_space/core/watch/watch_models.dart';
import 'package:love_space/features/watch/watch_browser_page.dart';

class _BrowserApi implements WatchApi {
  final requests = <String, Completer<List<AggregateSearchGroup>>>{};
  @override
  Future<WatchMediaDetail> hppDetail(String pluginId, String itemId) async =>
      const WatchMediaDetail(id: 'show', title: '连播测试', playlists: [
        WatchPlaylist(id: 'list', label: '正片', episodes: [
          WatchEpisode(id: 'e', index: 1, label: '选择第一集'),
        ]),
      ]);
  int catalogs = 0;
  bool failFirst = false;
  bool plugin = false;
  bool failHome = false;
  int calls = 0;
  @override
  Future<List<WatchHomeSection>> hppHome(String pluginId) async {
    calls++;
    if (failHome) {
      throw Exception('HTTP 403 https://example.org/?token=private');
    }
    return const [WatchHomeSection(id: 'first', title: '空栏目')];
  }

  @override
  Future<WatchSourceCatalog> getSources({bool refresh = false}) async {
    catalogs++;
    if (failFirst && catalogs == 1) throw Exception('目录暂时离线');
    if (plugin) {
      return const WatchSourceCatalog(
        plugins: [
          HppPlugin(id: 'demo', name: '测试源', caps: ['home']),
        ],
      );
    }
    return const WatchSourceCatalog();
  }

  @override
  Future<List<AlbumVideoItem>> albumVideos() async => const [];

  @override
  Future<List<AggregateSearchGroup>> aggregateSearch(
    String query, {
    String source = '',
  }) {
    return (requests[query] = Completer<List<AggregateSearchGroup>>()).future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _open(WidgetTester tester, _BrowserApi api) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        watchApiProvider.overrideWithValue(api),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith(
          (ref) async => const <String, String>{},
        ),
      ],
      child: const MaterialApp(home: WatchBrowserPage()),
    ),
  );
  await tester.pumpAndSettle();
}

class _SlowRoom extends WatchController {
  final gate = Completer<void>();
  int calls = 0;
  @override
  Future<void> playHppEpisode({
    required String pluginId,
    required WatchMediaDetail detail,
    required WatchPlaylist playlist,
    required WatchEpisode episode,
  }) {
    calls++;
    expect(episode.id, 'e');
    return gate.future;
  }
}

void main() {
  testWidgets('选集后立即回房间，播放迟到不影响再次打开的浏览页', (tester) async {
    final room = _SlowRoom();
    final api = _BrowserApi();
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => Consumer(builder: (_, ref, _) {
        ref.watch(watchControllerProvider);
        return const Scaffold(body: Text('播放房间'));
      })),
      GoRoute(path: '/browse', builder: (_, _) => const WatchBrowserPage()),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        watchControllerProvider.overrideWith(() => room),
        watchApiProvider.overrideWithValue(api),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await tester.pumpAndSettle();
    unawaited(router.push<void>('/browse'));
    await tester.pumpAndSettle();
    tester.widget<TextField>(find.byType(TextField)).onSubmitted!('片');
    api.requests['片']!.complete(const [
      AggregateSearchGroup(sourceType: 'hpp', key: 'demo', name: '片源', pluginId: 'demo',
          items: [WatchMediaItem(id: 'show', title: '测试影片')]),
    ]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试影片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择第一集'));
    await tester.pumpAndSettle();
    expect(room.calls, 1);
    expect(find.text('播放房间'), findsOneWidget);
    unawaited(router.push<void>('/browse'));
    await tester.pumpAndSettle();
    room.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(WatchBrowserPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('片源空栏目可重试，不显示无内容的标题', (tester) async {
    final api = _BrowserApi()..plugin = true;
    await _open(tester, api);
    expect(find.text('空栏目'), findsNothing);
    expect(find.textContaining('暂无内容'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(api.calls, 2);
  });
  testWidgets('首页异常展示阶段与状态，不泄露地址和令牌', (tester) async {
    final api = _BrowserApi()
      ..plugin = true
      ..failHome = true;
    await _open(tester, api);
    expect(find.textContaining('403'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(api.calls, 1);
  });
  testWidgets('旧搜索的迟到结果不能覆盖新搜索', (tester) async {
    final api = _BrowserApi();
    await _open(tester, api);
    final submit = tester
        .widget<TextField>(find.byType(TextField))
        .onSubmitted!;
    submit('旧');
    submit('新');
    api.requests['新']!.complete(const [
      AggregateSearchGroup(sourceType: 'hpp', key: 'new', name: '新片源'),
    ]);
    await tester.pumpAndSettle();
    api.requests['旧']!.complete([]);
    await tester.pumpAndSettle();
    expect(find.text('新片源'), findsOneWidget);
  });

  testWidgets('清空搜索后迟到的错误不能污染浏览页', (tester) async {
    final api = _BrowserApi();
    await _open(tester, api);
    final submit = tester
        .widget<TextField>(find.byType(TextField))
        .onSubmitted!;
    submit('旧');
    submit('');
    api.requests['旧']!.completeError(Exception('失效的查询'));
    await tester.pumpAndSettle();
    expect(find.text('空间相册里还没有视频'), findsOneWidget);
    expect(find.textContaining('失效的查询'), findsNothing);
  });

  testWidgets('目录失败时重试应重新拉取目录', (tester) async {
    final api = _BrowserApi()..failFirst = true;
    await _open(tester, api);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(api.catalogs, 2);
    expect(find.text('空间相册里还没有视频'), findsOneWidget);
  });
}
