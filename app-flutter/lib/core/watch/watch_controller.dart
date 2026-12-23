/// 一起看同步播放器控制器（事件触发式同步 + 自动刷新流 + 自动下一集）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../api/api_client.dart' show sessionScopeProvider;
import '../audio/song_playback.dart';
import '../chat/chat_media.dart';
import 'watch_api.dart';
import 'watch_health.dart';
import 'watch_models.dart';

typedef WatchVideoFactory = Future<VideoPlayerController> Function({
  required Uri? networkUri,
  required String? localPath,
  required Map<String, String> headers,
  VideoFormat? formatHint,
});

Future<VideoPlayerController> _defaultVideoFactory({
  required Uri? networkUri,
  required String? localPath,
  required Map<String, String> headers,
  VideoFormat? formatHint,
}) async {
  if (localPath != null && localPath.isNotEmpty) {
    return VideoPlayerController.file(File(localPath));
  }
  return VideoPlayerController.networkUrl(networkUri!, httpHeaders: headers, formatHint: formatHint);
}

final watchVideoFactoryProvider = Provider<WatchVideoFactory>((ref) => _defaultVideoFactory);

class WatchRoomState {
  const WatchRoomState({
    this.remote = const WatchState(),
    this.controller,
    this.loading = false,
    this.error,
    this.waitingJoin = false,
    this.playbackRate = 1.0,
    this.localPath,
    this.localTitle = '',
    this.episodes = const [],
    this.currentEpisodeIdx = -1,
    this.servers = const [],
    this.currentServerId = '',
    this.refreshAttempted = false,
  });

  final WatchState remote;
  final VideoPlayerController? controller;
  final bool loading;
  final String? error;
  final bool waitingJoin;
  final double playbackRate;
  final String? localPath;
  final String localTitle;
  final List<WatchEpisode> episodes;
  final int currentEpisodeIdx;
  final List<WatchServerOption> servers;
  final String currentServerId;
  final bool refreshAttempted;

  bool get isLocal => localPath != null && localPath!.isNotEmpty;

  String get displayTitle {
    if (isLocal) return localTitle.isNotEmpty ? localTitle : '本地视频';
    return remote.displayName;
  }

  bool get hasEpisodeCursor =>
      currentEpisodeIdx >= 0 && currentEpisodeIdx < episodes.length;

  bool get hasPrevEpisode => hasEpisodeCursor
      ? currentEpisodeIdx > 0
      : remote.sourceType == 'capy' && episodes.isEmpty && remote.dramaEp > 1;

  bool get hasNextEpisode => hasEpisodeCursor
      ? currentEpisodeIdx + 1 < episodes.length
      : remote.sourceType == 'capy' && episodes.isEmpty && remote.dramaId.isNotEmpty;

  // 同一部剧的远端换集复用目录，跨片、跨插件或跨播放列表时丢弃旧目录。
  WatchRoomState follow(WatchState next, {required bool waiting}) {
    final sameList = remote.sourceType == next.sourceType &&
        ((next.sourceType == 'hpp' &&
                remote.pluginId == next.pluginId &&
                remote.itemId == next.itemId &&
                remote.playlistId == next.playlistId) ||
            (next.sourceType == 'capy' &&
                remote.dramaSrc == next.dramaSrc &&
                remote.dramaProvider == next.dramaProvider &&
                remote.dramaId == next.dramaId));
    final list = sameList ? episodes : const <WatchEpisode>[];
    return copyWith(
      remote: next,
      waitingJoin: waiting,
      episodes: list,
      currentEpisodeIdx: list.indexWhere((ep) => next.sourceType == 'hpp'
          ? ep.id == next.episodeId
          : ep.index == next.dramaEp),
      servers: const [],
      currentServerId: '',
    );
  }

