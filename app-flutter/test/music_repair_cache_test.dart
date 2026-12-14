import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/chat/chat_media.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('音乐缓存通过 ETag 复用，换歌后同一个 mid 更新音频', () async {
    final mid = 'repair_${DateTime.now().microsecondsSinceEpoch}';
    addTearDown(() => clearSongCache(mid));
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'));
    var version = 1;
    final sent = <Object?>[];
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      final tag = '"$version"';
      final previous = options.headers['If-None-Match'];
      sent.add(previous);
      handler.resolve(Response(
        requestOptions: options,
        statusCode: tag == previous ? 304 : 200,
        headers: Headers.fromMap({'etag': [tag]}),
        data: tag == previous ? null : [version],
      ));
    }));
    Future<List<int>> play() async {
      final path = await downloadAudioToCache(dio, cacheKey:'mid_$mid', urlPath:'/media/$mid');
      return File(path).readAsBytes();
    }
    expect(await play(), [1]);
    expect(await play(), [1]);
    version = 2;
    expect(await play(), [2]);
    expect(sent, [null, '"1"', '"1"']);
  });
}