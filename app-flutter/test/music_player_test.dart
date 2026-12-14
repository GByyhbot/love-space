import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:love_space/core/audio/music_lyrics.dart';
import 'package:love_space/core/audio/song_playback.dart';
import 'package:love_space/core/audio/song_audio_handler.dart' show SongQueue;
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/together/together_data.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/together/music_page.dart';
import 'package:love_space/features/together/music_player.dart';

const songs = [
  SongItem(title: '第一首', artist: '歌手甲', mid: 'a'),
  SongItem(title: '第二首', artist: '歌手乙', mid: 'b'),
  SongItem(title: '第三首', artist: '歌手丙', mid: 'c'),
];

class _FakeAuth extends AuthNotifier {
  @override
  AuthPhase build() => AuthPhase.authed;
}

class _FakePlayback extends SongPlaybackController {
  @override
  SongPlaybackState build() => _at(0);

  SongPlaybackState _at(int i) => SongPlaybackState(
    current: songs[i],
    items: songs,
    index: i,
    queueMode: true,
    queueLength: songs.length,
    playing: true,
    hasNext: i < 2,
    hasPrevious: i > 0,
  );

  @override
  Future<void> next() async => state = _at(state.index + 1);

  @override
  Future<void> select(int index) async => state = _at(index);
}

void main() {
  test('纠错请求不复用旧文件或去重标识', () {
    final input = auditionRequest({
      'title': '晚霞', 'provider': 'netease', 'song_id': '22',
      'mid': 'old', 'sha256': 'oldHash', 'dur': '178',
    });
    expect(input['dur'], 178);
    expect(input['song_id'], '22');
    expect(input.containsKey('mid'), isFalse);
    expect(input.containsKey('sha256'), isFalse);
  });
  test('音乐页读取共享歌词，本机歌词仍然优先', () async {
    final item = librarySong(const TogetherRecord(
      id: 'r', kind: 'music', author: 'a',
      body: {'title':'晚霞','lyrics':'[00:00]双人歌词','song':{'mid':'song'}},
    ));
    SharedPreferences.setMockInitialValues({localLyricsKey('a',item): '本机歌词'});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect((await container.read(lyricsProvider(('a',item)).future)).lines.single.text,'本机歌词');
    expect((await container.read(lyricsProvider(('b',item)).future)).lines.single.text,'双人歌词');
  });
  test('多时间戳、偏移、译文与进度回退', () {
    final lyrics = SongLyrics.parse(
      '[ar:测试]\n[offset:100]\n[00:04.40][00:01.2]A\n[00:02.345]B',
      '[offset:100]\n[00:01.200]甲',
    );
    expect(lyrics.lines.map((e) => e.time!.inMilliseconds), [1100, 2245, 4300]);
    expect(lyrics.lines.first.text, 'A\n甲');
    expect(lyrics.activeIndex(const Duration(seconds: 8)), 2);
    expect(lyrics.activeIndex(const Duration(milliseconds: 2245)), 1);
    expect(lyrics.activeIndex(Duration.zero), -1);
    expect(SongLyrics.parse('文字\n第二行').timed, isFalse);
    expect(SongLyrics.parse('[by:甲]\n').lines, isEmpty);
  });

  test('顺序、列表循环、单曲循环、随机遍历与前一首', () {
    final q = SongQueue(songs, queueMode: true, index: 2);
    expect(q.onEnd(), isNull);
    q.setMode(MusicMode.repeatAll);
    expect(q.onEnd(), 0);
    q.setMode(MusicMode.repeatOne);
    expect(q.onEnd(), 2);
    expect(q.nextIndex(), 0);
    q.setMode(MusicMode.shuffle, random: Random(3));
    final first = q.index;
    q.index = q.onEnd()!;
    expect(q.previousIndex(), first);
    final second = q.index;
    q.index = q.onEnd()!;
    expect({first, second, q.index}.length, 3);
    expect(q.onEnd(), first);
  });

  test('本地媒体优先，保留线上歌词标识，旧 URL 可回推曲目', () {
    final item = librarySong(
      const TogetherRecord(
        id: '1',
        kind: 'music',
        author: 'a',
        body: {
          'title': '编辑名',
          'song': {
            'mid': 'old',
            'song_id': '101',
            'provider': 'netease',
            'src': 'https://example.com/x',
          },
        },
        media: [
          {'mime': 'audio/mpeg', 'id': 'a'},
        ],
      ),
    );
    expect(item.sameAs(songs.first), isTrue);
    expect(item.sourceId, '101');
    expect(item.title, '编辑名');
    expect(
      const SongItem(
        title: '',
        artist: '',
        src: 'https://music.163.com/song/media/outer/url?id=24.mp3',
      ).sourceId,
      '24',
    );
    expect(ChatSong.fromJson({'song_id': '42', 'provider': 'netease'}).toJson()['song_id'], '42');
    expect(localLyricsKey('a', item), isNot(localLyricsKey('b', item)));
  });

  testWidgets('小屏播放器切歌、队列跳转与歌词隔离', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(_FakeAuth.new),
          songPlaybackProvider.overrideWith(_FakePlayback.new),
          lyricsProvider.overrideWith(
            (ref, key) async => SongLyrics.parse('[00:00]曲目 ${key.$2.title}'),
          ),
        ],
        child: const MaterialApp(home: MusicPlayerPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('歌词'));
    await tester.pumpAndSettle();
    expect(find.text('曲目 第一首'), findsOneWidget);
    await tester.tap(find.byTooltip('下一首'));
    await tester.pumpAndSettle();
    expect(find.text('曲目 第二首'), findsOneWidget);
    expect(find.text('曲目 第一首'), findsNothing);
    await tester.tap(find.byTooltip('播放队列'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第三首'));
    await tester.pumpAndSettle();
    expect(find.text('曲目 第三首'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
