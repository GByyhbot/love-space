import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/chat/chat_repository.dart' show chatPageSize;
import 'package:love_space/core/chat/chat_state.dart';
import 'package:love_space/core/config.dart';
import 'package:love_space/core/notify/notified_store.dart';
import 'package:love_space/core/notify/notify_task.dart';
import 'package:love_space/features/chat/chat_list_plan.dart';

void main() {
  final today = DateTime(2026, 12, 22, 12);
  ChatRecord record(String id, {int offset = 0, ChatBody body = const ChatBody()}) {
    final ts = today.millisecondsSinceEpoch / 1000 + offset;
    return ChatRecord(id: id, author: 'a', created: ts, updated: ts, body: body);
  }

  test('长列表复用分组，跨日、身份、消息与会话变化均重算', () {
    final cache = ChatListCache();
    final rows = <ChatRow>[
      for (var i = 0; i < 2000; i++) ChatRecordRow(record('$i', offset: i)),
      const ChatPendingRow(clientId: '1999', content: 'pending'),
    ];
    ChatListPlan project({String user = 'a', DateTime? day, List<ChatRow>? data}) =>
        cache.project(rows: data ?? rows, user: user, history: const [],
            query: '', now: day ?? today);
    final plan = project();
    for (var i = 0; i < 100; i++) {
      expect(project(), same(plan));
    }
    expect(plan.items.whereType<ChatTimeItem>().length, 1);
    expect(plan.indices[(false, '1999')], 0);
    expect(plan.indices[(true, '1999')], 1);
    expect(plan.indices[(true, '0')], 2000);
    final tomorrow = project(day: today.add(const Duration(days: 1)));
    expect(tomorrow.items.whereType<ChatTimeItem>().single.label, startsWith('昨天'));
    project();
    expect(project(user: 'b').items.whereType<ChatMessageItem>().first.mine, isFalse);
    final before = project();
    expect(project(data: [...rows]), isNot(same(before)));
    final fresh = project();
    cache.clear();
    expect(project(), isNot(same(fresh)));
  });

  test('搜索合并历史、引用和待发，排除撤回并保留置顶', () {
    final plan = ChatListCache().project(
      rows: [
        ChatRecordRow(record('1', body: const ChatBody(replyToText: 'Test', pinned: true))),
        ChatRecordRow(record('2', body: const ChatBody(content: 'test', recalled: true))),
        const ChatPendingRow(clientId: '3', content: 'TEST'),
      ],
      history: [record('0', offset: -301, body: const ChatBody(content: 'test'))],
      user: 'a', query: ' tEst ', now: today,
    );
    expect(plan.pinned?.latest.id, '1');
    expect(plan.items.whereType<ChatMessageItem>().map((e) => e.record.id), ['0', '1']);
    expect(plan.items.whereType<ChatTimeItem>().length, 2);
    expect(plan.items.last, isA<ChatUnsentItem>());
  });

  test('满页游标必须前进，时间相同时比较 ID', () {
    final oldest = record('b');
    final page = List.filled(chatPageSize, oldest);
    expect(hasOlderChatPage(page, oldest), isFalse);
    page[0] = record('a');
    expect(hasOlderChatPage(page, oldest), isTrue);
    expect(hasOlderChatPage(page.sublist(0, 1), oldest), isFalse);
  });

  for (final switchRoute in [false, true]) {
    test(switchRoute ? '换线丢弃旧连接迟到的流' : '连接一直等响应头时下轮探测能再次重连', () async {
      var now = today;
      final routes = AppConfig.effectiveRoutes;
      final tokens = <CancelToken>[];
      final stall = Completer<Stream<List<int>>?>();
      final handler = NotifyTaskHandler();
      handler.nowOverride = () => now;
      handler.sendToMainOverride = (_) {};
      handler.statusProbeOverride = () async => 200;
      handler.connectStreamOverride = (token) {
        tokens.add(token);
        return tokens.length == 1 ? stall.future : Future.value(null);
      };
      handler.configureForTest(base: routes.first, token: 'test', myId: 'a',
          store: NotifiedStore('unused'));
      try {
        await handler.probeForTest().timeout(const Duration(seconds: 2));
        expect(tokens, hasLength(1));
        if (switchRoute) {
          handler.onReceiveData({'type': 'route', 'base': routes[1]});
        } else {
          now = now.add(const Duration(seconds: 26));
          await handler.probeForTest();
        }
        expect(tokens, hasLength(2));
        expect(tokens.first.isCancelled, isTrue);
        var listened = false;
        final lateStream = StreamController<List<int>>.broadcast(onListen: () => listened = true);
        stall.complete(lateStream.stream);
        await Future<void>.delayed(Duration.zero);
        expect(listened, isFalse);
        await lateStream.close();
      } finally {
        if (!stall.isCompleted) stall.complete(null);
        await handler.onDestroy(now, false);
      }
    });
  }
}
