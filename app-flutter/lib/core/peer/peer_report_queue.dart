/// 2.8.0 报备入口 P0 · 离线待发队列（`report_outbox`）。
///
/// 🔴 盘线结论（二选一取舍，回执同口径）：**不走 Drift**，走 peer 链现行
/// 文件持久化惯例（`path_provider` + JSON 原子重写，与 `peer_fatal_log.dart`
/// 同一套 doc 目录写法）。理由：
/// ① 层级：报备队列属于 peer 链，寄生在 `chat_cache.sqlite` 会让 peer 反向
///    依赖 chat 库，而该库有 500 条裁剪窗口与聊天强绑定的语义；
/// ② 风险面：chat_db 加表要抬 schemaVersion（3→4），2.x 历史上「升版打开
///    失败」出过事故（QA2① 根因），为零风险的队列再碰一次升版不值；
/// ③ 量级：队列稳态个位数，串行 flush、整文件原子重写足够，用不到条件查询。
///
/// 🔴 行为铁律（令文二·3）：
/// · **单飞锁**：[flush] 执行期间新触发一律直接返回 skipped，防冷启动
///   「回前台 + SSE 重连 + 组件 initState」三路并发撞同一条重入；
/// · **只重试值得重试的**：网络类错误 / 5xx → 保留（下次再发）；
///   422 关闭 → 出队并回 [FlushResult.closedOff]；其他 4xx → 出队丢弃
///   （毒丸必须清掉，否则一条坏数据卡死整条队列）；
/// · `created=false` = 服务端幂等命中（已达）→ 出队，不提示用户。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';

import 'peer_report_api.dart';

/// 队列上限：稳态个位数，超过就丢最旧的（防止长期离线无限增长）。
const int reportOutboxCap = 50;

/// 待发项：完整 body + client_id + 创建时间（令文二·2）。
class PendingReport {
  const PendingReport({
    required this.scene,
    required this.clientId,
    required this.createdAt,
    this.summary = '',
    this.note = '',
    this.placeName = '',
    this.push = true,
    this.kind = '',
    this.payload,
  });

  final String scene;
  final String clientId;

  /// 用户点下发送的时刻（unix 秒）——补发时原样作为 `ts`，
  /// 报备时间按「当时」算，不按补发时刻算。
  final double createdAt;

  final String summary;
  final String note;
  final String placeName;
  final bool push;

  /// 2.8.7 自动报备：状态事件类型（`state.*`）。空 = 主动报备（原语义不变）。
  final String kind;

  /// 状态事件的结构化载荷；主动报备恒为 null。
  final Map<String, Object?>? payload;

  /// 遥测类（`state.*` / `usage.*`）：暂停时可不补报；手动报备永远保留。
  bool get isTelemetry {
    if (kind.isEmpty) return false;
    return kind.startsWith('state.') || kind.startsWith('usage.');
  }

  static PendingReport? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final j = raw.cast<String, dynamic>();
    final scene = (j['scene'] ?? '').toString();
    final clientId = (j['client_id'] ?? '').toString();
    final kind = (j['kind'] ?? '').toString();
    // 2.8.7：状态事件没有 scene（后端 scene 语义只属主动报备）——
    // 判重口径改为「kind 或 scene 至少有一样」，否则这条记录是废的。
    if ((scene.isEmpty && kind.isEmpty) || clientId.isEmpty) return null;
    return PendingReport(
      scene: scene,
      clientId: clientId,
      createdAt: (j['created_at'] as num?)?.toDouble() ?? 0,
      summary: (j['summary'] ?? '').toString(),
      note: (j['note'] ?? '').toString(),
      placeName: (j['place_name'] ?? '').toString(),
      push: j['push'] is bool ? j['push'] as bool : true,
      kind: kind,
      payload: j['payload'] is Map
          ? (j['payload'] as Map).cast<String, Object?>()
          : null,
    );
  }

  Map<String, Object?> toJson() => {
        'scene': scene,
        'client_id': clientId,
        'created_at': createdAt,
        'summary': summary,
        'note': note,
        'place_name': placeName,
        'push': push,
        'kind': kind,
        'payload': payload,
      };
}

/// 一轮 flush 的结果（供 UI 决定是否弹提示）。
class FlushResult {
  const FlushResult({
    this.sent = 0,
    this.dropped = 0,
    this.kept = 0,
    this.closedOff = false,
    this.skipped = false,
  });

  /// 发成功（含 `created=false` 的幂等命中）。
  final int sent;

