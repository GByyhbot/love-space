import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:love_space/features/watch/watch_cover_image.dart';
import 'package:love_space/core/api/api_client.dart' show dioProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';
import 'package:love_space/core/chat/chat_media.dart';
import 'package:love_space/core/watch/watch_api.dart';
import 'package:love_space/core/watch/watch_controller.dart';
import 'package:love_space/core/watch/watch_health.dart';
import 'package:love_space/core/watch/watch_models.dart';
import 'package:love_space/core/watch/watch_probe.dart';

const plugin = HppPlugin(
  id: 'demo',
  name: 'test',
  caps: ['home', 'categories', 'catalog'],
);
const entry = WatchMediaItem(id: 'item', title: 'test');
const episode = WatchEpisode(id: 'ep', index: 1, label: 'one');
const playlist = WatchPlaylist(id: 'list', label: 'one', episodes: [episode]);
const detail = WatchMediaDetail(
  id: 'item',
  title: 'sample',
  playlists: [playlist],
);

class _Api implements WatchApi {
  final calls = <String>[];
  int writes = 0;
  @override
  Future<List<WatchHomeSection>> hppHome(String pluginId) async =>
      throw Exception('HTTP 403');
  @override
  Future<List<WatchCategory>> hppCategories(String pluginId) async => const [
    WatchCategory(id: 'a', label: '分类'),
  ];
  @override
  Future<({List<WatchMediaItem> items, String? next})> hppList(
    String pluginId, {
    String category = '',
    String section = '',
    String cursor = '',
  }) async {
    expect(category, 'a');
    return (items: const [entry], next: null);
  }

  @override
  Future<WatchMediaDetail> hppDetail(String pluginId, String itemId) async =>
      detail;
  @override
  Future<WatchPlaybackInfo> hppPlayback(
    String pluginId,
    String mediaId, {
    String playlistId = '',
    String episodeId = '',
    String serverId = '',
    String reason = '',
  }) async {
    calls.add('$reason/$serverId/$episodeId');
    return const WatchPlaybackInfo(
      streams: [
        WatchStreamOption(
          kind: 'media',
          serverId: 'line',
          format: 'hls',
          url: 'https://example.org/test?secret=bad',
          headers: {'Referer': 'OK'},
        ),
      ],
    );
  }

