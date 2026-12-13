import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/chat/chat_media.dart';
import 'package:love_space/features/chat/album_picker_sheet.dart';
import 'package:love_space/features/chat/song_picker_sheet.dart';

Future<void> open(
  WidgetTester t, {
  required bool album,
  required FutureOr<(int, Object)> Function() reply,
}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(320, 560);
  addTearDown(t.view.reset);
  final dio = Dio(
    BaseOptions(
      baseUrl: 'https://test.local',
      validateStatus: api.validateAppStatus,
    ),
  );
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (o, h) async {
        final (status, data) = await reply();
        h.resolve(Response(requestOptions: o, statusCode: status, data: data));
      },
    ),
  );
  await t.pumpWidget(
    ProviderScope(
      overrides: [
        api.dioProvider.overrideWith((ref) async => dio),
        chatBaseProvider.overrideWith((ref) => Completer<String>().future),
        mediaCookieHeadersProvider.overrideWith((ref) async => {}),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                if (album) {
                  showAlbumPicker(context, onSend: (_, _) {}, onUpload: () {});
                } else {
                  showSongPicker(context);
                }
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.text('打开'));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('搜歌请求失败后重试，兼容字符串时长', (t) async {
    var failed = true;
    await open(
      t,
      album: false,
      reply: () => failed
          ? (403, {'detail': '无法读取曲库'})
          : (
              200,
              {
                'items': [
                  {'title': '晚安', 'dur': '123.5'},
                ],
              },
            ),
    );
    await t.enterText(find.byType(TextField), '晚安');
    await t.pump(const Duration(milliseconds: 500));
    await t.pumpAndSettle();
    expect(find.text('无法读取曲库'), findsOneWidget);
    failed = false;
    await t.tap(find.text('重试'));
    await t.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '晚安'), findsOneWidget);
  });

  testWidgets('选图遇到 403 可在原面板重试', (t) async {
    var failed = true;
    await open(
      t,
      album: true,
      reply: () => failed
          ? (403, {'detail': '无法读取照片'})
          : (
              200,
              [
                {'id': 'p', 'created': '123'},
              ],
            ),
    );
    expect(find.text('无法读取照片'), findsOneWidget);
    failed = false;
    await t.tap(find.text('重试'));
    await t.pumpAndSettle();
    expect(find.text('相册里 1 张'), findsOneWidget);
  });
  testWidgets('小屏选图输入说明时发送按钮在键盘上方', (t) async {
    await open(
      t,
      album: true,
      reply: () => (
        200,
        [
          {'id': 'p'},
        ],
      ),
    );
    await t.tapAt(t.getTopLeft(find.byType(GridView)) + const Offset(40, 40));
    await t.pumpAndSettle();
    expect(find.text('发送 1'), findsOneWidget);
    await t.showKeyboard(find.byType(TextField));
    t.view.viewInsets = const FakeViewPadding(bottom: 390);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(t.getBottomRight(find.text('发送 1')).dy, lessThanOrEqualTo(170));
  });
  testWidgets('搜歌清空输入立刻结束等待，旧响应不覆盖空态', (t) async {
    final gate = Completer<(int, Object)>();
    await open(t, album: false, reply: () => gate.future);
    await t.enterText(find.byType(TextField), '歌');
    await t.pump(const Duration(milliseconds: 550));
    await t.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await t.enterText(find.byType(TextField), '');
    gate.complete((
      200,
      {
        'items': [
          {'title': '旧结果'},
        ],
      },
    ));
    await t.pump(const Duration(milliseconds: 550));
    await t.pump();
    expect(find.text('输入歌名或歌手，开始搜。'), findsOneWidget);
    expect(find.text('旧结果'), findsNothing);
  });
  testWidgets('小屏搜歌可输入且可关闭', (t) async {
    await open(t, album: false, reply: () => (200, {'items': []}));
    await t.showKeyboard(find.byType(TextField));
    t.view.viewInsets = const FakeViewPadding(bottom: 390);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(t.getBottomRight(find.byType(TextField)).dy, lessThanOrEqualTo(170));
  });
}
