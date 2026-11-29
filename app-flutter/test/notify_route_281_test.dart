/// 2.8.1 点击直达 · 落点判定纯函数单测。
///
/// 通知行只有 event + record_id，kind 由点击时 `GET /api/records/{rid}` 取到
/// 记录后判定；这里覆盖映射表全部分支 + 冷启动 payload 往返。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/notify/notify_decision.dart';

void main() {
  group('2.8.1 · noticeTargetOf 按 kind 分流', () {
    test('event=chat → 聊天页（不吃兜底弹层）', () {
      final t = noticeTargetOf('chat', '');
      expect(t.kind, NoticeTargetKind.route);
      expect(t.route, '/messages');
      // 即便带了 rid 也优先按 event 走聊天页
      expect(noticeTargetOf('chat', 'rid').route, '/messages');
    });

    test('event=peer（报备/SOS）→ 报备详情页', () {
      final t = noticeTargetOf('peer', '');
      expect(t.kind, NoticeTargetKind.route);
      expect(t.route, '/together/peer-report');
    });

    test('kind=anniversary → 纪念日列表页（不是记录弹层）', () {
      final t = noticeTargetOf('activity', 'rid', 'anniversary');
      expect(t.kind, NoticeTargetKind.route);
      expect(t.route, '/together/anniversary');
    });

    test('kind=period → 生理期页', () {
      final t = noticeTargetOf('activity', 'rid', 'period');
      expect(t.kind, NoticeTargetKind.route);
      expect(t.route, '/period');
    });

    test('其余所有 kind → 一律转跳对应业务页（绝不页内弹窗）', () {
      const expected = <String, (String route, int? tab, int? subTab)>{
        'post': ('/home', 1, null),
        'album': ('/home', 2, null),
        'mood': ('/together/mood', null, null),
        'note': ('/together/note', null, null),
        'wish': ('/together/wish', null, null),
        'question': ('/together/question', null, null),
        'habit': ('/together/habit', null, null),
        'music': ('/together/music', null, null),
        'ledger': ('/together/ledger', null, null),
        'quest': ('/together/quest', null, null),
        'surprise': ('/home', 4, 2),
        'personal_wish': ('/home', 4, 4),
      };
      for (final entry in expected.entries) {
        final t = noticeTargetOf('activity', 'rid', entry.key);
        expect(t.kind, NoticeTargetKind.route, reason: entry.key);
        expect(t.route, entry.value.$1, reason: entry.key);
        expect(t.shellTab, entry.value.$2, reason: entry.key);
        expect(t.personalSubTab, entry.value.$3, reason: entry.key);
      }
    });

    test('activity/comment + rid 且 kind 未取到 → 先 lookup 读取 kind 再分流', () {
      expect(noticeTargetOf('activity', 'rid').kind, NoticeTargetKind.lookup);
      expect(
          noticeTargetOf('comment', 'rid', '').kind, NoticeTargetKind.lookup);
    });

    test('note / habit 即便带 rid 也直接跳业务页（绝不页内展开）', () {
      final noteT = noticeTargetOf('note', 'rid-note');
      expect(noteT.kind, NoticeTargetKind.route);
      expect(noteT.route, '/together/note');

      final habitT = noticeTargetOf('habit', 'rid-habit');
      expect(habitT.kind, NoticeTargetKind.route);
      expect(habitT.route, '/together/habit');
    });

    test('无 rid 的提醒类 → 既有 kNoticeRoutes 功能页', () {
      expect(noticeTargetOf('anniversary', '').route, '/together/anniversary');
      expect(noticeTargetOf('period', '').route, '/period');
      expect(noticeTargetOf('wish', '').route, '/together/wish');
      expect(noticeTargetOf('habit', '').route, '/together/habit');
    });

    test('无 rid 的运维类 → 直接跳转对应管理页（不再页内弹窗）', () {
      expect(noticeTargetOf('system', '').kind, NoticeTargetKind.route);
      expect(noticeTargetOf('system', '').route, '/settings');
      expect(noticeTargetOf('storage', '').route, '/backups');
      expect(noticeTargetOf('backup', '').route, '/backups');
    });

    test('全事件 × 有无 rid × kind 三态都给合法落点（不许抛）', () {
      const events = [
        'chat', 'comment', 'note', 'activity', 'anniversary', 'period',
        'wish', 'surprise', 'habit', 'backup', 'storage', 'system', 'peer',
      ];
      for (final e in events) {
        for (final rid in ['', 'rid']) {
          for (final k in ['', 'post', 'anniversary', 'period']) {
            final t = noticeTargetOf(e, rid, k);
            expect(NoticeTargetKind.values.contains(t.kind), isTrue,
                reason: '$e/$rid/$k');
          }
        }
      }
    });
  });

  group('2.8.1 · 系统通知 payload 往返（冷启动还原落点）', () {
    test('recordId / event 进 JSON 再出来不丢', () {
      final item = NotifyItem(
        key: 'notice:n1',
        androidId: 7,
        channelId: kChannelEvents,
        title: '新动态',
        body: '对方发布了一条时光：x',
        route: '',
        clearChatOnTap: false,
        recordId: 'rid-9',
        event: 'activity',
      );
      final back = NotifyItem.fromJson(item.toJson());
      expect(back.recordId, 'rid-9');
      expect(back.event, 'activity');
      // 冷启动只用 payload 就能还原到「有 rid → 需查 kind 再跳转」
      expect(noticeTargetOf(back.event, back.recordId).kind,
          NoticeTargetKind.lookup);
    });
  });
}