  @override
  Future<WatchState> putWatch(Map<String, dynamic> patch) async {
    writes++;
    return WatchState.fromJson(patch);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Player implements VideoPlayerController {
  _Player(this.fail);
  final bool fail;
  bool disposed = false;
  int played = 0;
  @override
  Future<void> initialize() async {
    if (fail) {
      throw Exception('Response code: 403 https://example.org/?secret=bad');
    }
  }

  @override
  VideoPlayerValue get value => const VideoPlayerValue(
    duration: Duration(minutes: 3),
    isInitialized: true,
  );
  @override
  Future<void> dispose() async {
    disposed = true;
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {}
  @override
  Future<void> seekTo(Duration position) async {}
  @override
  Future<void> play() async {
    played++;
  }

  @override
  void addListener(void Function() fn) {}
  @override
  void removeListener(void Function() fn) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DelayedRoom extends _Api {
  final positions = <num>[];
  final started = Completer<void>(), release = Completer<void>();
  @override
  Future<WatchState> putWatch(Map<String, dynamic> patch) async {
    if (!patch.containsKey('plugin_id')) {
      positions.add(patch['position'] as num);
      return const WatchState(sourceType: 'hpp', pluginId: 'b', itemId: 'item');
    }
    if (patch['plugin_id'] == 'a') {
      started.complete();
      await release.future;
    }
    return WatchState.fromJson(patch);
  }
}

class _Room366 extends _Api {
  WatchState remote = const WatchState();
  final episodes = <int>[];

  @override
  Future<WatchState> getWatch() async => remote;

  @override
  Future<bool> capyIsHls(String sid, String provider, String id, int episode,
      {bool fresh = false}) async {
    episodes.add(episode);
    return false;
  }
}

class _TickPlayer extends _Player {
  _TickPlayer() : super(false);
  void Function()? listener;
  bool completed = false;

  @override
  VideoPlayerValue get value => VideoPlayerValue(
    duration: const Duration(minutes: 3),
    position: const Duration(milliseconds: 179900),
    isInitialized: true,
    isCompleted: completed,
  );
  @override
  void addListener(void Function() fn) => listener = fn;
  @override
  void removeListener(void Function() fn) => listener = null;
}

void main() {
  group('3.6.6 连播与远端同步', () {
    late _Room366 api;
    late ProviderContainer scope;
    late WatchController room;
    late List<_TickPlayer> players;
    WatchRoomState read() => scope.read(watchControllerProvider);
    const eps = [
      WatchEpisode(id: 'a', label: '甲', index: 2),
      WatchEpisode(id: 'b', label: '乙', index: 5),
    ];
    const list = WatchPlaylist(id: 'l', label: '正片', episodes: eps);
    const show = WatchMediaDetail(id: 'i', title: '剧', playlists: [list]);
    Future<void> start() => room.playCapyEpisode(
      sid: 's', provider: 'p', detail: show, episode: 2,
    );

    setUp(() {
      api = _Room366();
      players = [];
      scope = ProviderContainer(overrides: [
        watchApiProvider.overrideWithValue(api),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith((ref) async => const <String, String>{}),
        watchVideoFactoryProvider.overrideWithValue(({
          required networkUri, required localPath, required headers, formatHint,
        }) async {
          final player = _TickPlayer();
          players.add(player);
          return player;
        }),
      ]);
      scope.listen(watchControllerProvider, (_, _) {});
      room = scope.read(watchControllerProvider.notifier);
    });
    tearDown(() => scope.dispose());

    test('不连续集号按目录前后跳转，首尾不发越界请求', () async {
      await start();
      expect(read().hasPrevEpisode, isFalse);
      await room.stepEpisode(-1);
      await room.stepEpisode(1);
      expect(read().currentEpisodeIdx, 1);
      expect(read().hasNextEpisode, isFalse);
      await room.stepEpisode(1);
      await room.stepEpisode(-1);
      expect(api.episodes, [2, 5, 2]);
      expect(api.writes, 3);
    });

    test('片尾暂停不跳集，完成事件才连播', () async {
      await start();
      final player = players.single;
      player.listener!();
      expect(api.writes, 1);
      final ready = Completer<void>();
      scope.listen(watchControllerProvider, (_, next) {
        if (!next.loading && next.currentEpisodeIdx == 1 && !ready.isCompleted) {
          ready.complete();
        }
      });
      player.completed = true;
      player.listener!();
      await ready.future.timeout(const Duration(seconds: 3));
      expect(api.episodes, [2, 5]);
      expect(player.disposed, isTrue);
    });

    test('同列表同步游标，换插件清空目录，切回最初片源仍重新挂载', () async {
      await room.playHppEpisode(pluginId: 'one', detail: show, playlist: list, episode: eps.first);
      api.remote = const WatchState(sourceType: 'hpp', pluginId: 'one',
          itemId: 'i', playlistId: 'l', episodeId: 'b');
      await room.syncFromServer();
      expect(read().currentEpisodeIdx, 1);
      expect(read().hasNextEpisode, isFalse);
      api.remote = const WatchState(sourceType: 'hpp', pluginId: 'two',
          itemId: 'i', playlistId: 'l', episodeId: 'a');
      await room.syncFromServer();
      expect(read().episodes, isEmpty);
      await room.stepEpisode(1);
      expect(api.writes, 1);
      api.remote = const WatchState(sourceType: 'hpp', pluginId: 'one',
          itemId: 'i', playlistId: 'l', episodeId: 'a');
      await room.syncFromServer();
      expect(players, hasLength(4));
      expect(players.take(3).every((p) => p.disposed), isTrue);
    });

    test('远端清空房间时释放旧播放器且不能继续切集', () async {
      await start();
      await room.syncFromServer();
      expect(players.single.disposed, isTrue);
      expect(read().controller, isNull);
      expect(read().episodes, isEmpty);
      expect(read().loading, isFalse);
    });

    test('等待加入时切线和重试均不自动播放', () async {
      api.remote = const WatchState(sourceType: 'hpp', pluginId: 'one',
          itemId: 'i', playlistId: 'l', episodeId: 'a', playing: true);
      await room.syncFromServer();
      await room.switchServer('line');
      await room.retryPlayback();
      expect(read().waitingJoin, isTrue);
      expect(players, hasLength(3));
      expect(players.every((p) => p.played == 0), isTrue);
    });
  });

  testWidgets('封面刷新失败保留重试，同一请求未结束时只刷新一次', (tester) async {
    final gate = Completer<String>();
    var calls = 0;
    await tester.pumpWidget(ProviderScope(child: MaterialApp(home: Scaffold(
      body: WatchCoverImage(
        item: entry, base: '', cookieHeaders: const {},
        refreshCover: () async {
          if (++calls == 1) return gate.future;
          return '';
        },
      ),
    ))));
    final retry = find.byTooltip('刷新封面');
    await tester.tap(retry);
    await tester.tap(retry);
    await tester.pump();
    expect(calls, 1);
    gate.completeError(Exception('offline'));
    await tester.pumpAndSettle();
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(retry, findsOneWidget);
  });

  test('旧选片回执晚到不抢回新片源', () async {
    final api = _DelayedRoom();
    final players = <_Player>[];
    final c = ProviderContainer(
      overrides: [
        watchApiProvider.overrideWithValue(api),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith(
          (ref) async => const <String, String>{},
        ),
        watchVideoFactoryProvider.overrideWithValue(({
          required networkUri,
          required localPath,
          required headers,
          formatHint,
        }) async {
          final p = _Player(false);
          players.add(p);
          return p;
        }),
      ],
    );
    addTearDown(c.dispose);
    final sub = c.listen(watchControllerProvider, (_, _) {});
    final h = c.read(watchControllerProvider.notifier);
    Future<void> pick(String id) => h.playHppEpisode(
      pluginId: id,
      detail: detail,
      playlist: playlist,
      episode: episode,
    );
    final old = pick('a');
    await api.started.future;
    await pick('b');
    api.release.complete();
    await old;
    expect(c.read(watchControllerProvider).remote.pluginId, 'b');
    expect(players, hasLength(1));
    expect(players.single.disposed, isFalse);
    await h.seekTo(10);
    await h.seekTo(32);
    await Future<void>.delayed(const Duration(milliseconds: 410));
    expect(api.positions, [32]);
    await h.seekTo(48);
    await h.playLocalVideo('local.mp4', '本机');
    expect(c.read(watchControllerProvider).remote.hasRemoteSource, isFalse);
    expect(players.first.disposed, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 410));
    expect(api.positions, [32]);
    sub.close();
    await c.pump();
    expect(players.last.disposed, isTrue);
  });

  test('旧后端 404 回退原流，诊断提示升级，超时与故障不当作 404', () async {
    final dio = Dio();
    var status = 404;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.reject(
            DioException(
              requestOptions: options,
              response: Response<dynamic>(
                requestOptions: options,
                statusCode: status,
              ),
              type: DioExceptionType.badResponse,
            ),
          );
        },
      ),
    );
    final c = ProviderContainer(
      overrides: [dioProvider.overrideWith((ref) async => dio)],
    );
    addTearDown(c.dispose);
    final api = c.read(watchApiProvider);
    expect(await api.capyIsHls('s', 'p', 'a', 1), isFalse);
    await expectLater(
      api.checkCapy(const CapyProvider(key: 's:p', id: 'p', name: 'demo')),
      throwsA(isA<CapyCheckUnavailable>()),
    );
    status = 502;
    await expectLater(
      api.capyIsHls('s', 'p', 'a', 1),
      throwsA(isA<DioException>()),
    );
  });

