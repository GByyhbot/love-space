import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:love_space/core/audio/song_audio_handler.dart';

class _DelayedPlayer implements AudioPlayer {
  final applyingSpeed = Completer<void>();
  final releaseSpeed = Completer<void>();
  int speeds = 0;
  int plays = 0;
  @override
  Future<void> setSpeed(double speed) async {
    if (++speeds == 2) {
      applyingSpeed.complete();
      await releaseSpeed.future;
    }
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> play() async {
    plays++;
  }

  @override
  Future<void> pause() async {}
  @override
  bool get playing => false;
  @override
  Duration get position => Duration.zero;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Stream<PlayerState> get playerStateStream => const Stream.empty();
  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Future<Duration?> setAudioSource(
    AudioSource source, {
    bool preload = true,
    int? initialIndex,
    Duration? initialPosition,
  }) async => const Duration(minutes: 3);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('加载期间从锁屏暂停，加载完成保持暂停直到主动播放', () async {
    final player = _DelayedPlayer();
    final handler = SongAudioHandler(player: player);
    final gate = Completer<String>();
    handler.observe((_) => gate.future);
    const song = SongItem(title: '暂停测试', artist: '', mid: 'a');
    final task = handler.load(song, items: [song], index: 0, queueMode: false);
    await handler.pause();
    gate.complete('a.mp3');
    await task;
    expect(player.plays, 0);
    expect(handler.playbackState.value.playing, isFalse);
    await handler.resume();
    expect(player.plays, 1);
    await handler.stopPlayback();
  });

  for (final stop in [true, false]) {
    test(stop ? '倍速恢复期间停止后旧歌曲不能重新出现在通知栏' : '倍速恢复期间切歌后旧歌曲不能覆盖新歌', () async {
      final player = _DelayedPlayer();
      final handler = SongAudioHandler(player: player);
      handler.observe((song) async => 'song.mp3');
      await handler.setSpeed(1.5);
      const songs = [
        SongItem(title: '第一首', artist: '歌手', mid: 'a'),
        SongItem(title: '第二首', artist: '歌手', mid: 'b'),
      ];
      final loading = handler.load(
        songs.first,
        items: songs,
        index: 0,
        queueMode: true,
      );
      await player.applyingSpeed.future.timeout(const Duration(seconds: 3));
      if (stop) {
        await handler.stopPlayback();
      } else {
        await handler.skipToNext();
      }
      player.releaseSpeed.complete();
      await loading;
      expect(handler.mediaItem.value?.title, stop ? isNull : '第二首');
      expect(handler.playbackState.value.playing, !stop);
    });
  }
}
