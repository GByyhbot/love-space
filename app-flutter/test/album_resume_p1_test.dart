import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/chat/chat_media.dart';
import 'package:love_space/features/settings/backups_api.dart';
import 'package:love_space/features/timeline/photo_upload_sheet.dart';

void main() {
  test('同批重试复用编号，换相册、增删、重排使用不同编号', () {
    final batches = AlbumSubmissions();
    final first = batches.idFor('a', ['1', '2']);
    expect(batches.idFor('b', ['1', '2']), isNot(first));
    expect(batches.idFor('a', ['2', '1']), isNot(first));
    expect(batches.idFor('a', ['1']), isNot(first));
    expect(batches.idFor('a', ['1', '2']), first);
    expect(batches.idFor(null, ['1']), batches.idFor('', ['1']));
  });

  test('相册回执必须对应本批、目标分类和完整附件，兼容服务端按原顺序去重', () {
    final batches = AlbumSubmissions();
    const ids = ['1', '2', '1'];
    final record = {
      'id': 'r', 'kind': 'post', 'client_id': batches.idFor('a', ids),
      'body': {'album_only': true, 'album': 'a', 'media': ['1', '2']},
    };
    expect(batches.accepts(record, 'a', ids), isTrue);
    expect(batches.accepts({}, 'a', ids), isFalse);
    expect(batches.accepts({...record, 'client_id': 'old'}, 'a', ids), isFalse);
    for (final body in [
      {'album_only': true, 'album': 'b', 'media': ['1', '2']},
      {'album_only': true, 'album': 'a', 'media': ['1']},
      {'album_only': false, 'album': 'a', 'media': ['1', '2']},
    ]) {
      expect(batches.accepts({...record, 'body': body}, 'a', ids), isFalse);
    }
  });

  for (final mode in ['complete', 'empty', 'invalid', 'chunk']) {
    test('视频续传回执检查 $mode', () async {
      final dir = await Directory.systemTemp.createTemp('resume368');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/clip.mp4');
      const size = 2 * 1024 * 1024;
      await file.writeAsBytes(List.filled(size, 1));
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'));
      var requests = 0;
      final progress = <double>[];
      dio.interceptors.add(InterceptorsWrapper(onRequest: (o, handler) {
        requests++;
        handler.resolve(Response(requestOptions: o, statusCode: 200, data: {
          'offset': mode == 'invalid' ? size + 1 : mode == 'chunk' && requests == 1 ? 0 : size,
          'id': mode == 'complete' ? 'video' : ' ',
        }));
      }));
      final result = uploadChatMediaFile(dio, file.path, 'clip.mp4',
          albumUpload: true, onProgress: progress.add);
      if (mode == 'complete') {
        expect(await result, 'video');
        expect(progress, [1.0]);
      } else {
        await expectLater(result, throwsA(isA<MediaValidationError>()));
        expect(progress, isNot(contains(1.0)));
      }
      expect(requests, mode == 'chunk' ? 2 : 1);
    });
  }

  test('相册上传先查询进度，从已确认的位置继续发送', () async {
    final dir = await Directory.systemTemp.createTemp('album-p1');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/photo.jpg');
    const size = 3 * 1024 * 1024;
    await file.writeAsBytes(List.filled(size, 12));
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'));
    final offsets = <int>[];
    dio.interceptors.add(InterceptorsWrapper(onRequest: (o, handler) {
      if (o.path == '/api/media/chunk/status') {
        handler.resolve(Response(requestOptions: o, statusCode: 200, data: {'offset': 2097152}));
        return;
      }
      expect(o.path, '/api/media/chunk');
      final data = o.data as FormData;
      offsets.add(int.parse(Map.fromEntries(data.fields)['offset']!));
      expect(data.files.single.value.length, size - 2097152);
      handler.resolve(Response(requestOptions: o, statusCode: 200, data: {'offset': size, 'id': 'done'}));
    }));
    expect(await uploadChatMediaFile(dio, file.path, 'photo.jpg', albumUpload: true), 'done');
    expect(offsets, [2097152]);
  });

  test('旧服务端不虚构可清理容量，新服务端按分区展示', () {
    expect(StorageUsage.fromJson({}).partialBytes, isNull);
    final usage = StorageUsage.fromJson({
      'media_by_zone': {'album': 83},
      'partial_uploads': {'bytes': 70, 'reclaimable': 42},
    });
    expect(usage.albumBytes, 83);
    expect(usage.partialBytes, 70);
    expect(usage.reclaimable, 42);
  });
}