  test('房间进度、集数和片源健康度兼容数字字符串', () {
    final st = WatchState.fromJson({
      'position': '12.5',
      'episode_index': '4',
      'rate': 'NaN',
      'duration': 'Infinity',
    });
    expect(st.position, 12.5);
    expect(st.episodeIndex, 4);
    expect(st.rate, 1);
    expect(st.duration, 0);
    expect(WatchSourceHealth.fromJson({'ms': '180'}).ms, 180);
  });

  test('排序按实际播放次数、成功时间和探测结果独立计算', () {
    final h = WatchHealth();
    h.record('a', '播放', '已启动', 20, ok: true, played: true);
    h.record('b', '播放探测', '通过', 20, ok: true);
    h.record('c', '播放', '失败', 20, ok: false);
    h.sort = SourceSort.frequent;
    expect(h.rank('a'), 1);
    expect(h.rank('b'), 0);
    h.sort = SourceSort.recent;
    expect(h.rank('a'), greaterThan(h.rank('b')));
    h.sort = SourceSort.available;
    expect(h.rank('b'), greaterThan(h.rank('unknown')));
    expect(h.rank('unknown'), greaterThan(h.rank('c')));
  });

  test('瞬态错误最多重试一次，拒绝访问和解码错误不重试', () async {
    var count = 0;
    await expectLater(
      retryRead<int>(() async {
        count++;
        throw TimeoutException('private');
      }, () => true),
      throwsA(isA<TimeoutException>()),
    );
    expect(count, 2);
    expect(sourceIssue('HTTP 403 password').retry, isFalse);
    expect(sourceIssue('MediaCodec failed').refresh, isFalse);
    expect(sourceIssue('SSLHandshakeException').message, contains('安全连接'));
    expect(
      sourceIssue(const WatchApiException('服务端播放地址无效')).message,
      '服务端播放地址无效',
    );
    expect(
      sourceIssue(const WatchApiException('bad https://x.org/?token=1'))
          .message,
      isNot(contains('token')),
    );
    expect(sourceIssue('HTTP 502 token=abc').message, isNot(contains('abc')));
    expect(
      capySummary({'片单': '3 条', '诊断': 'https://private', 'secret': 'bad'}),
      {'片单': '3 条', '诊断': '未识别的结果'},
    );
  });
  test('诊断通过分类回退取第一集，播放器不播放，释放且不写入房间', () async {
    final api = _Api();
    final player = _Player(false);
    final health = WatchHealth()..sort = SourceSort.available;
    final report = await probeHpp(
      api: api,
      plugin: plugin,
      health: health,
      active: () => true,
      proxySession: () => throw StateError('not allowed'),
      factory:
          ({
            required networkUri,
            required localPath,
            required headers,
            formatHint,
          }) async {
            expect(headers, {'Referer': 'OK'});
            expect(formatHint, VideoFormat.hls);
            return player;
          },
    );
    expect(report.keys, ['片单', '详情', '解析', '播放探测']);
    expect(report['片单'], contains('403'));
    expect(report.toString(), isNot(contains('secret')));
    expect(player.disposed, isTrue);
    expect(player.played, 0);
    expect(api.writes, 0);
    expect(health.rank('hpp:demo'), greaterThan(health.rank('hpp:unknown')));
    health.sort = SourceSort.frequent;
    expect(health.rank('hpp:demo'), 0);
  });
  test('HPP 初始化过期刷新一次，重试沿用原集和线路，失败后释放播放器', () async {
    final api = _Api();
    final players = <_Player>[];
    final c = ProviderContainer(
      overrides: [
        watchApiProvider.overrideWithValue(api),
        chatBaseProvider.overrideWith((ref) async => 'https://test.local'),
        mediaCookieHeadersProvider.overrideWith(
          (ref) async => const {'Cookie': 'room'},
        ),
        watchVideoFactoryProvider.overrideWithValue(({
          required networkUri,
          required localPath,
          required headers,
          formatHint,
        }) async {
          expect(headers.containsKey('Cookie'), isFalse);
          final player = _Player(true);
          players.add(player);
          return player;
        }),
      ],
    );
    addTearDown(c.dispose);
    final h = c.read(watchControllerProvider.notifier);
    await h.playHppEpisode(
      pluginId: 'demo',
      detail: detail,
      playlist: playlist,
      episode: episode,
    );
    expect(api.calls, ['//ep', 'refresh/line/ep']);
    expect(c.read(watchControllerProvider).error, contains('403'));
    expect(c.read(watchControllerProvider).error, isNot(contains('secret')));
    await h.retryPlayback();
    expect(api.calls, ['//ep', 'refresh/line/ep', 'refresh/line/ep']);
    expect(api.writes, 1);
    expect(players.every((v) => v.disposed), isTrue);
  });
}
