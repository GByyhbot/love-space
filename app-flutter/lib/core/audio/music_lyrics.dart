import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart';
import 'song_audio_handler.dart';

class LyricLine {
  const LyricLine(this.time, this.text);
  final Duration? time;
  final String text;
}

class SongLyrics {
  SongLyrics(this.lines);
  final List<LyricLine> lines;
  bool get timed => lines.isNotEmpty && lines.first.time != null;

  int activeIndex(Duration position) {
    if (!timed) return -1;
    int low = 0, high = lines.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (lines[mid].time! <= position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low - 1;
  }

  static final _stamp = RegExp(r'\[(\d{1,4}):([0-5]\d)(?:[.:](\d{1,3}))?\]');
  static final _tag = RegExp(r'^\[[a-z]+:.*\]$', caseSensitive: false);
  static final _offset = RegExp(r'\[offset:\s*([+-]?\d+)\]', caseSensitive: false);

  factory SongLyrics.parse(String input, [String translation = '']) {
    final plain = <LyricLine>[];
    final timed = <int, List<String>>{};
    void collect(String raw, bool translated) {
      final offset = int.tryParse(_offset.firstMatch(raw)?.group(1) ?? '') ?? 0;
      for (final line in raw.replaceAll('\uFEFF', '').split('\n')) {
        final text = line.replaceAll(_stamp, '').trim();
        if (text.isEmpty || _tag.hasMatch(text)) continue;
        final stamps = _stamp.allMatches(line);
        if (stamps.isEmpty && !translated) plain.add(LyricLine(null, text));
        for (final stamp in stamps) {
          final rawMs =
              int.parse(stamp[1]!) * 60000 +
              int.parse(stamp[2]!) * 1000 +
              int.parse((stamp[3] ?? '').padRight(3, '0')) -
              offset;
          final ms = rawMs < 0 ? 0 : rawMs;
          if (translated) {
            int? targetKey = timed.containsKey(ms) ? ms : null;
            if (targetKey == null) {
              var bestDiff = 151;
              for (final k in timed.keys) {
                final diff = (k - ms).abs();
                if (diff < bestDiff) {
                  bestDiff = diff;
                  targetKey = k;
                }
              }
            }
            if (targetKey == null) continue;
            final row = timed[targetKey]!;
            if (!row.contains(text)) row.add(text);
          } else {
            final row = timed.putIfAbsent(ms, () => []);
            if (!row.contains(text)) row.add(text);
          }
        }
      }
    }

    collect(input, false);
    if (timed.isEmpty) return SongLyrics(plain);
    collect(translation, true);
    return SongLyrics([
      for (final ms in timed.keys.toList()..sort())
        LyricLine(Duration(milliseconds: ms), timed[ms]!.join('\n')),
    ]);
  }
}

String localLyricsKey(String user, SongItem item) => 'lyrics.$user.${item.identity}';
String _autoLyricsCacheKey(SongItem item) => 'lyrics.auto.${item.identity}';

final lyricsProvider = FutureProvider.autoDispose.family<SongLyrics, (String, SongItem)>((
  ref,
  key,
) async {
  final (user, item) = key;
  final prefs = await SharedPreferences.getInstance();
  final saved = prefs.getString(localLyricsKey(user, item));
  if (saved != null) return SongLyrics.parse(saved);
  if (item.lyrics.isNotEmpty) return SongLyrics.parse(item.lyrics);
  final cachedLrc = prefs.getString(_autoLyricsCacheKey(item));
  if (cachedLrc != null && cachedLrc.isNotEmpty) {
    final cachedTrans = prefs.getString('${_autoLyricsCacheKey(item)}.trans') ?? '';
    return SongLyrics.parse(cachedLrc, cachedTrans);
  }
  final cleanTitle = item.title.trim();
  if ((item.sourceId.isEmpty && cleanTitle.isEmpty) || !ref.mounted) {
    return SongLyrics([]);
  }
  final dio = await ref.read(dioProvider.future);
  final response = await dio.get(
    '/api/music/lyrics',
    queryParameters: {
      if (item.sourceId.isNotEmpty) 'id': item.sourceId,
      'provider': item.provider.isEmpty ? 'netease' : item.provider,
      if (cleanTitle.isNotEmpty) 'title': cleanTitle,
      if (item.artist.trim().isNotEmpty) 'artist': item.artist.trim(),
    },
  );
  final data = response.data;
  if (response.statusCode != 200 || data is! Map) {
    throw StateError('歌词服务暂时不可用');
  }
  final lrc = data['lrc'] as String? ?? '';
  final translation = data['translation'] as String? ?? '';
  if (lrc.isNotEmpty) {
    await prefs.setString(_autoLyricsCacheKey(item), lrc);
    if (translation.isNotEmpty) {
      await prefs.setString('${_autoLyricsCacheKey(item)}.trans', translation);
    }
  }
  return SongLyrics.parse(lrc, translation);
});

final musicFavoritesProvider = FutureProvider.autoDispose.family<Set<String>, String>((
  ref,
  user,
) async {
  final prefs = await SharedPreferences.getInstance();
  return (prefs.getStringList('music.favorites.$user') ?? []).toSet();
});
