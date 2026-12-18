import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/chat/chat_media.dart';
import 'package:love_space/features/settings/backups_api.dart';

void main() {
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