  WatchRoomState copyWith({
    WatchState? remote,
    VideoPlayerController? controller,
    bool clearController = false,
    bool? loading,
    String? error,
    bool clearError = false,
    bool? waitingJoin,
    double? playbackRate,
    String? localPath,
    bool clearLocal = false,
    String? localTitle,
    List<WatchEpisode>? episodes,
    int? currentEpisodeIdx,
    List<WatchServerOption>? servers,
    String? currentServerId,
    bool? refreshAttempted,
  }) =>
      WatchRoomState(
        remote: remote ?? this.remote,
        controller: clearController ? null : (controller ?? this.controller),
        loading: loading ?? this.loading,
        error: clearError ? null : (error ?? this.error),
        waitingJoin: waitingJoin ?? this.waitingJoin,
        playbackRate: playbackRate ?? this.playbackRate,
        localPath: clearLocal ? null : (localPath ?? this.localPath),
        localTitle: clearLocal ? '' : (localTitle ?? this.localTitle),
        episodes: episodes ?? this.episodes,
        currentEpisodeIdx: currentEpisodeIdx ?? this.currentEpisodeIdx,
        servers: servers ?? this.servers,
        currentServerId: currentServerId ?? this.currentServerId,
        refreshAttempted: refreshAttempted ?? this.refreshAttempted,
      );
}

class WatchController extends Notifier<WatchRoomState> {
  DateTime _muteUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _firstSync = true;
  int _srcSeq = 0;
  int _syncSeq = 0;
  int _writeSeq = 0;
  bool _selecting = false;
  Timer? _pushTimer;
  bool _advancingEpisode = false;
  VideoPlayerController? _boundController;

  @override
  WatchRoomState build() {
    ref.watch(sessionScopeProvider);
    _firstSync = true;
    _advancingEpisode = false;
    _muteUntil = DateTime.fromMillisecondsSinceEpoch(0);
    ref.onDispose(_teardown);
    return const WatchRoomState();
  }

  int _changeSource() {
    ++_syncSeq;
    ++_writeSeq;
    _selecting = false;
    _pushTimer?.cancel();
    return ++_srcSeq;
  }

  int _beginSelection() {
    final seq = _changeSource();
    _selecting = true;
    _disposeController();
    state = state.copyWith(clearController: true, clearLocal: true,
        loading: true, clearError: true, servers: const [], currentServerId: '');
    return seq;
  }

  void _teardown() {
    _changeSource();
    final c = _boundController;
    _boundController = null;
    if (c != null) {
      c.removeListener(_onVideoTick);
      c.dispose();
    }
  }

  void _mute(int ms) {
    final target = DateTime.now().add(Duration(milliseconds: ms));
    if (target.isAfter(_muteUntil)) _muteUntil = target;
  }

  bool get _isMuted => DateTime.now().isBefore(_muteUntil);

  void _disposeController() {
    final c = _boundController ?? state.controller;
    _boundController = null;
    if (c != null) {
      c.removeListener(_onVideoTick);
      c.dispose();
    }
  }

