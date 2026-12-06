/// 2.8.4 缺陷一护栏：编辑已有记录时，附件必须与新建态同形态预览。
///
/// 报障现象：编辑页只显示 `media:fa719…` 这种原始 token 芯片，无缩略图、
/// 点不开——已添加的图/视频/音频只能盲删或盲留。
/// 根因：`_initFromEditRecord` 把 body.media 的 id 塞进 `localFile.name`
/// 当文件名显示，而渲染层只画名字。
///
/// 这里钉死三件事：
/// ① token 原文不再出现在界面上；
/// ② 图片给缩略图且可点开查看器；
/// ③ 视频 / 音频各自可达预览入口（VideoCardView / 音频试听块）。
library;

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/features/chat/media_bubble_widgets.dart'
    show MediaImageView, VideoCardView;
import 'package:love_space/features/timeline/composer_sheet.dart';
import 'package:love_space/features/timeline/image_viewer.dart'
    show ImageViewerPage;

/// 任何 GET 都回空数组：composer 初始化时只会拉相册等列表，本测试不关心。
class _QuietAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<List<int>>? requestStream, Future<void>? cancelFuture) async {
    return ResponseBody.fromString(jsonEncode(<Object>[]), 200, headers: {
      Headers.contentTypeHeader: const <String>['application/json'],
    });
  }
}

api.Record _record(String mid, String mime, String name) => api.Record.fromJson(
      <String, dynamic>{
        'id': 'r1',
        'kind': 'post',
        'author': 'u1',
        'created': 1700000000.0,
        'body': <String, dynamic>{
          'content': '海边的一天',
          'media': <String>[mid],
        },
        // 服务端 serialize_many 会带 media 元数据（id/mime/name）
        'media': <Object>[
          <String, dynamic>{'id': mid, 'mime': mime, 'name': name},
        ],
      },
    );

Future<void> _openEdit(WidgetTester tester, api.Record rec) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [
      api.dioProvider.overrideWith((ref) async =>
          Dio(BaseOptions(baseUrl: 'https://test.local'))
            ..httpClientAdapter = _QuietAdapter()),
    ],
    child: const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
  ));
  final ctx = tester.element(find.byType(Scaffold));
  showComposerSheet(ctx, editRecord: rec, editKind: rec.kind);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('编辑态带图：四列网格缩略图、无文件名、角标删除热区 ≥40dp 且可点开查看器', (tester) async {
    await _openEdit(tester, _record('m-img', 'image/jpeg', '海边.jpg'));

    final grid = tester.widget<GridView>(
      find.byKey(const Key('composer-media-grid')),
    );
    expect(
      (grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount)
          .crossAxisCount,
      4,
      reason: '待上传区必须是四列网格',
    );
    expect(find.byType(MediaImageView), findsOneWidget,
        reason: '已有图片必须有缩略图，不能退化成 token 芯片');
    expect(find.text('海边.jpg'), findsNothing, reason: '图片缩略图不显示文件名');
    expect(find.textContaining('media:m-img'), findsNothing,
        reason: 'token 原文不许直接露给用户');
    final removeSize =
        tester.getSize(find.byKey(const ValueKey('composer-media-remove-0')));
    expect(removeSize.width, greaterThanOrEqualTo(40));
    expect(removeSize.height, greaterThanOrEqualTo(40));

    // 点击缩略图 → 既有全屏查看器
    await tester.tap(find.byKey(const ValueKey('composer-media-open-m-img')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(ImageViewerPage), findsOneWidget,
        reason: '点击应打开既有查看器');
  });

  testWidgets('编辑态带视频：四列网格出现视频卡片与居中播放按钮且不显示文件名', (tester) async {
    await _openEdit(tester, _record('m-vid', 'video/mp4', '浪.mp4'));

    expect(find.byType(VideoCardView), findsOneWidget,
        reason: '已有视频必须有封面/播放入口');
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget,
        reason: '视频缩略图中心必须有播放按钮');
    expect(find.text('浪.mp4'), findsNothing, reason: '视频缩略图不显示文件名');
    expect(find.textContaining('media:m-vid'), findsNothing);
  });

  testWidgets('编辑态带音频：出现试听块', (tester) async {
    await _openEdit(tester, _record('m-aud', 'audio/mp4', '海浪声.m4a'));

    expect(find.byKey(const ValueKey('composer-media-audio-m-aud')),
        findsOneWidget, reason: '已有音频必须可试听');
    expect(find.textContaining('media:m-aud'), findsNothing);
  });

  testWidgets('新建态预填媒体进四列网格且不露 token 与文件名', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        api.dioProvider.overrideWith((ref) async =>
            Dio(BaseOptions(baseUrl: 'https://test.local'))
              ..httpClientAdapter = _QuietAdapter()),
      ],
      child: const MaterialApp(home: Scaffold(body: SizedBox.shrink())),
    ));
    final ctx = tester.element(find.byType(Scaffold));
    showComposerSheet(ctx,
        initialContent: '带图的悄悄话', initialMediaIds: const <String>['x-1']);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('composer-media-grid')), findsOneWidget);
    expect(find.textContaining('media:x-1'), findsNothing,
        reason: '预填路径同样不许露 token');
    expect(find.text('附件'), findsNothing, reason: '图片缩略图不显示文件名');
  });
}
