import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/cache/low_freq_cache.dart';
import 'package:love_space/core/chat/chat_media.dart';

void main() {
  test('evictSongCacheFile removes timestamped tmp variants and etag', () async {
    final dir = await Directory.systemTemp.createTemp('song_evict_376_');
    addTearDown(() => dir.delete(recursive: true));
    final mainFile = File('${dir.path}${Platform.pathSeparator}mid_abc.m4a');
    final etagFile = File('${mainFile.path}.etag');
    final tmp1 = File('${mainFile.path}.tmp.12345.0');
    final tmp2 = File('${mainFile.path}.tmp.67890.1');
    final sibling = File('${dir.path}${Platform.pathSeparator}mid_other.m4a');
    for (final f in [mainFile, etagFile, tmp1, tmp2, sibling]) {
      await f.writeAsBytes([1, 2, 3]);
    }

    await evictSongCacheFile(mainFile.path);
    expect(mainFile.existsSync(), isFalse);
    expect(etagFile.existsSync(), isFalse);
    expect(tmp1.existsSync(), isFalse);
    expect(tmp2.existsSync(), isFalse);
    expect(sibling.existsSync(), isTrue);
  });

  test('pruneSongCacheDir cleans stale tmp, orphan etag, and enforces LRU', () async {
    final dir = await Directory.systemTemp.createTemp('song_prune_376_');
    addTearDown(() => dir.delete(recursive: true));

    final staleTmp = File('${dir.path}${Platform.pathSeparator}mid_a.m4a.tmp.1.0');
    final freshTmp = File('${dir.path}${Platform.pathSeparator}mid_b.m4a.tmp.2.0');
    final orphanEtag = File('${dir.path}${Platform.pathSeparator}mid_gone.m4a.etag');
    final oldest = File('${dir.path}${Platform.pathSeparator}mid_old.m4a');
    final newest = File('${dir.path}${Platform.pathSeparator}mid_new.m4a');

    await staleTmp.writeAsBytes(List.filled(64, 1));
    await freshTmp.writeAsBytes(List.filled(64, 2));
    await orphanEtag.writeAsString('"etag"');
    await oldest.writeAsBytes(List.filled(600, 3));
    await newest.writeAsBytes(List.filled(600, 4));

    final oldTime = DateTime.now().subtract(const Duration(hours: 2));
    staleTmp.setLastModifiedSync(oldTime);
    oldest.setLastModifiedSync(oldTime);

    await pruneSongCacheDir(
      dir,
      maxBytes: 1000,
      tempMaxAge: const Duration(minutes: 10),
    );

    expect(staleTmp.existsSync(), isFalse);
    expect(freshTmp.existsSync(), isTrue);
    expect(orphanEtag.existsSync(), isFalse);
    expect(oldest.existsSync(), isFalse);
    expect(newest.existsSync(), isTrue);
  });

  test('uploadChatMediaFile resets rewind counter after forward progress', () async {
    final dir = await Directory.systemTemp.createTemp('chunk_rewind_376_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}${Platform.pathSeparator}clip.mp4');
    const total = 8 * 1024 * 1024;
    await file.writeAsBytes(List.filled(total, 7));

    var step = 0;
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) {
          step++;
          expect(r.path, '/api/media/chunk');
          // 第 1 次和第 3 次分别模拟服务端要求回退/对齐，期间第 2 次有正向推进。
          final Map<String, dynamic> body = switch (step) {
            1 => {'offset': 0},
            2 => {'offset': 4 * 1024 * 1024},
            3 => {'offset': 4 * 1024 * 1024},
            _ => {'offset': total, 'id': 'mid-376'},
          };
          h.resolve(Response(requestOptions: r, statusCode: 200, data: body));
        },
      ),
    );

    final id = await uploadChatMediaFile(dio, file.path, 'clip.mp4');
    expect(id, 'mid-376');
    expect(step, 4);
  });

  test('LowFreqCache.clearSlotMemory resets in-memory slot retention', () {
    LowFreqCache.clearSlotMemory();
    expect(LowFreqCache.lastUrlOf('avatar:test'), isNull);
  });
}
