/// Android 桌面小组件数据同步桥（MethodChannel `love_space/home_widget`）。
/// 首页数据就绪时把「空间名 / 相恋天数 / 状态副行」推给桌面小组件；
/// 登出时清空桌面小组件隐私数据并复位签名缓存；非 Android 或测试环境静默跳过。
library;

import 'package:flutter/services.dart';

const MethodChannel _homeWidgetChannel =
    MethodChannel('love_space/home_widget');

String _lastSignature = '';

/// 计算相恋天数（按 `yyyy-MM-dd` 本地日历日，起算日为第 1 天；无效日期返回 null）。
int? loveDaysFromSince(String spaceSince, {DateTime? now}) {
  final raw = spaceSince.trim();
  if (raw.isEmpty) return null;
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) return null;
  final t = now ?? DateTime.now();
  final start = DateTime(parsed.year, parsed.month, parsed.day);
  final today = DateTime(t.year, t.month, t.day);
  final diff = today.difference(start).inDays;
  return diff >= 0 ? diff + 1 : null;
}

/// 同步首页摘要到 Android 桌面小组件（成功后才记录签名去重，异常静默）。
Future<void> syncHomeScreenWidget({
  required String spaceName,
  required String spaceSince,
  required String statusText,
}) async {
  final days = loveDaysFromSince(spaceSince);
  final daysText = days != null ? '在一起 $days 天' : '我们的每一天';
  final cleanSpace = spaceName.trim().isEmpty ? '我们的空间' : spaceName.trim();
  final cleanStatus =
      statusText.trim().isEmpty ? '一半是生活，一半是你。' : statusText.trim();
  final sig = '$cleanSpace|$daysText|$cleanStatus';
  if (sig == _lastSignature) return;
  try {
    final ok = await _homeWidgetChannel.invokeMethod<bool>(
      'update',
      <String, String>{
        'spaceName': cleanSpace,
        'daysText': daysText,
        'statusText': cleanStatus,
      },
    );
    if (ok == true) {
      _lastSignature = sig;
    }
  } catch (_) {
    // 非 Android 或测试环境无原生通道时静默跳过。
  }
}

/// 登出 / 会话失效时清空桌面小组件数据并复位签名缓存，防止隐私残留。
Future<void> clearHomeScreenWidget() async {
  _lastSignature = '';
  try {
    await _homeWidgetChannel.invokeMethod<bool>('clear');
  } catch (_) {
    // 非 Android 或测试环境无原生通道时静默跳过。
  }
}
