import '../../core/chat/chat_models.dart';
import '../../core/chat/chat_repository.dart' show mergeChats;
import '../../core/chat/chat_state.dart';
import '../../core/chat/chat_time.dart';

sealed class ChatDisplayItem {
  const ChatDisplayItem();
}

final class ChatTimeItem extends ChatDisplayItem {
  const ChatTimeItem(this.label);
  final String label;
}

final class ChatMessageItem extends ChatDisplayItem {
  const ChatMessageItem(this.record, {required this.mine});
  final ChatRecord record;
  final bool mine;
}

final class ChatUnsentItem extends ChatDisplayItem {
  const ChatUnsentItem(this.row);
  final ChatPendingRow row;
}

typedef PinnedSummary = ({ChatRecord latest, int total});

final class ChatListPlan {
  ChatListPlan._(this.items, this.indices, this.pinned);

  final List<ChatDisplayItem> items;
  // ListView 使用 reverse，构建索引与时间顺序相反。
  final Map<(bool, String), int> indices;
  final PinnedSummary? pinned;
}

/// 仅在当前页面保留最近一次结果。控制器通过替换列表发布数据，
/// 输入状态、按压和播放状态变化不需要重新合并或格式化整段历史。
final class ChatListCache {
  List<ChatRow>? _rows;
  List<ChatRecord>? _history;
  String? _user;
  String? _query;
  DateTime? _day;
  ChatListPlan? _plan;

  void clear() {
    _rows = null;
    _history = null;
    _query = null;
    _user = null;
    _day = null;
    _plan = null;
  }

  ChatListPlan project({
    required List<ChatRow> rows,
    required String user,
    required List<ChatRecord> history,
    required String query,
    required DateTime now,
  }) {
    final q = query.trim().toLowerCase();
    final day = DateTime(now.year, now.month, now.day);
    if (_plan != null &&
        identical(rows, _rows) &&
        identical(history, _history) &&
        _user == user &&
        _query == q &&
        _day == day) {
      return _plan!;
    }
    final live = rows.whereType<ChatRecordRow>().map((r) => r.record).toList();
    final pinned = pinnedBarInfo(live);
    final visible = q.isEmpty ? rows : <ChatRow>[
      for (final record in mergeChats(history, live).merged)
        if (!record.body.recalled &&
            (record.body.content.toLowerCase().contains(q) ||
                (record.body.replyToText ?? '').toLowerCase().contains(q)))
          ChatRecordRow(record),
      for (final row in rows.whereType<ChatPendingRow>())
        if (row.content.toLowerCase().contains(q)) row,
    ];
    final items = <ChatDisplayItem>[];
    final positions = <(bool, String), int>{};
    double? lastTs;
    for (final row in visible) {
      switch (row) {
        case ChatRecordRow(:final record):
          final label = chatTimeLabel(record.created, lastTs, now: () => now);
          lastTs = record.created;
          if (label != null) items.add(ChatTimeItem(label));
          positions[(true, record.id)] = items.length;
          items.add(ChatMessageItem(record, mine: record.author == user));
        case ChatPendingRow():
          positions[(false, row.clientId)] = items.length;
          items.add(ChatUnsentItem(row));
      }
    }
    positions.updateAll((_, index) => items.length - 1 - index);
    _rows = rows;
    _history = history;
    _user = user;
    _query = q;
    _day = day;
    return _plan = ChatListPlan._(items, positions, pinned);
  }
}
