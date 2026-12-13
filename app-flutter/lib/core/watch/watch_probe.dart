import 'package:video_player/video_player.dart';

import 'watch_api.dart';
import 'watch_controller.dart' show WatchVideoFactory;
import 'watch_health.dart';
import 'watch_models.dart';

/// Explicit user probe. No room writes, no play(), no storage of media or cookies.
Future<Map<String, String>> probeHpp({
  required WatchApi api,
  required HppPlugin plugin,
  required WatchHealth health,
  required WatchVideoFactory factory,
  required bool Function() active,
  required Future<({String base, Map<String, String> headers})> Function()
  proxySession,
}) async {
  final key = 'hpp:${plugin.id}';
  final report = <String, String>{};
  final clock = Stopwatch()..start();
  var stage = '片单';
  void finish(String message, {bool? ok}) {
    final ms = clock.elapsedMilliseconds;
    report[stage] = '$message · $ms ms';
    health.record(key, stage, message, ms, ok: ok);
    clock.reset();
  }

  VideoPlayerController? player;
  try {
    final feed = await loadHppFeed(api, plugin, active);
    if (!active()) return report;
    final items = [...feed.sections.expand((s) => s.items), ...feed.items];
    if (items.isEmpty) {
      finish(feed.warning ?? '暂无内容');
      return report;
    }
    finish(['${items.length} 条', ?feed.warning].join(' · '));
    stage = '详情';
    final detail = await api.hppDetail(plugin.id, items.first.id);
    if (!active()) return report;
    final list = detail.playlists
        .where((p) => p.episodes.isNotEmpty)
        .firstOrNull;
    if (list == null) {
      finish('没有可播放分集');
      return report;
    }
    finish('${list.episodes.length} 集');
    stage = '解析';
    final info = await api.hppPlayback(
      plugin.id,
      detail.id,
      playlistId: list.id,
      episodeId: list.episodes.first.id,
      reason: 'refresh',
    );
    if (!active()) return report;
    final source = info.streams
        .where(
          (s) =>
              s.kind == 'media' && (s.url.isNotEmpty || s.proxyUrl.isNotEmpty),
        )
        .firstOrNull;
    if (source == null) {
      finish('没有可用播放地址', ok: false);
      return report;
    }
    final hls = source.format.toLowerCase() == 'hls';
    Uri uri;
    Map<String, String> headers;
    if (source.url.isNotEmpty) {
      uri = Uri.parse(source.url);
      headers = source.headers;
    } else if (source.proxyUrl.startsWith('/api/watch/stream?')) {
      final session = await proxySession();
      if (!active()) return report;
      uri = Uri.parse(session.base + source.proxyUrl);
      headers = session.headers;
    } else {
      finish('播放地址格式无效', ok: false);
      return report;
    }
    finish(hls ? 'HLS' : '已取得地址');
    stage = '播放探测';
    player = await factory(
      networkUri: uri,
      localPath: null,
      headers: headers,
      formatHint: hls ? VideoFormat.hls : null,
    );
    if (!active()) return report;
    await player.initialize().timeout(const Duration(seconds: 20));
    if (!active()) return report;
    if (player.value.hasError) {
      throw sourceIssue(player.value.errorDescription ?? '');
    }
    finish('播放器已就绪', ok: true);
  } catch (e) {
    if (active()) {
      finish(sourceIssue(e).message, ok: stage == '播放探测' ? false : null);
    }
  } finally {
    await player?.dispose();
  }
  return report;
}

Map<String, String> capySummary(Map<String, String> data) {
  final label = RegExp(
    r'^(线路|服务连接|片单|封面（服务端）|详情|解析方式|播放探测|主列表|子列表或首片 [1-4]|首片|诊断)$',
  );
  final value = RegExp(
    r'^(直连|代理|通过|无封面|请求失败|二次解析优先|直接地址|直连媒体流|HLS|首片有数据|内容异常|空列表|列表通过|超出诊断层数|超时|HTTP \d{3}(，非图片)?|\d+ [条集])$',
  );
  return {
    for (final e in data.entries)
      if (label.hasMatch(e.key))
        e.key: value.hasMatch(e.value) ? e.value : '未识别的结果',
  };
}
