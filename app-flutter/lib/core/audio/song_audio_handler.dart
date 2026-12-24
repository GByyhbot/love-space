/// 2.4.14：歌曲专用 AudioHandler（audio_service 原生架构）。
///
/// 根因（主人已坐实，勿重新论证）：旧桥接包只允许单一
/// AudioPlayer 实例（init 对第二个 player 抛 PlatformException），与本 App
/// 「语音 + 探测 + 歌曲 + 选歌试听」多 player 模型不兼容——已彻底移除。
///
/// 架构口径：
/// · 本 handler 内部持有**全 App 唯一的「歌曲专用」AudioPlayer**；
///   语音家族（播放/探测）与选歌试听回归普通 just_audio（互不相干）；
/// · 队列语义：handler 记住队列与下标，skipToNext/skipToPrevious 用缓存的
///   resolve 重新装载相邻曲目（download-first 家法不整队预下载）；
///   单曲/在线 30 秒试听播完即止不连播；歌单播完最后一首即止；
/// · 🔴 通知状态单一事实源 = 本 handler 的 playbackState/mediaItem/queue
///   广播（按当前源 tag 与 player 播放态），引擎不再手工推；
/// · 每个叶子源必须带 MediaItem tag（customLoad 硬转型前提，tagged_sources
///   helper 是全仓唯一构造点）；
/// · Android Manifest 声明 com.ryanheise.audioservice.AudioService
///   （mediaPlayback 类型）+ MediaButtonReceiver；与 2.4.5 specialUse SSE
///   前台服务并存不合并（裁定⑥）。
library;

import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';

import '../chat/chat_media.dart' show evictSongCacheFile;
import 'tagged_sources.dart' show taggedFileSource;

/// 播放项（引擎与 handler 共用）。
class SongItem {
  const SongItem({
    required this.title,
    required this.artist,
    this.mid = '',
    this.src = '',
    this.art = '',
    this.duration = Duration.zero,
    this.recordId = '',
    this.provider = '',
    this.songId = '',
    this.lyrics = '',
  });

  final String title;
  final String artist;
  final String mid;
  final String src;
  final String art;
  final Duration duration;
  final String recordId;
  final String provider;
  final String songId;
  final String lyrics;

  String get sourceId {
    if (songId.isNotEmpty) return songId;
    final uri = Uri.tryParse(src);
    if (uri?.host != 'music.163.com') return '';
    return (uri?.queryParameters['id'] ?? '').split('.').first;
  }

  String get identity => mid.isNotEmpty
      ? 'mid:$mid'
      : sourceId.isNotEmpty
      ? '$provider:$sourceId'
      : 'src:$src';
  bool get playable => mid.isNotEmpty || src.isNotEmpty || songId.isNotEmpty;

  bool get isOnline => mid.isEmpty && playable;

  MediaItem toMediaItem() => MediaItem(
    id: identity,
    title: title,
    artist: artist,
    artUri: art.isEmpty ? null : Uri.tryParse(art),
    duration: duration == Duration.zero ? null : duration,
    playable: true,
  );

  /// 队列标识：同曲判定（页面级 toggle 用）。
  bool sameAs(SongItem other) => identity == other.identity;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SongItem &&
          title == other.title &&
          artist == other.artist &&
          mid == other.mid &&
          src == other.src &&
          art == other.art &&
          duration == other.duration &&
          recordId == other.recordId &&
          provider == other.provider &&
          songId == other.songId &&
          lyrics == other.lyrics;

  @override
  int get hashCode => Object.hash(
        title,
        artist,
        mid,
        src,
        art,
        duration,
        recordId,
        provider,
        songId,
        lyrics,
      );
}

enum MusicMode { sequential, repeatAll, repeatOne, shuffle }

/// 队列游标（纯逻辑，无 IO）：方法级替身测试直接构造。
class SongQueue {
  SongQueue(this.items, {required this.queueMode, required this.index});
  final List<SongItem> items;
  final bool queueMode;
  int index;

  SongItem? get current => index >= 0 && index < items.length ? items[index] : null;
  bool get canSkip => queueMode && items.length > 1;

  MusicMode mode = MusicMode.sequential;
  List<int> _order = const [];

  void setMode(MusicMode value, {Random? random}) {
    mode = value;
    _order = List.generate(items.length, (i) => i);
    if (value == MusicMode.shuffle && current != null) {
      _order.remove(index);
      _order.shuffle(random);
      _order.insert(0, index);
    }
  }

  int? _step(int delta) {
    if (!canSkip) return null;
    if (mode == MusicMode.shuffle) {
      return _order[(_order.indexOf(index) + delta) % items.length];
    }
    final i = index + delta;
    if (mode != MusicMode.sequential) return i % items.length;
    return i >= 0 && i < items.length ? i : null;
  }

  int? nextIndex() => _step(1);
  int? previousIndex() => _step(-1);
  int? onEnd() {
    if (current == null) return null;
    if (mode == MusicMode.repeatOne || (mode != MusicMode.sequential && items.length == 1)) {
      return index;
    }
    return nextIndex();
  }
}

