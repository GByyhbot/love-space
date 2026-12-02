/// 2.9.9 守卫：
/// 1. 源码护栏：composer_sheet.dart 与 photo_upload_sheet.dart 彻底移除「音频」tile、
///    _pickFromLibrary 与 fetchMediaLibrary 调用；
/// 2. extractLocalAudioMeta 纯函数：无标签取文件名去扩展名+歌手空串；可读 ID3v2
///    UTF-8 / UTF-16 标签优先取标签；损坏字节绝不抛错卡住上传；
/// 3. ComposerSongSheet UI：「本地上传」页签（Key('song-tab-local')）与上传按钮
///    （Key('song-local-upload-btn')）在 393 宽零溢出；
/// 4. 端到端闭环：选本地音频 → validateUploadFile + uploadMedia → POST /api/records
///    kind='music' 自动进库 → 自动切回「库音乐」立即可选并回传 {title,artist,mid,...}；
/// 5. 失败隔离：违规后缀在预检拦截（不上传、不写库）；上传或写库失败走 toast
///    且绝不留半成品进库。
library;

import 'dart:convert' show ascii, utf8;
import 'dart:io' show File;
import 'dart:typed_data' show Uint8List;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/features/chat/chat_toast.dart' show chatToastProvider;
import 'package:love_space/features/timeline/composer_song_sheet.dart';
import 'package:love_space/features/together/together_controller.dart';

class _SongFakeAdapter implements HttpClientAdapter {
  _SongFakeAdapter({this.postError});

  final String? postError;
  final List<Map<String, dynamic>> serverRecords = [];
  final List<({String method, String path, dynamic data})> requests = [];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add((method: options.method, path: options.uri.path, data: options.data));