  Future<void> syncFromServer({bool initial = false}) async {
    if (_selecting || state.isLocal) return;
    final request = ++_syncSeq;
    try {
      final st = await ref.read(watchApiProvider).getWatch();
      if (request != _syncSeq) return;
      final wasFirst = initial || _firstSync;
      _firstSync = false;

      if (!st.hasRemoteSource) {
        if (state.remote.hasRemoteSource || _boundController != null) {
          _changeSource();
          _disposeController();
        }
        state = WatchRoomState(remote: st, playbackRate: state.playbackRate);
        return;
      }

      if (st.sourceKey != state.remote.sourceKey) {
        final waiting = st.playing && (wasFirst || state.waitingJoin);
        state = state.follow(st, waiting: waiting);
        await _mountFromState(st, autoplay: st.playing && !waiting);
        return;
      }
      state = state.copyWith(remote: st);

      final vc = state.controller;
      if (vc == null || !vc.value.isInitialized || _isMuted) return;

      final curSec = vc.value.position.inMilliseconds / 1000.0;
      if ((curSec - st.position).abs() > 1.8 && !state.waitingJoin) {
        _mute(900);
        await vc.seekTo(Duration(milliseconds: (st.position * 1000).round()));
      }
      if (request != _syncSeq) return;
      if (!state.waitingJoin) {
        if (st.playing && !vc.value.isPlaying) {
          _mute(700);
          await _stopMusic();
          if (request != _syncSeq) return;
          await vc.play();
        } else if (!st.playing && vc.value.isPlaying) {
          _mute(700);
          await vc.pause();
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[watch] sync error: ${e.runtimeType}');
    }
  }

  Future<void> _stopMusic() async {
    try {
      await ref.read(songPlaybackProvider.notifier).stop();
    } catch (_) {}
  }

  Future<void> _mountFromState(
    WatchState st, {
    required bool autoplay,
    String serverId = '',
    String reason = '',
  }) async {
    final seq = _changeSource();
    _disposeController();
    state = state.copyWith(
      clearController: true,
      clearLocal: true,
      loading: true,
      clearError: true,
      refreshAttempted: reason == 'refresh',
    );
    final health = ref.read(watchHealthProvider);
    final key = watchKey(st);
    final timer = Stopwatch()..start();
    var stage = '解析';
    var activeServer = serverId;
    var servers = serverId.isEmpty ? const <WatchServerOption>[] : state.servers;
    try {
      final base = await ref.read(chatBaseProvider.future);
      if (seq != _srcSeq) return;
      final cookieHeaders = await ref.read(mediaCookieHeadersProvider.future);
      Uri? targetUri;
      VideoFormat? formatHint;
      Map<String, String> playHeaders = cookieHeaders;
      if (seq != _srcSeq) return;

      if (st.media.isNotEmpty) {
        targetUri = Uri.parse(mediaUrl(base, st.media));
      } else if (st.pluginId.isNotEmpty && st.itemId.isNotEmpty) {
        final pb = await ref.read(watchApiProvider).hppPlayback(
              st.pluginId,
              st.itemId,
              playlistId: st.playlistId,
              episodeId: st.episodeId,
              serverId: serverId,
              reason: reason,
            );
        if (seq != _srcSeq) return;
        if (pb.servers.isNotEmpty) servers = pb.servers;
        if (servers.isNotEmpty) state = state.copyWith(servers: servers);
        final mediaStreams = pb.streams
            .where((s) => s.kind == 'media' && (s.url.isNotEmpty || s.proxyUrl.isNotEmpty))
            .toList();
        if (mediaStreams.isEmpty) {
          health.record(key, stage, '没有可播放地址', timer.elapsedMilliseconds, ok: false);
          final ext = pb.streams.where((s) => s.externalUrl.isNotEmpty).toList();
          state = state.copyWith(
            loading: false,
            servers: servers,
            currentServerId: activeServer,
            error: ext.isNotEmpty ? '该集仅支持外部地址打开' : '暂无可用播放线路',
          );
          return;
        }
        final chosen = activeServer.isNotEmpty
            ? mediaStreams.firstWhere(
                (s) => s.serverId == activeServer,
                orElse: () => mediaStreams.first,
              )
            : mediaStreams.first;
        if (chosen.serverId.isNotEmpty) activeServer = chosen.serverId;
        if (chosen.format.toLowerCase() == 'hls') formatHint = VideoFormat.hls;
        if (chosen.url.isNotEmpty) {
          // 手机本地解析出的直链直接经系统网络栈（自动走手机 VPN/代理）播放，绝不携带服务端 Cookie
          targetUri = Uri.parse(chosen.url);
          playHeaders = chosen.headers;
        } else {
          if (!chosen.proxyUrl.startsWith('/api/watch/stream?')) {
            throw const WatchApiException('服务端播放地址无效');
          }
          targetUri = Uri.parse('$base${chosen.proxyUrl}');
        }
      } else if (st.dramaId.isNotEmpty) {
        final ep = st.dramaEp > 0 ? st.dramaEp : 1;
        final hls = await ref.read(watchApiProvider).capyIsHls(
              st.dramaSrc, st.dramaProvider, st.dramaId, ep,
              fresh: reason == 'refresh',
            );
        if (seq != _srcSeq) return;
        if (hls) formatHint = VideoFormat.hls;
        targetUri = Uri.parse(
          '$base/api/dramas/${st.dramaSrc}/${st.dramaProvider}/${Uri.encodeComponent(st.dramaId)}/stream/$ep',
        );
      }

      if (targetUri == null) {
        state = state.copyWith(loading: false);
        return;
      }

      health.record(key, stage, formatHint == VideoFormat.hls ? 'HLS' : '已取得地址', timer.elapsedMilliseconds);
      timer.reset();
      stage = '播放';
      final factory = ref.read(watchVideoFactoryProvider);
      final vc = await factory(networkUri: targetUri, localPath: null, headers: playHeaders, formatHint: formatHint);
      if (seq != _srcSeq) {
        await vc.dispose();
        return;
      }
      _boundController = vc;
      await vc.initialize().timeout(const Duration(seconds: 25));
      if (seq != _srcSeq) return;
      if (vc.value.hasError) throw sourceIssue(vc.value.errorDescription ?? '');
      await vc.setPlaybackSpeed(state.playbackRate);
      if (seq != _srcSeq) return;
      if (st.position > 0.5) {
        _mute(1000);
        await vc.seekTo(Duration(milliseconds: (st.position * 1000).round()));
        if (seq != _srcSeq) return;
      }
      if (autoplay) {
        _mute(800);
        await _stopMusic();
        if (seq != _srcSeq) return;
        await vc.play();
        if (seq != _srcSeq) return;
      }
      if (vc.value.hasError) throw sourceIssue(vc.value.errorDescription ?? '');
      vc.addListener(_onVideoTick);
      health.record(key, stage, autoplay ? '已启动' : '已就绪', timer.elapsedMilliseconds,
          ok: true, played: autoplay && reason != 'refresh');
      state = state.copyWith(
        controller: vc,
        loading: false,
        servers: servers,
        currentServerId: activeServer,
      );
    } catch (e) {
      if (seq != _srcSeq) return;
      final issue = sourceIssue(e);
      health.record(key, stage, issue.message, timer.elapsedMilliseconds, ok: false);
      if (reason != 'refresh' && key.isNotEmpty &&
          (issue.retry || (stage == '播放' && issue.refresh))) {
        if (issue.retry) await Future<void>.delayed(const Duration(milliseconds: 450));
        if (seq != _srcSeq) return;
        await _mountFromState(st, autoplay: autoplay, serverId: activeServer, reason: 'refresh');
        return;
      }
      _disposeController();
      state = state.copyWith(
        loading: false,
        clearController: true,
        currentServerId: activeServer,
        remote: state.remote.sourceKey == st.sourceKey ? state.remote.copyWithPos(st.position) : null,
        servers: servers,
        error: '$stage：${issue.message}',
      );
    }
  }

  void _onVideoTick() {
    final vc = state.controller;
    if (vc == null || vc != _boundController) return;
    final val = vc.value;
    if (val.hasError) {
      vc.removeListener(_onVideoTick);
      final key = state.isLocal ? '' : watchKey(state.remote);
      final issue = sourceIssue(val.errorDescription ?? '');
      ref.read(watchHealthProvider).record(key, '播放中断', issue.message, null, ok: false);
      if (key.isNotEmpty && !state.refreshAttempted && (issue.retry || issue.refresh)) {
        unawaited(_mountFromState(
          state.remote.copyWithPos(val.position.inMilliseconds / 1000.0),
          autoplay: !state.waitingJoin && state.remote.playing,
          serverId: state.currentServerId,
          reason: 'refresh',
        ));
      } else {
        state = state.copyWith(error: '播放中断：${issue.message}');
      }
      return;
    }
    if (val.isInitialized &&
        !_advancingEpisode &&
        val.isCompleted &&
        !state.waitingJoin &&
        state.hasEpisodeCursor &&
        state.hasNextEpisode) {
      _advancingEpisode = true;
      unawaited(stepEpisode(1).whenComplete(() => _advancingEpisode = false));
    }
  }

  Future<void> playAlbumVideo(AlbumVideoItem video) async {
    final next = WatchState(
      sourceType: 'media',
      media: video.id,
      title: video.name,
      duration: video.duration,
      playing: true,
      position: 0,
    );
    final selection = _beginSelection();
    _mute(1200);
    state = state.copyWith(remote: next, waitingJoin: false, episodes: const [], currentEpisodeIdx: -1);
    await _pushState({
      'source_type': 'media',
      'media': video.id,
      'title': video.name,
      'position': 0,
      'duration': video.duration,
      'playing': true,
    }, immediate: true);
    if (selection != _srcSeq) return;
    await _mountFromState(next, autoplay: true);
  }

  Future<void> playLocalVideo(String path, String title) async {
    final seq = _changeSource();
    _disposeController();
    state = state.copyWith(
      clearController: true,
      loading: true,
      clearError: true,
      waitingJoin: false,
      remote: const WatchState(),
      servers: const [],
      currentServerId: '',
      localPath: path,
      localTitle: title,
      episodes: const [],
      currentEpisodeIdx: -1,
    );
    try {
      final factory = ref.read(watchVideoFactoryProvider);
      final vc = await factory(networkUri: null, localPath: path, headers: const {});
      if (seq != _srcSeq) {
        await vc.dispose();
        return;
      }
      _boundController = vc;
      await vc.initialize().timeout(const Duration(seconds: 25));
      if (seq != _srcSeq) return;
      await vc.setPlaybackSpeed(state.playbackRate);
      if (seq != _srcSeq) return;
      await _stopMusic();
      if (seq != _srcSeq) return;
      await vc.play();
      if (seq != _srcSeq) return;
      vc.addListener(_onVideoTick);
      state = state.copyWith(controller: vc, loading: false);
    } catch (e) {
      if (seq != _srcSeq) return;
      _disposeController();
      state = state.copyWith(loading: false, error: '本机视频打不开');
    }
  }

  Future<void> playHppEpisode({
    required String pluginId,
    required WatchMediaDetail detail,
    required WatchPlaylist playlist,
    required WatchEpisode episode,
  }) async {
    final idx = playlist.episodes.indexWhere((e) => e.id == episode.id);
    final next = WatchState(
      sourceType: 'hpp',
      pluginId: pluginId,
      itemId: detail.id,
      playlistId: playlist.id,
      episodeId: episode.id,
      episodeLabel: episode.label,
      episodeIndex: episode.index,
      title: detail.title,
      cover: detail.cover,
      playing: true,
      position: 0,
    );
    final selection = _beginSelection();
    _mute(1200);
    state = state.copyWith(
      remote: next,
      waitingJoin: false,
      episodes: playlist.episodes,
      currentEpisodeIdx: idx,
      servers: const [],
      currentServerId: '',
    );
    await _pushState({
      'source_type': 'hpp',
      'plugin_id': pluginId,
      'item_id': detail.id,
      'playlist_id': playlist.id,
      'episode_id': episode.id,
      'episode_label': episode.label,
      'episode_index': episode.index,
      'title': detail.title,
      'cover': detail.cover.length <= 1024 ? detail.cover : '',
      'position': 0,
      'playing': true,
    }, immediate: true);
    if (selection != _srcSeq) return;
    await _mountFromState(next, autoplay: true);
  }

  Future<void> playCapyEpisode({
    required String sid,
    required String provider,
    required WatchMediaDetail detail,
    required int episode,
  }) async {
    final eps = detail.playlists.isNotEmpty ? detail.playlists.first.episodes : const <WatchEpisode>[];
    final idx = eps.indexWhere((e) => e.index == episode);
    // The shared watch API limits cover to 1024 characters. Never truncate a
    // signed URL or let an optional poster prevent the room from syncing.
    final roomCover = detail.cover.length <= 1024 ? detail.cover : '';
    final next = WatchState(
      sourceType: 'capy',
      dramaSrc: sid,
      dramaProvider: provider,
      dramaId: detail.id,
      dramaEp: episode,
      episodeLabel: '第$episode集',
      title: detail.title,
      cover: roomCover,
      playing: true,
      position: 0,
    );
    final selection = _beginSelection();
    _mute(1200);
    state = state.copyWith(
      remote: next,
      waitingJoin: false,
      episodes: eps,
      currentEpisodeIdx: idx,
      servers: const [],
      currentServerId: '',
    );
    await _pushState({
      'source_type': 'capy',
      'drama_src': sid,
      'drama_provider': provider,
      'drama_id': detail.id,
      'drama_ep': episode,
      'episode_label': '第$episode集',
      'title': detail.title,
      'cover': roomCover,
      'position': 0,
      'playing': true,
    }, immediate: true);
    if (selection != _srcSeq) return;
    await _mountFromState(next, autoplay: true);
  }

  Future<void> stepEpisode(int delta) async {
    final st = state.remote;
    if (delta == 0 || (delta > 0 ? !state.hasNextEpisode : !state.hasPrevEpisode)) return;
    if (st.sourceType == 'hpp' && state.episodes.isNotEmpty) {
      final nextIdx = state.currentEpisodeIdx + delta;
      if (nextIdx < 0 || nextIdx >= state.episodes.length) return;
      final ep = state.episodes[nextIdx];
      final next = WatchState(
        sourceType: 'hpp',
        pluginId: st.pluginId,
        itemId: st.itemId,
        playlistId: st.playlistId,
        episodeId: ep.id,
        episodeLabel: ep.label,
        episodeIndex: ep.index,
        title: st.title,
        cover: st.cover,
        playing: true,
        position: 0,
      );
      final selection = _beginSelection();
      _mute(1200);
      state = state.copyWith(remote: next, currentEpisodeIdx: nextIdx, waitingJoin: false);
      await _pushState({
        'source_type': 'hpp',
        'plugin_id': st.pluginId,
        'item_id': st.itemId,
        'playlist_id': st.playlistId,
        'episode_id': ep.id,
        'episode_label': ep.label,
        'episode_index': ep.index,
        'title': st.title,
        'position': 0,
        'playing': true,
      }, immediate: true);
      if (selection != _srcSeq) return;
      await _mountFromState(next, autoplay: true);
    } else if (st.sourceType == 'capy' && st.dramaId.isNotEmpty) {
      final nextIdx = state.hasEpisodeCursor ? state.currentEpisodeIdx + delta : -1;
      if (state.hasEpisodeCursor && (nextIdx < 0 || nextIdx >= state.episodes.length)) return;
      final nextEp = nextIdx < 0 ? st.dramaEp + delta : state.episodes[nextIdx].index;
      if (nextEp < 1) return;
      final next = WatchState(
        sourceType: 'capy',
        dramaSrc: st.dramaSrc,
        dramaProvider: st.dramaProvider,
        dramaId: st.dramaId,
        dramaEp: nextEp,
        episodeLabel: '第$nextEp集',
        title: st.title,
        cover: st.cover,
        playing: true,
        position: 0,
      );
      final selection = _beginSelection();
      _mute(1200);
      state = state.copyWith(remote: next, currentEpisodeIdx: nextIdx, waitingJoin: false);
      await _pushState({
        'source_type': 'capy',
        'drama_src': st.dramaSrc,
        'drama_provider': st.dramaProvider,
        'drama_id': st.dramaId,
        'drama_ep': nextEp,
        'episode_label': '第$nextEp集',
        'title': st.title,
        'position': 0,
        'playing': true,
      }, immediate: true);
      if (selection != _srcSeq) return;
      await _mountFromState(next, autoplay: true);
    }
  }

  Future<void> switchServer(String serverId) async {
    final vc = state.controller;
    final pos = vc != null && vc.value.isInitialized
        ? vc.value.position.inMilliseconds / 1000.0
        : state.remote.position;
    final playing = !state.waitingJoin && (vc?.value.isPlaying ?? state.remote.playing);
    await _mountFromState(state.remote.copyWithPos(pos), autoplay: playing, serverId: serverId);
  }

  Future<void> joinPlayback() async {
    state = state.copyWith(waitingJoin: false);
    await syncFromServer();
    if (!ref.mounted) return;
    final vc = state.controller;
    if (vc != null && vc.value.isInitialized) {
      await _stopMusic();
      if (_boundController != vc) return;
      await vc.play();
    }
  }

  Future<void> togglePlayPause() async {
    final vc = state.controller;
    if (vc == null || !vc.value.isInitialized) return;
    final nowPlaying = !vc.value.isPlaying;
    final pos = vc.value.position.inMilliseconds / 1000.0;
    final dur = vc.value.duration.inMilliseconds / 1000.0;
    _mute(700);
    if (nowPlaying) {
      await _stopMusic();
      if (_boundController != vc) return;
      await vc.play();
    } else {
      await vc.pause();
    }
    if (_boundController != vc) return;
    state = state.copyWith(waitingJoin: false);
    if (!state.isLocal && state.remote.hasRemoteSource) {
      await _pushState({'playing': nowPlaying, 'position': pos, 'duration': dur}, immediate: true);
    }
  }

  Future<void> seekTo(double seconds) async {
    final vc = state.controller;
    if (vc == null || !vc.value.isInitialized) return;
    final dur = vc.value.duration.inMilliseconds / 1000.0;
    if (!seconds.isFinite) return;
    final clamped = seconds.clamp(0.0, dur > 0 ? dur : double.infinity);
    _mute(800);
    await vc.seekTo(Duration(milliseconds: (clamped * 1000).round()));
    if (_boundController != vc) return;
    if (!state.isLocal && state.remote.hasRemoteSource) {
      await _pushState({
        'position': clamped,
        'duration': dur,
        'playing': vc.value.isPlaying,
      });
    }
  }

  Future<void> setPlaybackRate(double rate) async {
    state = state.copyWith(playbackRate: rate);
    final vc = state.controller;
    if (vc != null && vc.value.isInitialized) {
      await vc.setPlaybackSpeed(rate);
    }
  }

  Future<void> retryPlayback() async {
    final current = state.remote;
    if (state.isLocal) return playLocalVideo(state.localPath!, state.localTitle);
    if (!current.hasRemoteSource) return alignWithPartner();
    final position = state.controller?.value.position;
    await _mountFromState(
      position == null ? current : current.copyWithPos(position.inMilliseconds / 1000.0),
      autoplay: !state.waitingJoin,
      serverId: state.currentServerId,
      reason: 'refresh',
    );
  }

  Future<void> alignWithPartner() async {
    _muteUntil = DateTime.fromMillisecondsSinceEpoch(0);
    state = state.copyWith(waitingJoin: false);
    await syncFromServer();
  }

  Future<void> _pushState(Map<String, dynamic> patch, {bool immediate = false}) async {
    final source = _srcSeq;
    ++_syncSeq;
    if (immediate) {
      final write = ++_writeSeq;
      _pushTimer?.cancel();
      try {
        final st = await ref.read(watchApiProvider).putWatch(patch);
        if (source != _srcSeq || write != _writeSeq) return;
        state = state.copyWith(remote: st);
      } catch (e) {
        if (kDebugMode) debugPrint('[watch] put error: ${e.runtimeType}');
      }
      return;
    }
    final write = ++_writeSeq;
    _pushTimer?.cancel();
    _pushTimer = Timer(const Duration(milliseconds: 350), () async {
      try {
        final st = await ref.read(watchApiProvider).putWatch(patch);
        if (source != _srcSeq || write != _writeSeq) return;
        state = state.copyWith(remote: st);
      } catch (e) {
        if (kDebugMode) debugPrint('[watch] debounced put error: ${e.runtimeType}');
      }
    });
  }
}

extension on WatchState {
  WatchState copyWithPos(double pos) => WatchState(
        sourceType: sourceType,
        title: title,
        cover: cover,
        media: media,
        pluginId: pluginId,
        itemId: itemId,
        playlistId: playlistId,
        episodeId: episodeId,
        episodeLabel: episodeLabel,
        episodeIndex: episodeIndex,
        dramaSrc: dramaSrc,
        dramaProvider: dramaProvider,
        dramaId: dramaId,
        dramaEp: dramaEp,
        position: pos,
        duration: duration,
        playing: playing,
        rate: rate,
        by: by,
        updated: updated,
      );
}

final watchControllerProvider =
    NotifierProvider<WatchController, WatchRoomState>(WatchController.new, isAutoDispose: true);