/// 歌曲专用 handler：App 内唯一持「歌曲 AudioPlayer」的地方。
class SongAudioHandler extends BaseAudioHandler {
  SongAudioHandler({AudioPlayer? player}) : _player = player ?? AudioPlayer();

  final AudioPlayer _player;
  StreamSubscription<PlayerState>? _stateSub;
  StreamSubscription<PlaybackEvent>? _eventSub;
  SongQueue _queue = SongQueue(const [], queueMode: false, index: -1);
  bool _observed = false;
  Future<String> Function(SongItem)? _resolve;
  bool _loading = false;
  bool _playWhenReady = true;

  /// UI 只读访问（进度条 StreamBuilder 用）。播控必须走 handler 方法。
  AudioPlayer get player => _player;

  /// 当前队列快照（引擎 state 同步用）。
  (List<SongItem>, bool, int) get snapshot => (_queue.items, _queue.queueMode, _queue.index);

  SongItem? get current => _queue.current;

  bool get playing => _player.playing;

  bool get loading => _loading;

  bool get canSkip => _queue.canSkip;

  void Function()? onChange;
  int _generation = 0;
  String? error;
  MusicMode get mode => _queue.mode;
  bool get hasNext => _queue.nextIndex() != null;
  bool get hasPrevious => _queue.previousIndex() != null;
  Timer? _timer;
  DateTime? sleepAt;
  double _speed = 1.0;
  double get speed => _speed;

  @override
  Future<void> setSpeed(double speed) async {
    final generation = _generation;
    _speed = speed.clamp(0.5, 2.0);
    try {
      await _player.setSpeed(_speed);
    } catch (_) {}
    if (generation == _generation) _broadcast(playing: playing);
  }

  void setSleep(Duration? delay) {
    _timer?.cancel();
    sleepAt = delay == null ? null : DateTime.now().add(delay);
    if (delay != null) _timer = Timer(delay, stopPlayback);
    onChange?.call();
  }

  void setMode(MusicMode value) {
    _queue.setMode(value);
    _broadcast(playing: playing);
  }

  void observe(Future<String> Function(SongItem) resolve) {
    _resolve = resolve;
    if (_observed) return;
    unawaited(_stateSub?.cancel());
    unawaited(_eventSub?.cancel());
    _observed = true;
    _stateSub = _player.playerStateStream.listen((st) {
      if (current == null || _loading || error != null) return;
      if (st.processingState == ProcessingState.completed) {
        if (st.playing) unawaited(_onCompleted());
        return;
      }
      _broadcast(playing: st.playing);
    });
    _eventSub = _player.playbackEventStream.listen(
      (event) {
        if (current == null || _loading || error != null) return;
        if (event.duration != null && mediaItem.value?.duration != event.duration) {
          mediaItem.add(current!.toMediaItem().copyWith(duration: event.duration));
        }
        _broadcast(playing: playing, notify: false);
      },
      onError: (Object e) {
        if (!_loading && current != null) _fail(e);
      },
    );
  }

  /// 释放内部订阅、定时休眠与底层播放器，避免测试或容器销毁时泄漏。
  Future<void> dispose() async {
    ++_generation;
    _observed = false;
    onChange = null;
    _timer?.cancel();
    _timer = null;
    sleepAt = null;
    await _stateSub?.cancel();
    _stateSub = null;
    await _eventSub?.cancel();
    _eventSub = null;
    await _player.dispose();
  }

  void _fail(Object e) {
    error = '播放失败：$e';
    _loading = false;
    _broadcast(playing: false, stopped: true);
  }

  Future<void> _loadCurrent() async {
    final item = current;
    if (item == null || _resolve == null) return;
    final request = ++_generation;
    _playWhenReady = true;
    _loading = true;
    error = null;
    _broadcast(playing: false);
    String? resolvedFile;
    try {
      final player = _player;
      await player.stop();
      if (request != _generation) return;
      final file = await _resolve!(item);
      resolvedFile = file;
      if (request != _generation) return;
      final baseMedia = item.toMediaItem();
      final source = taggedFileSource(file, baseMedia);
      final duration = await player.setAudioSource(source)
          .timeout(const Duration(seconds: 15));
      if (request != _generation) return;
      if (_speed != 1.0) {
        try {
          await player.setSpeed(_speed);
        } catch (_) {}
      }
      // 恢复倍速时可能已经停止或切歌，旧请求不能再发布媒体信息。
      if (request != _generation) return;
      final resolvedMedia = duration != null
          ? baseMedia.copyWith(duration: duration)
          : baseMedia;
      queue.add([for (final q in _queue.items) q.toMediaItem()]);
      mediaItem.add(resolvedMedia);
      queueTitle.add(_queue.queueMode ? '音乐' : '单曲');
      _loading = false;
      // 立即广播 playing:true + ready，触发 Android AudioService 前台通知、锁屏与灵动岛/流体云接管
      _broadcast(playing: _playWhenReady);
      if (_playWhenReady) unawaited(resume());
      _prefetchNext(request);
    } catch (e) {
      if (request != _generation) return;
      if (resolvedFile != null) {
        unawaited(evictSongCacheFile(resolvedFile));
      }
      _fail(e);
    }
  }