    if (options.uri.path == '/api/records' && options.method == 'GET') {
      return ResponseBody.fromString(
        _jsonEncode(serverRecords),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }

    if (options.uri.path == '/api/records' && options.method == 'POST') {
      if (postError != null) {
        return ResponseBody.fromString(
          '{"detail":"$postError"}',
          400,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      }
      final map = Map<String, dynamic>.from(options.data as Map);
      final body = Map<String, dynamic>.from(map['body'] as Map);
      final mids = (body['media'] as List?) ?? const [];
      final rec = <String, dynamic>{
        'id': 'rec_${serverRecords.length + 1}',
        'kind': map['kind'],
        'author': 'u1',
        'created': 1000.0 + serverRecords.length,
        'body': body,
        'media': [
          for (final mid in mids)
            {
              'id': mid.toString(),
              'name': '${body['title'] ?? 'song'}.mp3',
              'mime': 'audio/mpeg',
              'status': 'ready',
              'preview': '',
            },
        ],
      };
      serverRecords.insert(0, rec);
      return ResponseBody.fromString(
        '{"id":"${rec['id']}"}',
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );
    }

    return ResponseBody.fromString('[]', 200, headers: {
      Headers.contentTypeHeader: ['application/json'],
    });
  }

  static String _jsonEncode(Object? value) {
    if (value == null) return 'null';
    if (value is bool || value is num) return value.toString();
    if (value is String) {
      return '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
    }
    if (value is List) {
      return '[${value.map(_jsonEncode).join(',')}]';
    }
    if (value is Map) {
      final entries = value.entries
          .map((e) => '${_jsonEncode(e.key.toString())}:${_jsonEncode(e.value)}')
          .join(',');
      return '{$entries}';
    }
    return '"$value"';
  }
}

List<int> _buildId3v24Utf8({String? title, String? artist}) {
  final frames = <int>[];
  void addFrame(String id, String value) {
    final payload = <int>[3, ...utf8.encode(value)]; // enc=3 (UTF-8)
    frames.addAll(ascii.encode(id));
    frames.addAll(_synchsafe(payload.length));
    frames.addAll([0, 0]); // flags
    frames.addAll(payload);
  }

  if (title != null) addFrame('TIT2', title);
  if (artist != null) addFrame('TPE1', artist);

  return <int>[
    0x49, 0x44, 0x33, // 'ID3'
    4, 0, // v2.4.0
    0, // flags
    ..._synchsafe(frames.length),
    ...frames,
  ];
}

List<int> _synchsafe(int v) => [
      (v >> 21) & 0x7f,
      (v >> 14) & 0x7f,
      (v >> 7) & 0x7f,
      v & 0x7f,
    ];

void main() {
  test('① 源码护栏：下线误导「音频」tile 与 _pickFromLibrary/fetchMediaLibrary', () {
    final composer = File('lib/features/timeline/composer_sheet.dart')
        .readAsStringSync();
    final photoSheet = File('lib/features/timeline/photo_upload_sheet.dart')
        .readAsStringSync();

    for (final src in [composer, photoSheet]) {
      expect(src.contains('_pickFromLibrary'), isFalse);
      expect(src.contains('fetchMediaLibrary'), isFalse);
      expect(src.contains("'音频'"), isFalse);
    }
  });

  group('② extractLocalAudioMeta 纯函数', () {
    test('无标签音频：取去扩展名文件名，歌手为空串', () {
      final meta = extractLocalAudioMeta('/storage/emulated/0/Music/晚安电台.m4a',
          const [0, 1, 2, 3, 4]);
      expect(meta.title, '晚安电台');
      expect(meta.artist, '');
    });

    test('可读 ID3v2 标签：优先取歌名与歌手', () {
      final bytes = _buildId3v24Utf8(title: '晴天', artist: '周杰伦');
      final meta = extractLocalAudioMeta('track01.mp3', bytes);
      expect(meta.title, '晴天');
      expect(meta.artist, '周杰伦');
    });

    test('损坏/截断 ID3 头：绝不抛错并安静回退文件名', () {
      final corrupt = <int>[0x49, 0x44, 0x33, 4, 0, 0x40, 0x7f, 0x7f, 0x7f, 0x7f, 0xff];
      final meta = extractLocalAudioMeta('fallback_song.mp3', corrupt);
      expect(meta.title, 'fallback_song');
      expect(meta.artist, '');
    });
  });

  group('③ 本地上传与自动进库交互闭环', () {
    testWidgets('呈现「本地上传」页签，上传落 kind=music 并自动进「库音乐」且可选回传',
        (tester) async {
      tester.view.physicalSize = const Size(393, 859);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final adapter = _SongFakeAdapter();
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      var uploadCount = 0;
      Map<String, dynamic>? poppedResult;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [api.dioProvider.overrideWith((ref) async => dio)],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    onPressed: () async {
                      poppedResult = await showModalBottomSheet<Map<String, dynamic>>(
                        context: ctx,
                        isScrollControlled: true,
                        builder: (_) => ComposerSongSheet(
                          pickAudioFiles: () async => [
                            PickedLocalAudio(
                              filename: 'demo_raw.mp3',
                              bytes: _buildId3v24Utf8(
                                  title: '星海来信', artist: '林深'),
                            ),
                          ],
                          uploadMedia: (_, filename, bytes, {onProgress}) async {
                            uploadCount++;
                            onProgress?.call(1.0);
                            return 'mid-local-audio-1';
                          },
                        ),
                      );
                    },
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('song-tab-library')), findsOneWidget);
      expect(find.byKey(const Key('song-tab-online')), findsOneWidget);
      expect(find.byKey(const Key('song-tab-local')), findsOneWidget);

      await tester.tap(find.byKey(const Key('song-tab-local')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('song-local-upload-btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('song-local-upload-btn')));
      await tester.pumpAndSettle();

      expect(uploadCount, 1);
      final postReq = adapter.requests
          .where((r) => r.method == 'POST' && r.path == '/api/records')
          .single;
      final postMap = postReq.data as Map;
      expect(postMap['kind'], 'music');
      expect(postMap['body']['title'], '星海来信');
      expect(postMap['body']['content'], '林深');
      expect(postMap['body']['media'], ['mid-local-audio-1']);

      // 自动切回库音乐并能点选传回 Composer
      expect(find.text('星海来信'), findsOneWidget);
      await tester.tap(find.text('星海来信'));
      await tester.pumpAndSettle();

      expect(poppedResult, isNotNull);
      expect(poppedResult!['title'], '星海来信');
      expect(poppedResult!['artist'], '林深');
      expect(poppedResult!['mid'], 'mid-local-audio-1');
    });

    testWidgets('违规文件在预检拦截且写库失败不留半成品', (tester) async {
      final adapter = _SongFakeAdapter(postError: '磁盘写入失败');
      final dio = Dio(BaseOptions(baseUrl: 'https://test.local'))
        ..httpClientAdapter = adapter;
      var uploadCalls = 0;

      final container = ProviderContainer(
        overrides: [api.dioProvider.overrideWith((ref) async => dio)],
      );
      addTearDown(container.dispose);

      // 1) 非白名单扩展名在预检即被拒绝，不触发上传与 POST /api/records
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: ComposerSongSheet(
                pickAudioFiles: () async => const [
                  PickedLocalAudio(
                    filename: 'malware.exe',
                    bytes: [1, 2, 3, 4],
                  ),
                ],
                uploadMedia: (_, _, _, {onProgress}) async {
                  uploadCalls++;
                  return 'mid-should-not-run';
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('song-tab-local')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('song-local-upload-btn')));
      await tester.pumpAndSettle();

      expect(uploadCalls, 0);
      expect(adapter.serverRecords, isEmpty);
      expect(container.read(chatToastProvider)?.text, isNotNull);
      await tester.pump(const Duration(seconds: 3));

      // 2) 合法 mp3 上传成功但 POST /api/records 400 失败 → 不留半成品进库
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: ComposerSongSheet(
                pickAudioFiles: () async => const [
                  PickedLocalAudio(
                    filename: 'clean_song.mp3',
                    bytes: [1, 2, 3, 4],
                  ),
                ],
                uploadMedia: (_, _, _, {onProgress}) async {
                  uploadCalls++;
                  return 'mid-orphan-299';
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('song-tab-local')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('song-local-upload-btn')));
      await tester.pumpAndSettle();

      expect(uploadCalls, 1);
      expect(container.read(togetherControllerProvider).records, isEmpty);
      expect(find.textContaining('写入歌单失败'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });
  });
}