  /// 出队丢弃（422 关闭 / 其他 4xx 业务错误）。
  final int dropped;

  /// 仍留在队列里的条数。
  final int kept;

  /// 本轮遇到「报备事件共享已关闭」——UI 要弹固定文案。
  final bool closedOff;

  /// 单飞锁拦住（本次没干活）。
  final bool skipped;
}

/// 目录解析器（测试可注入临时目录，避免依赖真机 path_provider）。
typedef OutboxDirProvider = Future<Directory?> Function();

Future<Directory?> _defaultDir() async {
  try {
    final root = await getApplicationDocumentsDirectory();
    final sub = Directory('${root.path}${Platform.pathSeparator}peer-loc');
    if (!sub.existsSync()) sub.createSync(recursive: true);
    return sub;
  } catch (_) {
    return null; // 平台无实现（测试未注入）→ 队列静默降级为空
  }
}

/// 报备待发队列（文件版）。
class ReportOutbox {
  ReportOutbox({OutboxDirProvider? dirProvider})
      : _dirProvider = dirProvider ?? _defaultDir;

  final OutboxDirProvider _dirProvider;
  bool _flushing = false;
  int _session = 0;
  int _telemetry = 0;
  Future<void>? _opTail;

  /// 单飞锁状态（测试与调试用）。
  bool get isFlushing => _flushing;

  /// 进程内串行操作锁：enqueue / enqueueAll / remove / clearTelemetry / load /
  /// flush 的读盘与裁剪写盘全串行，杜绝异步交叉造成的丢失覆盖；空闲时尾指针归 null，
  /// 不保留跨测试/跨 Zone 的陈旧 Future。
  Future<T> _serialized<T>(Future<T> Function() fn) async {
    final prev = _opTail;
    final done = Completer<void>();
    _opTail = done.future;
    if (prev != null) {
      try {
        await prev;
      } catch (_) {}
    }
    try {
      return await fn();
    } finally {
      if (identical(_opTail, done.future)) {
        _opTail = null;
      }
      if (!done.isCompleted) done.complete();
    }
  }

  Future<File?> _file() async {
    try {
      final dir = await _dirProvider();
      if (dir == null) return null;
      return File('${dir.path}${Platform.pathSeparator}report-outbox.json');
    } catch (_) {
      return null;
    }
  }

