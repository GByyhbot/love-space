/// 2.8.8 汉化清理修复批：客户端侧护栏（第 1、2、4 组）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/features/notify/notify_models.dart';
import 'package:love_space/features/update/update_trace.dart';

void main() {
  group('事件名与回退（第 1 组）', () {
    test('报备/电量/定位守护三类已登记为中文', () {
      expect(eventLabel('peer'), '报备');
      expect(eventLabel('peer_battery_low'), '电量提醒');
      expect(eventLabel('peer_alert'), '定位守护');
      expect(eventLabel('peer_report'), '报备提醒');
      expect(eventLabel('peer_report_ack'), '报备回应');
    });

    test('未登记事件回中文通用词，不回显英文 id', () {
      expect(eventLabel('unknown_event'), '其他提醒');
      expect(eventLabel(''), '其他提醒');
    });
  });

  group('422 校验文案（第 2 组）', () {
    test('列表型 detail 翻成中文，且不回显 input/英文原文', () {
      final msg = api.responseDetail([
        {
          'loc': ['body', 'password'],
          'type': 'string_too_short',
          'msg': 'String should have at least 10 characters',
          'ctx': {'min_length': 10},
          'input': '12345',
        }
      ]);
      expect(msg, '密码至少 10 个字符');
      expect(msg!.contains('12345'), isFalse);
      expect(msg.contains('String'), isFalse);
    });

    test('pattern 不符 → 字段格式不正确；缺字段 → 请填写', () {
      expect(
        api.responseDetail([
          {'loc': ['body', 'username'], 'type': 'string_pattern_mismatch', 'msg': 'x'}
        ]),
        '账号格式不正确',
      );
      expect(
        api.responseDetail([
          {'loc': ['body', 'password'], 'type': 'missing'}
        ]),
        '请填写密码',
      );
    });

    test('服务端已给中文 detail 时直通；认不出的类型回中文兜底', () {
      expect(api.responseDetail({'detail': '密码至少 10 个字符'}), '密码至少 10 个字符');
      expect(
        api.responseDetail([
          {'loc': ['body', 'x'], 'type': 'weird_unknown', 'msg': 'boom happened'}
        ]),
        api.genericErrorText,
      );
    });
  });

  group('安装失败文案（第 4 组）', () {
    test('枚举翻中文，界面不出现英文枚举名', () {
      expect(describeInstallResult('permissionDenied'), '请在系统设置里允许本应用安装未知应用');
      expect(describeInstallResult('noAppToOpen'), '系统里没有可用的安装器');
      expect(describeInstallResult('fileNotFound'), '安装包已不存在，请重新下载');
      expect(describeInstallResult('unknown'), '调起安装失败，请重试');
      for (final t in ['permissionDenied', 'noAppToOpen', 'fileNotFound', 'unknown']) {
        expect(describeInstallResult(t).contains(t), isFalse);
      }
    });

    test('检查更新失败只说中文，不带 dio 原文', () {
      final text = checkUpdateFailText();
      expect(text, '检查更新失败，请检查网络后重试');
      expect(RegExp(r'[A-Za-z]{3,}').hasMatch(text), isFalse);
    });
  });

  group('渠道字段标签（第 4 组 ①）', () {
    test('主标签中文，技术原名降为 hint', () {
      final smtp = channelConfigs['smtp']!;
      expect(smtp.firstWhere((f) => f.key == 'host').label, '邮件服务器地址');
      expect(smtp.firstWhere((f) => f.key == 'host').hint, 'SMTP host');

      final pushplus = channelConfigs['pushplus']!.first;
      expect(pushplus.label, '访问令牌');
      expect(pushplus.hint, 'Token');

      final tg = channelConfigs['telegram']!;
      expect(tg.firstWhere((f) => f.key == 'chat_id').label, '群组 ID');
      expect(tg.firstWhere((f) => f.key == 'chat_id').hint, contains('Chat ID'));

      final ntfy = channelConfigs['ntfy']!;
      expect(ntfy.firstWhere((f) => f.key == 'topic').label, '主题名称');

      // 所有主标签里不许出现纯英文单词（Bark/Telegram 这类品牌名在渠道名里，不在字段标签）
      for (final entry in channelConfigs.entries) {
        for (final f in entry.value) {
          expect(RegExp(r'^[A-Za-z_ ]+$').hasMatch(f.label), isFalse,
              reason: '${entry.key}.${f.key} 主标签仍是英文：${f.label}');
        }
      }
    });
  });
}