  /// 只预取自然播完后真正会播放的下一首库内歌曲。
  void _prefetchNext(int request) {
    if (!_queue.queueMode || _queue.items.length <= 1 || _resolve == null) return;
    final nextIdx = _queue.onEnd();
    if (nextIdx == null) return;
    final nextItem = _queue.items[nextIdx];
    if (nextItem.mid.isEmpty || nextItem.sameAs(current!)) return;
    unawaited(() async {
      try {
        if (request != _generation) return;
        await _resolve!(nextItem);
      } catch (_) {}
    }());
  }

  Future<void> load(
    SongItem item, {
    required List<SongItem> items,
    required int index,
    required bool queueMode,
  }) async {
    final previousMode = mode;
    _queue = SongQueue(List.unmodifiable(items), queueMode: queueMode, index: index);
    if (queueMode) _queue.setMode(previousMode);
    await _loadCurrent();
  }

  @override
  Future<void> play() => resume();

  @override
  Future<void> pause() {
    _playWhenReady = false;
    return _player.pause();
  }

  Future<void> resume() async {
    if (current == null) return;
    _playWhenReady = true;
    if (_loading) return;
    if (error != null) return _loadCurrent();
    final generation = _generation;
    try {
      await _player.play();
    } catch (e) {
      if (generation == _generation) _fail(e);
    }
  }

  @override
  Future<void> stop() => stopPlayback();

  Future<void> stopPlayback() async {
    ++_generation;
    _playWhenReady = false;
    _timer?.cancel();
    sleepAt = null;
    _loading = false;
    error = null;
    _queue = SongQueue(const [], queueMode: false, index: -1);
    queue.add(const []);
    mediaItem.add(null);
    _broadcast(playing: false, stopped: true);
    await _player.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_loading && current != null && error == null) {
      await _player.seek(position);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= _queue.items.length) return;
    _queue.index = index;
    await _loadCurrent();
  }

  @override
  Future<void> skipToNext() async {
    final i = _queue.nextIndex();
    if (i != null) await skipToQueueItem(i);
  }

  @override
  Future<void> skipToPrevious() async {
    final i = _queue.previousIndex();
    if (i != null) await skipToQueueItem(i);
  }

  Future<void> _onCompleted() async {
    final i = _queue.onEnd();
    if (i == null) return stopPlayback();
    if (i != _queue.index) return skipToQueueItem(i);
    // Repeat without downloading or replacing the source.
    final generation = _generation;
    _loading = true;
    try {
      await _player.seek(Duration.zero);
      if (_generation != generation) return;
      _loading = false;
      if (_playWhenReady) unawaited(resume());
      _broadcast(playing: _playWhenReady);
    } catch (e) {
      if (_generation == generation) _fail(e);
    }
  }

  /// 广播播放态（audio_service 转成通知/锁屏按钮态）。
  /// 🔴 2.4.15 根因修复：processingState 只有 [stopped=true]（真正停播撤
  /// 通知）才发 idle；暂停=ready+playing:false（通知保留，与
  /// androidStopForegroundOnPause:false 口径一致）——此前把暂停/未播标成
  /// idle，每次 player.stop() 都触发插件 AudioService._stop() 杀前台服务，
  /// 媒体通知从未有机会出现（真机「零通知栏播放器」根因）。
  void _broadcast({required bool playing, bool stopped = false, bool notify = true}) {
    final activeControls = <MediaControl>[
      if (hasPrevious) MediaControl.skipToPrevious,
      if (playing) MediaControl.pause else MediaControl.play,
      if (hasNext) MediaControl.skipToNext,
    ];
    playbackState.add(
      PlaybackState(
        playing: playing,
        speed: playing ? _speed : 0.0,
        updatePosition: _loading || stopped ? Duration.zero : _player.position,
        bufferedPosition: _loading || stopped ? Duration.zero : _player.bufferedPosition,
        queueIndex: current == null ? null : _queue.index,
        processingState: stopped
            ? AudioProcessingState.idle
            : (_loading || _player.processingState == ProcessingState.buffering
                  ? AudioProcessingState.buffering
                  : AudioProcessingState.ready),
        controls: activeControls,
        androidCompactActionIndices: List<int>.generate(activeControls.length, (i) => i),
        systemActions: const {
          MediaAction.seek,
          MediaAction.play,
          MediaAction.pause,
          MediaAction.playPause,
          MediaAction.stop,
          MediaAction.skipToNext,
          MediaAction.skipToPrevious,
        },
      ),
    );
    if (notify) onChange?.call();
  }
}
