/// 2.8.8 通知延迟本地环形日志（最近 30 条，并入诊断导出，零额外网络）。
///
/// 每行格式：
/// `record_id/notice_id | server_created_ms | sse_recv_ms | pull_done_ms | show_ms | route | screen_interactive | server_emit_ms=<ts>`
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

const int kMaxLatencyLogEntries = 30;
const MethodChannel _deviceStateChannel = MethodChannel('love_space/device_state');

@visibleForTesting
Future<File?> Function()? latencyLogFileOverride;

@visibleForTesting
Future<String> Function()? screenInteractiveOverride;

Future<File?> _logFile() async {
  final custom = latencyLogFileOverride;
  if (custom != null) return custom();
  try {
    final dir = await getApplicationDocumentsDirectory();
    final sub = Directory('${dir.path}${Platform.pathSeparator}peer-loc');
    if (!sub.existsSync()) sub.createSync(recursive: true);
    return File('${sub.path}${Platform.pathSeparator}notify-latency.log');
  } catch (_) {
    return null;
  }
}

/// 查询当前屏幕是否交互态（true=亮屏 / false=熄屏 / unknown=不可读）。
Future<String> queryScreenInteractive() async {
  final custom = screenInteractiveOverride;
  if (custom != null) return custom();
  try {
    final v = await _deviceStateChannel.invokeMethod<bool>('isInteractive');
    if (v == null) return 'unknown';
    return v ? 'true' : 'false';
  } catch (_) {
    return 'unknown';
  }
}

class NotifyLatencyEntry {
  const NotifyLatencyEntry({
    required this.itemId,
    required this.serverCreatedMs,
    required this.sseRecvMs,
    required this.pullDoneMs,
    required this.showMs,
    required this.route,
    required this.screenInteractive,
    this.serverEmitMs = 0,
  });

  final String itemId;
  final int serverCreatedMs;
  final int sseRecvMs;
  final int pullDoneMs;
  final int showMs;
  final String route;
  final String screenInteractive;
  final int serverEmitMs;

  String toLine() {
    final base = '$itemId | $serverCreatedMs | $sseRecvMs | '
        '$pullDoneMs | $showMs | $route | $screenInteractive';
    if (serverEmitMs > 0) {
      return '$base | server_emit_ms=$serverEmitMs';
    }
    return base;
  }
}

/// 追加一条延迟日志并裁成最近 [kMaxLatencyLogEntries] 条（失败静默不抛）。
Future<void> appendNotifyLatencyEntry(NotifyLatencyEntry entry) async {
  try {
    final f = await _logFile();
    if (f == null) return;
    final lines = f.existsSync()
        ? f
            .readAsLinesSync()
            .where((l) => l.trim().isNotEmpty)
            .toList()
        : <String>[];
    lines.add(entry.toLine());
    if (lines.length > kMaxLatencyLogEntries) {
      lines.removeRange(0, lines.length - kMaxLatencyLogEntries);
    }
    f.writeAsStringSync('${lines.join('\n')}\n', flush: true);
  } catch (_) {}
}

/// 读回全部延迟日志文本（用于诊断导出）。
Future<String> readNotifyLatencyLog() async {
  try {
    final f = await _logFile();
    if (f == null || !f.existsSync()) return '';
    return f.readAsStringSync().trim();
  } catch (_) {
    return '';
  }
}
