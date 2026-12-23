import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/chat/chat_media.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Dio dio;
  late String mid;
  late List<(RequestOptions, RequestInterceptorHandler)> requests;
  late StreamController<int> incoming;

  setUp(() {
    mid = 'race_${DateTime.now().microsecondsSinceEpoch}';
    dio = Dio(BaseOptions(baseUrl: 'https://test.local'));
    requests = [];
    incoming = StreamController<int>.broadcast();
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      requests.add((options, handler));
      incoming.add(requests.length);
    }));
  });
  tearDown(() async {
    await incoming.close();
    dio.close(force: true);
    await clearSongCache(mid);
  });

  Future<String> play({bool background = false}) => downloadAudioToCache(
    dio,
    cacheKey: 'mid_$mid',
    urlPath: '/media/$mid',
    revalidateInBackground: background,
  );

  void reply(int i, {String? range, String? tag}) {
    final (options, handler) = requests[i];
    handler.resolve(Response(
      requestOptions: options,
      statusCode: range == null ? 200 : 206,
      headers: Headers.fromMap({
        if (range != null) 'content-range': [range],
        if (tag != null) 'etag': [tag],
      }),
      data: [i, i],
    ));
  }

  test('同曲并发下载合并，部分响应失败后可重试完整 206', () async {
    final started = incoming.stream.first;
    final both = Future.wait([play(), play()]);
    await started;
    reply(0, range: 'bytes 0-1/9');
    await expectLater(both, throwsA(isA<Exception>()));
    expect(requests, hasLength(1));
    final retryStarted = incoming.stream.first;
    final retry = play();
    await retryStarted;
    reply(1, range: 'bytes 0-1/2');
    expect(await File(await retry).readAsBytes(), [1, 1]);
  });

  test('清缓存后旧请求迟到，不得回写或移除新任务', () async {
    final started = incoming.stream.first;
    final old = play();
    await started;
    await clearSongCache(mid);
    final newStarted = incoming.stream.first;
    final fresh = play();
    await newStarted;
    reply(1, tag: 'new');
    final path = await fresh;
    reply(0, tag: 'old');
    await expectLater(old, throwsStateError);
    expect(await File(path).readAsBytes(), [1, 1]);
    expect(await File('$path.etag').readAsString(), 'new');
  });

  test('后台刷新与前台校验共享请求，无新 ETag 时清除旧标记', () async {
    final started = incoming.stream.first;
    final first = play();
    await started;
    reply(0, tag: 'v1');
    final path = await first;
    final refreshing = incoming.stream.first;
    expect(await play(background: true), path);
    await refreshing;
    expect(requests.last.$1.headers['If-None-Match'], 'v1');
    final foreground = play();
    await Future<void>.delayed(Duration.zero);
    reply(1);
    expect(await foreground, path);
    expect(requests, hasLength(2));
    expect(await File(path).readAsBytes(), [1, 1]);
    expect(await File('$path.etag').exists(), isFalse);
  });
}
