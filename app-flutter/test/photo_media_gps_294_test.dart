/// 2.9.4 原图定位 MediaStore 路线 · 端侧守卫测试。
///
/// 覆盖：
/// 1. ChatLocalFile 带/不带 gpsLat/gpsLng 的 JSON 往返兼容；
/// 2. uploadChatMedia 仅在成对合法坐标时附带 gps_lat / gps_lng；
/// 3. Manifest 权限、file_picker 显式关压缩、双端文案与 HyperOS 兼容要点守卫。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart';
import 'package:love_space/core/chat/chat_media.dart';
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/media/photo_loc_permission.dart';

class _MultipartCaptureAdapter implements HttpClientAdapter {
  final List<String> bodies = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final chunks = <int>[];
    if (requestStream != null) {
      await for (final part in requestStream) {
        chunks.addAll(part);
      }
    }
    bodies.add(utf8.decode(chunks, allowMalformed: true));
    return ResponseBody.fromString(
      jsonEncode({
        'id': 'mid-294',
        'mime': 'image/jpeg',
        'name': 'a.jpg',
        'status': 'pending',
      }),
      200,
      headers: {Headers.contentTypeHeader: const ['application/json']},
    );
  }
}

void main() {
  group('ChatLocalFile JSON 兼容', () {
    test('无坐标时省略 gps_lat / gps_lng 键（向后兼容旧缓存）', () {
      const f = ChatLocalFile(path: '/tmp/a.jpg', name: 'a.jpg');
      final j = f.toJson();
      expect(j.containsKey('gps_lat'), isFalse);
      expect(j.containsKey('gps_lng'), isFalse);

      final parsed = ChatLocalFile.fromJson({'path': '/tmp/a.jpg', 'name': 'a.jpg'});
      expect(parsed.gpsLat, isNull);
      expect(parsed.gpsLng, isNull);
    });

    test('带坐标时往返保留双精度经纬度', () {
      const f = ChatLocalFile(
        path: '/tmp/b.jpg',
        name: 'b.jpg',
        gpsLat: 31.230412,
        gpsLng: 121.473701,
      );
      final j = f.toJson();
      expect(j['gps_lat'], 31.230412);
      expect(j['gps_lng'], 121.473701);

      final parsed = ChatLocalFile.fromJson(j);
      expect(parsed.gpsLat, closeTo(31.230412, 1e-7));
      expect(parsed.gpsLng, closeTo(121.473701, 1e-7));
    });
  });

  group('uploadChatMedia 坐标随传门控', () {
    Dio buildDio(_MultipartCaptureAdapter adapter) => Dio(BaseOptions(
          baseUrl: 'https://test.local',
          validateStatus: validateAppStatus,
        ))..httpClientAdapter = adapter;

    test('成对合法坐标时 multipart 附带 gps_lat 与 gps_lng', () async {
      final adapter = _MultipartCaptureAdapter();
      final mid = await uploadChatMedia(
        buildDio(adapter),
        'photo.jpg',
        [0xFF, 0xD8, 0xFF],
        gpsLat: 31.2304,
        gpsLng: 121.4737,
      );
      expect(mid, 'mid-294');
      final body = adapter.bodies.single;
      expect(body.contains('name="gps_lat"'), isTrue);
      expect(body.contains('31.2304'), isTrue);
      expect(body.contains('name="gps_lng"'), isTrue);
      expect(body.contains('121.4737'), isTrue);
    });

    test('不传 / 单边 / (0,0) / 越界时绝不附带 gps_lat / gps_lng', () async {
      final adapter = _MultipartCaptureAdapter();
      final dio = buildDio(adapter);

      await uploadChatMedia(dio, 'p1.jpg', [1, 2, 3]);
      await uploadChatMedia(dio, 'p2.jpg', [1, 2, 3], gpsLat: 31.2);
      await uploadChatMedia(dio, 'p3.jpg', [1, 2, 3], gpsLng: 121.4);
      await uploadChatMedia(dio, 'p4.jpg', [1, 2, 3], gpsLat: 0.0, gpsLng: 0.0);
      await uploadChatMedia(dio, 'p5.jpg', [1, 2, 3], gpsLat: 91.0, gpsLng: 121.4);
      await uploadChatMedia(dio, 'p6.jpg', [1, 2, 3], gpsLat: 31.2, gpsLng: 181.0);

      expect(adapter.bodies, hasLength(6));
      for (final body in adapter.bodies) {
        expect(body.contains('name="gps_lat"'), isFalse);
        expect(body.contains('name="gps_lng"'), isFalse);
      }
    });

    test('resolveGps 非 Android 平台静默返回 null', () async {
      final res = await PhotoLocPermissionGate.resolveGps(
        uri: 'content://media/external/images/media/1000215561',
        path: '/tmp/nonexistent.jpg',
        name: '1000215561.jpg',
        size: 123,
      );
      expect(res, isNull);
    });
  });

  group('2.9.4 结构与 HyperOS 权限守卫', () {
    String read(String p) => File(p).readAsStringSync();

    test('Manifest 声明 READ_MEDIA_IMAGES / READ_EXTERNAL_STORAGE(maxSdk=32) / ACCESS_MEDIA_LOCATION', () {
      final m = read('android/app/src/main/AndroidManifest.xml');
      expect(m.contains('android.permission.READ_MEDIA_IMAGES'), isTrue);
      expect(m.contains('android.permission.READ_EXTERNAL_STORAGE'), isTrue);
      expect(m.contains('android.permission.ACCESS_MEDIA_LOCATION'), isTrue);
    });

    test('composer_sheet 显式禁止 file_picker 默认压缩并走 resolveGps 透传', () {
      final src = read('lib/features/timeline/composer_sheet.dart');
      expect(src.contains('allowCompression: false'), isTrue);
      expect(src.contains('compressionQuality: 0'), isTrue);
      expect(src.contains('PhotoLocPermissionGate.resolveGps'), isTrue);
      expect(src.contains('f.identifier'), isTrue);
    });

    test('photo_upload_sheet 与 composer_sheet 透传 gpsLat / gpsLng', () {
      final c = read('lib/features/timeline/composer_sheet.dart');
      final p = read('lib/features/timeline/photo_upload_sheet.dart');
      expect(c.contains('gpsLat: m.localFile.gpsLat'), isTrue);
      expect(c.contains('gpsLng: m.localFile.gpsLng'), isTrue);
      expect(p.contains('gpsLat: m.localFile.gpsLat'), isTrue);
      expect(p.contains('gpsLng: m.localFile.gpsLng'), isTrue);
    });
  });
}