  Future<List<PendingReport>> _loadUnlocked() async {
    try {
      final f = await _file();
      if (f == null || !f.existsSync()) return const [];
      final text = f.readAsStringSync();
      if (text.trim().isEmpty) return const [];
      final raw = jsonDecode(text);
      final list = raw is Map ? raw['items'] : raw;
      if (list is! List) return const [];
      return list
          .map(PendingReport.fromJson)
          .whereType<PendingReport>()
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> _saveUnlocked(List<PendingReport> items) async {
    try {
      final f = await _file();
      if (f == null) return;
      final body = jsonEncode({
        'items': items.map((e) => e.toJson()).toList(growable: false),
      });
      final tmp = File('${f.path}.tmp');
      tmp.writeAsStringSync(body, flush: true);
      tmp.renameSync(f.path);
    } catch (_) {
      // 落盘失败不炸主链：本轮当作「未入队」，UI 仍提示已存待发会不诚实，
      // 故由调用方读取 load() 结果判断；此处保持静默（与 fatal 落盘同口径）。
    }
  }

  /// 读队列（文件不存在 / 损坏 → 空表，绝不抛）。
  Future<List<PendingReport>> load() => _serialized(_loadUnlocked);

  /// 原子重写整表（临时文件 + rename，避免半截文件）。
  Future<void> save(List<PendingReport> items) =>
      _serialized(() => _saveUnlocked(items));

  /// 入队（同 client_id 去重；超上限丢最旧）。
  Future<void> enqueue(PendingReport item) => enqueueAll([item]);

  /// 批量入队（单次读盘合并写盘，避免高频回调逐条读写竞争）。
  Future<void> enqueueAll(Iterable<PendingReport> batch) =>
      _serialized(() async {
        final items = [...await _loadUnlocked()];
        var changed = false;
        for (final item in batch) {
          if (!items.any((e) => e.clientId == item.clientId)) {
            items.add(item);
            changed = true;
          }
        }
        while (items.length > reportOutboxCap) {
          items.removeAt(0);
          changed = true;
        }
        if (changed) {
          await _saveUnlocked(items);
        }
      });

  /// 按 client_id 出队。
  Future<void> remove(String clientId) => _serialized(() async {
        final items =
            (await _loadUnlocked()).where((e) => e.clientId != clientId).toList();
        await _saveUnlocked(items);
      });

  /// 清掉全部**遥测类**待发条目（`state.*` / `usage.*`），保留手动报备。
  ///
  /// 用途：暂停/完全关闭报备生效时，队列里还没发出去的遥测不许补报——
  /// 恢复后也不补（方案册 §4.1 隐私暂停原则）。返回清掉的条数。
  Future<int> clearTelemetry() {
    ++_telemetry;
    return _serialized(() async {
      final items = await _loadUnlocked();
      final kept = items.where((e) => !e.isTelemetry).toList(growable: false);
      final removed = items.length - kept.length;
      if (removed > 0) await _saveUnlocked(kept);
      return removed;
    });
  }

  /// 登出/401 时清空全部离线待发报备，防止换号后串发上一账号的待发条目。
  Future<void> clear() {
    ++_session;
    lastFlushedAt = null;
    return _serialized(() async {
      final f = await _file();
      if (f != null && f.existsSync()) {
        try {
          f.deleteSync();
        } catch (_) {
          await _saveUnlocked(const []);
        }
      }
    });
  }

  /// 队列里的遥测条数（暂停态展示 / 测试断言用）。
  Future<int> telemetryCount() async =>
      (await load()).where((e) => e.isTelemetry).length;

  DateTime? lastFlushedAt;

  /// 串行补发。**进锁即返回 skipped 的那一批什么都不做**（防三路并发重入）。
  /// 在途期间的新入队绝不丢失：每轮结束按已确认送达/丢弃的 id 集从最新盘面剔除，
  /// 有新入队且网络正常时自动续下一轮。
  Future<FlushResult> flush(Dio dio) async {
    if (_flushing) return const FlushResult(skipped: true);
    _flushing = true;
    final session = _session;
    final telemetry = _telemetry;
    var totalSent = 0;
    var totalDropped = 0;
    var closedOff = false;
    var finalKept = 0;
    try {
      while (session == _session && telemetry == _telemetry) {
        final items = await _serialized(_loadUnlocked);
        if (items.isEmpty) {
          finalKept = 0;
          break;
        }
        final resolvedIds = <String>{};
        var hadNetworkError = false;
        for (final item in items) {
          if (session != _session) break;
          if (item.isTelemetry && telemetry != _telemetry) continue;
          try {
            if (item.kind == 'usage.snapshot' && item.payload != null) {
              await sendUsageSnapshot(dio, item.payload!);
            } else {
              await sendReport(
                dio,
                scene: item.scene,
                clientId: item.clientId,
                summary: item.summary,
                note: item.note,
                placeName: item.placeName,
                push: item.push,
                ts: item.createdAt > 0 ? item.createdAt : null,
                kind: item.kind,
                payload: item.payload,
              );
            }
            resolvedIds.add(item.clientId);
            totalSent++; // created=false 也走这里：已达即出队，不提示用户
          } on ReportShareClosed {
            resolvedIds.add(item.clientId);
            totalDropped++;
            closedOff = true;
          } on PeerApiException {
            resolvedIds.add(item.clientId);
            totalDropped++; // 其他 4xx 业务错误：毒丸出队，别卡死后续
          } catch (_) {
            // 网络类 / 5xx：保留未发与后续，留待下次重传
            hadNetworkError = true;
            break;
          }
        }
        // 退出后旧回调既不能用旧凭据续发，也不能清掉新账户同编号的记录。
        if (session != _session) break;
        final remainingCount = await _serialized(() async {
          final latest = await _loadUnlocked();
          if (session != _session) return 0;
          final remaining = latest
              .where((e) => !resolvedIds.contains(e.clientId) ||
                  (e.isTelemetry && telemetry != _telemetry))
              .toList(growable: false);
          if (resolvedIds.isNotEmpty) {
            await _saveUnlocked(remaining);
          }
          return remaining.length;
        });
        if (session != _session) break;
        finalKept = remainingCount;
        if (totalSent > 0) {
          lastFlushedAt = DateTime.now();
        }
        if (hadNetworkError || resolvedIds.isEmpty || remainingCount == 0) {
          break;
        }
      }
      return FlushResult(
        sent: totalSent,
        dropped: totalDropped,
        kept: finalKept,
        closedOff: closedOff,
      );
    } finally {
      _flushing = false;
    }
  }
}

/// 全局单例（页面/组件共享，单飞锁才有意义）。
final ReportOutbox reportOutbox = ReportOutbox();
