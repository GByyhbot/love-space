import 'dart:async';

import 'package:dio/dio.dart';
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

void main() {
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
