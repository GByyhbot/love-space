/// 一起看同步播放器控制器（事件触发式同步 + 自动刷新流 + 自动下一集）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../audio/song_playback.dart';
import '../chat/chat_media.dart';
import 'watch_api.dart';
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

  bool get hasPrevEpisode =>
      (remote.sourceType == 'hpp' && episodes.isNotEmpty && currentEpisodeIdx > 0) ||
      (remote.sourceType == 'capy' && remote.dramaEp > 1);

  bool get hasNextEpisode =>
      (remote.sourceType == 'hpp' &&
          episodes.isNotEmpty &&
          currentEpisodeIdx >= 0 &&
          currentEpisodeIdx < episodes.length - 1) ||
      (remote.sourceType == 'capy' && remote.dramaId.isNotEmpty);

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
  String _expectKey = '';
  bool _firstSync = true;
  int _srcSeq = 0;
  Timer? _pushTimer;
  bool _pushPending = false;
  bool _advancingEpisode = false;
  VideoPlayerController? _boundController;

  @override
  WatchRoomState build() {
    ref.onDispose(_teardown);
    return const WatchRoomState();
  }

  void _teardown() {
    _pushTimer?.cancel();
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
    try {
      final st = await ref.read(watchApiProvider).getWatch();
      final wasFirst = initial || _firstSync;
      _firstSync = false;

      if (!st.hasRemoteSource) {
        state = state.copyWith(remote: st, waitingJoin: false);
        return;
      }

      final key = st.sourceKey;
      final curKey = state.remote.sourceKey;
      state = state.copyWith(remote: st);

      if (key != curKey && key != _expectKey && !state.isLocal) {
        if (wasFirst && st.playing) {
          state = state.copyWith(waitingJoin: true);
        }
        await _mountFromState(st, autoplay: st.playing && !wasFirst);
        return;
      }
      _expectKey = '';

      final vc = state.controller;
      if (vc == null || !vc.value.isInitialized || _isMuted) return;

      final curSec = vc.value.position.inMilliseconds / 1000.0;
      if ((curSec - st.position).abs() > 1.8 && !state.waitingJoin) {
        _mute(900);
        await vc.seekTo(Duration(milliseconds: (st.position * 1000).round()));
      }
      if (!state.waitingJoin) {
        if (st.playing && !vc.value.isPlaying) {
          _mute(700);
          await _stopMusic();
          await vc.play();
        } else if (!st.playing && vc.value.isPlaying) {
          _mute(700);
          await vc.pause();
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[watch] sync error: $e');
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
    final seq = ++_srcSeq;
    _disposeController();
    state = state.copyWith(
      clearController: true,
      clearLocal: true,
      loading: true,
      clearError: true,
      refreshAttempted: reason == 'refresh',
    );
    try {
      final base = await ref.read(chatBaseProvider.future);
      final cookieHeaders = await ref.read(mediaCookieHeadersProvider.future);
      Uri? targetUri;
      VideoFormat? formatHint;
      Map<String, String> playHeaders = cookieHeaders;
      var servers = state.servers;
      var activeServer = serverId;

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
        servers = pb.servers;
        final mediaStreams = pb.streams
            .where((s) => s.kind == 'media' && (s.url.isNotEmpty || s.proxyUrl.isNotEmpty))
            .toList();
        if (mediaStreams.isEmpty) {
          final ext = pb.streams.where((s) => s.externalUrl.isNotEmpty).toList();
          state = state.copyWith(
            loading: false,
            servers: servers,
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
        activeServer = chosen.serverId;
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

      final factory = ref.read(watchVideoFactoryProvider);
      final vc = await factory(networkUri: targetUri, localPath: null, headers: playHeaders, formatHint: formatHint);
      if (seq != _srcSeq) {
        await vc.dispose();
        return;
      }
      _boundController = vc;
      try {
        await vc.initialize();
      } catch (_) {
        if (seq != _srcSeq) return;
        if (st.dramaId.isNotEmpty && reason != 'refresh') {
          await _mountFromState(st, autoplay: autoplay, reason: 'refresh');
          return;
        }
        _disposeController();
        rethrow;
      }
      if (seq != _srcSeq) {
        await vc.dispose();
        return;
      }
      vc.addListener(_onVideoTick);
      await vc.setPlaybackSpeed(state.playbackRate);
      if (st.position > 0.5) {
        _mute(1000);
        await vc.seekTo(Duration(milliseconds: (st.position * 1000).round()));
      }
      if (autoplay) {
        _mute(800);
        await _stopMusic();
        await vc.play();
      }
      state = state.copyWith(
        controller: vc,
        loading: false,
        servers: servers,
        currentServerId: activeServer,
      );
    } catch (e) {
      if (seq != _srcSeq) return;
      state = state.copyWith(
        loading: false,
        error: e is WatchApiException ? e.message : '片源加载失败，可点刷新或换线',
      );
    }
  }

  void _onVideoTick() {
    final vc = state.controller;
    if (vc == null) return;
    final val = vc.value;
    if (val.hasError && !state.refreshAttempted &&
        (state.remote.pluginId.isNotEmpty || state.remote.dramaId.isNotEmpty)) {
      // 播放中途签名过期：自动带 reason=refresh 重新解析一次
      unawaited(_mountFromState(
        state.remote.copyWithPos(val.position.inMilliseconds / 1000.0),
        autoplay: true,
        serverId: state.currentServerId,
        reason: 'refresh',
      ));
      return;
    }
    if (val.hasError && state.remote.dramaId.isNotEmpty) {
      vc.removeListener(_onVideoTick);
      state = state.copyWith(error: '播放中断，请在插件管理中检查片源');
      return;
    }
    if (val.isInitialized &&
        !_advancingEpisode &&
        val.duration > const Duration(seconds: 2) &&
        val.position >= val.duration - const Duration(milliseconds: 350) &&
        !val.isPlaying &&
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
    _expectKey = next.sourceKey;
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
    await _mountFromState(next, autoplay: true);
  }

  Future<void> playLocalVideo(String path, String title) async {
    final seq = ++_srcSeq;
    _disposeController();
    state = state.copyWith(
      clearController: true,
      loading: true,
      clearError: true,
      waitingJoin: false,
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
      await vc.initialize();
      vc.addListener(_onVideoTick);
      await vc.setPlaybackSpeed(state.playbackRate);
      await _stopMusic();
      await vc.play();
      state = state.copyWith(controller: vc, loading: false);
    } catch (e) {
      if (seq != _srcSeq) return;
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
    _expectKey = next.sourceKey;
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
    _expectKey = next.sourceKey;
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
    await _mountFromState(next, autoplay: true);
  }

  Future<void> stepEpisode(int delta) async {
    final st = state.remote;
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
      _expectKey = next.sourceKey;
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
      await _mountFromState(next, autoplay: true);
    } else if (st.sourceType == 'capy' && st.dramaId.isNotEmpty) {
      final nextEp = st.dramaEp + delta;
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
      _expectKey = next.sourceKey;
      _mute(1200);
      state = state.copyWith(remote: next, waitingJoin: false);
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
      await _mountFromState(next, autoplay: true);
    }
  }

  Future<void> switchServer(String serverId) async {
    final vc = state.controller;
    final pos = vc != null && vc.value.isInitialized
        ? vc.value.position.inMilliseconds / 1000.0
        : state.remote.position;
    final playing = vc?.value.isPlaying ?? true;
    await _mountFromState(state.remote.copyWithPos(pos), autoplay: playing, serverId: serverId);
  }

  Future<void> joinPlayback() async {
    state = state.copyWith(waitingJoin: false);
    await syncFromServer();
    final vc = state.controller;
    if (vc != null && vc.value.isInitialized) {
      await _stopMusic();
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
      await vc.play();
    } else {
      await vc.pause();
    }
    state = state.copyWith(waitingJoin: false);
    if (!state.isLocal && state.remote.hasRemoteSource) {
      await _pushState({'playing': nowPlaying, 'position': pos, 'duration': dur}, immediate: true);
    }
  }

  Future<void> seekTo(double seconds) async {
    final vc = state.controller;
    if (vc == null || !vc.value.isInitialized) return;
    final dur = vc.value.duration.inMilliseconds / 1000.0;
    final clamped = seconds.clamp(0.0, dur > 0 ? dur : seconds);
    _mute(800);
    await vc.seekTo(Duration(milliseconds: (clamped * 1000).round()));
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
    if (current.dramaId.isEmpty) return alignWithPartner();
    final position = state.controller?.value.position;
    await _mountFromState(
      position == null ? current : current.copyWithPos(position.inMilliseconds / 1000.0),
      autoplay: true,
      reason: 'refresh',
    );
  }

  Future<void> alignWithPartner() async {
    _expectKey = '';
    _muteUntil = DateTime.fromMillisecondsSinceEpoch(0);
    state = state.copyWith(waitingJoin: false);
    await syncFromServer();
  }

  Future<void> _pushState(Map<String, dynamic> patch, {bool immediate = false}) async {
    if (immediate) {
      _pushTimer?.cancel();
      _pushPending = false;
      try {
        final st = await ref.read(watchApiProvider).putWatch(patch);
        state = state.copyWith(remote: st);
      } catch (e) {
        if (kDebugMode) debugPrint('[watch] put error: $e');
      }
      return;
    }
    if (_pushPending) return;
    _pushPending = true;
    _pushTimer?.cancel();
    _pushTimer = Timer(const Duration(milliseconds: 350), () async {
      _pushPending = false;
      try {
        final st = await ref.read(watchApiProvider).putWatch(patch);
        state = state.copyWith(remote: st);
      } catch (e) {
        if (kDebugMode) debugPrint('[watch] debounced put error: $e');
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
    NotifierProvider<WatchController, WatchRoomState>(WatchController.new);
