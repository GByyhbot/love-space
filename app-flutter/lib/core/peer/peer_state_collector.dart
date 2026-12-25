/// 2.8.7 自动报备：状态样本入口与采集开关同步。
///
/// 分工（设计回执 §4）：
/// · **原生**负责采集与阈值/窗口筛选（电量 Δ≥2%/翻转/60s、网络 30s/SSID 5min、
///   解锁 10min 窗口、亮屏会话），筛完通过 `peer_loc/native` 投递 `onStateSample`；
/// · **Dart** 负责入队与上行：复用既有文件队列 [reportOutbox] 的
///   去重 / 毒丸 / 整批保留语义，走 `POST /api/peer/report` 的 kind/payload 分支。
///
/// 为什么不做两套上行：令文红线 1 明确「事件骑现有报备队列」，原生侧只发样本
/// 不碰网络，避免在 Kotlin 里再造一个带鉴权/重试的 HTTP 栈。
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart' show readSessionToken;
import 'peer_expected_state.dart' show writePeerExpectedOn;
import 'peer_locator.dart';
import 'peer_policy.dart';
import 'peer_report_api.dart';
import 'peer_report_queue.dart';

const MethodChannel _stateChannel = MethodChannel('peer_loc/native');

/// 样本 client_id 自增序号（同毫秒多事件也不会撞）。
int _seq = 0;

/// 已安装 handler 标记：MethodChannel 只允许一个 handler，重复安装会顶掉旧的。
bool _installed = false;

/// 最近一次下发给原生的 policy（避免重复下发；null = 还没下发过）。
PeerPolicy? _appliedPolicy;

/// 生成使用会话的确定性 client_id：day(Asia/Shanghai) + 包名哈希 + startSec + endSec。
/// 补发/跨日重构绝不因时间戳改用 now() 而绕过服务端幂等。
String usageSessionClientId(Map<String, Object?> payload) {
  final startSec = ((payload['start'] as num?)?.toDouble() ?? 0).round();
  final endSec = ((payload['end'] as num?)?.toDouble() ?? 0).round();
  final pkg = (payload['pkg'] ?? '').toString();
  final shanghai = DateTime.fromMillisecondsSinceEpoch(
    endSec > 0 ? endSec * 1000 : startSec * 1000,
    isUtc: true,
  ).add(const Duration(hours: 8));
  final day = '${shanghai.year.toString().padLeft(4, '0')}-'
      '${shanghai.month.toString().padLeft(2, '0')}-'
      '${shanghai.day.toString().padLeft(2, '0')}';
  // FNV-1a 32-bit hex digest keeps client_id <= 64 chars without raw package leak
  var hash = 0x811c9dc5;
  for (final code in pkg.codeUnits) {
    hash ^= code;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  final hashHex = hash.toRadixString(16).padLeft(8, '0');
  return 'usage-sess-$day-$hashHex-$startSec-$endSec';
}

PendingReport? _buildPendingTelemetry(
  String kind,
  Map<String, Object?> rawPayload,
) {
  final payload = sanitizeTelemetryPayload(kind, rawPayload);
  if (payload == null) return null; // 脱敏失败/载荷非法：宁可丢一条，也不出设备
  if (kind == 'usage.session') {
    final endSec = (payload['end'] as num?)?.toDouble() ?? 0;
    final cid = usageSessionClientId(payload);
    final created =
        endSec > 0 ? endSec : DateTime.now().millisecondsSinceEpoch / 1000;
    return PendingReport(
      scene: '',
      clientId: cid,
      createdAt: created,
      kind: kind,
      payload: payload,
      push: false,
    );
  }
  final now = DateTime.now();
  return PendingReport(
    // 遥测事件没有 scene（后端 scene 语义只属主动报备）
    scene: '',
    clientId: '${kind.replaceAll('.', '-')}-'
        '${now.microsecondsSinceEpoch}-${_seq++}',
    createdAt: now.millisecondsSinceEpoch / 1000,
    kind: kind,
    payload: payload,
    push: false,
  );
}

/// 按日快照载荷端侧二道脱敏复核：apps 与 sessions 中凡命中敏感清单或已标 masked
/// 一律强制改写为哨兵，确保真实包名绝不出设备。
Map<String, Object?>? sanitizeDaySnapshotPayload(
  Map<String, Object?> raw, {
  PeerPolicy? policy,
}) {
  final day = (raw['day'] ?? '').toString().trim();
  final snapshotEnd = (raw['snapshot_end'] as num?)?.toDouble() ?? 0;
  if (day.isEmpty || snapshotEnd <= 0) return null;
  final pol = policy ?? _appliedPolicy ?? PeerPolicy.defaults;

  List<Map<String, Object?>>? cleanEntries(Object? listRaw) {
    if (listRaw is! List) return const [];
    final out = <Map<String, Object?>>[];
    for (final item in listRaw) {
      if (item is! Map) continue;
      final m = item.cast<String, Object?>();
      final masked = m['masked'] == true;
      var pkg = (m['pkg'] ?? '').toString();
      var app = (m['app'] ?? '').toString();
      var isMasked = masked;
      if (masked) {
        if (pkg.isNotEmpty && pkg != kMaskedPkg) return null;
        pkg = kMaskedPkg;
        app = kMaskedAppName;
      } else if (pkg.isNotEmpty && pol.sensitivePkgs.contains(pkg)) {
        pkg = kMaskedPkg;
        app = kMaskedAppName;
        isMasked = true;
      }
      if (app.isEmpty) continue;
      out.add({...m, 'pkg': pkg, 'app': app, 'masked': isMasked});
    }
    return out;
  }

  final cleanApps = cleanEntries(raw['apps']);
  final cleanSessions = cleanEntries(raw['sessions']);
  if (cleanApps == null || cleanSessions == null) return null;

  return {
    ...raw,
    'day': day,
    'snapshot_end': snapshotEnd,
    'apps': cleanApps,
    'sessions': cleanSessions,
  };
}

/// 安装样本 handler（App 启动时调用一次）。
///
/// 通道消息统一入 [reportOutbox] 并触发冲刷：
/// · `onStateSample` / `onUsageSample` —— 单条样本（保留兼容）；
/// · `onUsageBatch` —— 原生批量投递，单次 `enqueueAll` 写盘后返回 `true` ACK；
/// · `onUsageDaySnapshot` —— 按日回溯快照，端侧二道脱敏后入队并返回 `true` ACK。
void installStateSampleHandler({
  required Future<Dio> Function() dio,
}) {
  if (_installed) return;
  _installed = true;
  _stateChannel.setMethodCallHandler((MethodCall call) async {
    if (!_acceptSamples) return false;
    if (call.method == 'onUsageBatch') {
      final args = (call.arguments as Map?)?.cast<Object?, Object?>();
      final rawItems = (args?['items'] as List?) ?? const [];
      final batch = <PendingReport>[];
      for (final rawItem in rawItems) {
        if (rawItem is! Map) continue;
        final map = rawItem.cast<Object?, Object?>();
        final kind = (map['kind'] ?? '').toString();
        final rawPayload = map['payload'];
        if (kind.isEmpty || rawPayload is! Map) continue;
        final report = _buildPendingTelemetry(
            kind, rawPayload.cast<String, Object?>());
        if (report != null) batch.add(report);
      }
      if (batch.isNotEmpty) {
        try {
          await reportOutbox.enqueueAll(batch);
          unawaited(
            dio().then(reportOutbox.flush).catchError((_) => const FlushResult()),
          );
        } catch (_) {
          return false;
        }
      }
      return true;
    }

    if (call.method == 'onUsageDaySnapshot') {
      final args = (call.arguments as Map?)?.cast<Object?, Object?>();
      if (args == null) return false;
      final sanitized =
          sanitizeDaySnapshotPayload(args.cast<String, Object?>());
      if (sanitized == null) return false;
      final day = (sanitized['day'] ?? '').toString();
      final snapEnd = (sanitized['snapshot_end'] as num).toDouble();
      try {
        await reportOutbox.enqueue(PendingReport(
          scene: '',
          clientId: 'usage-snap-$day-${snapEnd.round()}',
          createdAt: snapEnd,
          kind: 'usage.snapshot',
          payload: sanitized,
          push: false,
        ));
        unawaited(
          dio().then(reportOutbox.flush).catchError((_) => const FlushResult()),
        );
        return true;
      } catch (_) {
        return false;
      }
    }

    if (call.method != 'onStateSample' && call.method != 'onUsageSample') {
      return null;
    }
    final args = (call.arguments as Map?)?.cast<Object?, Object?>();
    final kind = (args?['kind'] ?? '').toString();
    final rawPayload = args?['payload'];
    if (kind.isEmpty || rawPayload is! Map) return null;

    final report =
        _buildPendingTelemetry(kind, rawPayload.cast<String, Object?>());
    if (report == null) return null; // 脱敏失败/载荷非法：宁可丢一条，也不出设备
    try {
      await reportOutbox.enqueue(report);
      await reportOutbox.flush(await dio());
    } catch (_) {
      // 入队/冲刷失败都不回抛：队列里留着，下次样本或页面刷新会再冲
    }
    return true;
  });
}

/// 端侧最后一道脱敏/校验（**入队之前**执行，与原生脱敏互为双保险）。
///
/// 🔴 真实包名永不出设备：命中的包名在这里被改写为哨兵；若原生漏了脱敏
/// （或旧版本原生没有脱敏逻辑），这里按 policy 的敏感清单再兜一次。
/// 返回 null = 本条不上报（宁可丢一条，也不许把敏感包名送出去）。
Map<String, Object?>? sanitizeTelemetryPayload(
  String kind,
  Map<String, Object?> payload, {
  PeerPolicy? policy,
}) {
  if (!kind.startsWith('usage.')) return payload;
  final pol = policy ?? _appliedPolicy ?? PeerPolicy.defaults;
  final masked = payload['masked'] == true;
  final pkg = (payload['pkg'] ?? '').toString();
  final app = (payload['app'] ?? '').toString();
  if (masked) {
    // 已声明脱敏：包名必须已经是哨兵，否则一律拦掉（服务端也会 422）
    if (pkg.isNotEmpty && pkg != kMaskedPkg) return null;
    return {
      ...payload,
      'pkg': kMaskedPkg,
      'app': kMaskedAppName,
    };
  }
  if (pkg.isNotEmpty && pol.sensitivePkgs.contains(pkg)) {
    return {
      ...payload,
      'pkg': kMaskedPkg,
      'app': kMaskedAppName,
      'masked': true,
    };
  }
  if (app.isEmpty) return null;
  return payload;
}

/// 脱敏哨兵（与服务端 `SENSITIVE_MASK_PKG/NAME` 逐字同源）。
const String kMaskedPkg = 'masked.other';
const String kMaskedAppName = '其他应用';

/// 把「events 共享开关」同步给原生采集器。
///
/// 关 → 原生注销全部接收器并清窗口（**不 flush**，停采就停干净）；
/// 服务端 422 是第二道保险（双保险，见令文红线 4）。
Future<bool> syncStateCollection({required bool eventsOn}) async {
  try {
    final r = await _stateChannel
        .invokeMethod<Map<Object?, Object?>>('toggleState', {'enable': eventsOn});
    return r?['ok'] == true;
  } catch (_) {
    // 通道不存在（未注册/旧包）不炸主链
    return false;
  }
}

/// 把分档 policy 下发给原生（采集端据此启停与脱敏）。
///
/// 🔴 停用（完全关闭 / 暂停中）生效时同步**清掉队列里的遥测条目**：
/// 恢复后不补报这段（方案册 §4.1）；手动报备条目保留。
/// 幂等：与上次下发的 policy 相同则只做一次（[force] 可强制）。
Future<bool> applyPeerPolicy(PeerPolicy policy, {bool force = false}) async {
  final changed = force || _appliedPolicy != policy;
  _appliedPolicy = policy;
  var ok = false;
  if (changed) {
    try {
      final r = await _stateChannel.invokeMethod<Map<Object?, Object?>>(
        'applyPolicy',
        {'policy': policy.toJson()},
      );
      ok = r?['ok'] == true;
    } catch (_) {
      // 旧包/通道未注册：不炸主链（服务端裁剪仍是第二道防线）
    }
  }
  if (policy.isHalted) {
    await reportOutbox.clearTelemetry();
  }
  return ok;
}

/// 拉一次应用会话增量（骑既有唤醒点：回前台/切页时调用，不新增定时器）。
Future<int> pullUsageSamples() async {
  if (!_acceptSamples) return 0;
  try {
    final r = await _stateChannel
        .invokeMethod<Map<Object?, Object?>>('pullUsage');
    final n = r?['sessions'];
    return n is int ? n : 0;
  } catch (_) {
    return 0;
  }
}

/// 按空间时区同步最近 [days] 天的按日使用快照（7 天回补窗口内自愈漏采）。
Future<int> syncUsageDays({
  int days = 7,
  String tzId = 'Asia/Shanghai',
}) async {
  if (!_acceptSamples) return 0;
  try {
    final r = await _stateChannel.invokeMethod<Map<Object?, Object?>>(
      'syncUsageDays',
      {'days': days, 'tzId': tzId},
    );
    final n = r?['days'];
    return n is int ? n : 0;
  } catch (_) {
    return 0;
  }
}

/// 应用使用授权状态（`PACKAGE_USAGE_STATS`，AppOps 检测）。
///
/// 返回 `{granted, enabled, supported}`；通道不可用一律按「未授权」处理。
Future<Map<String, Object?>> usagePermissionStatus() async {
  try {
    final r = await _stateChannel
        .invokeMethod<Map<Object?, Object?>>('usageStatus');
    if (r == null) return const {'granted': false, 'enabled': false};
    return {
      'granted': r['granted'] == true,
      'enabled': r['enabled'] == true,
      'supported': r['supported'] != false,
    };
  } catch (_) {
    return const {'granted': false, 'enabled': false, 'supported': true};
  }
}

/// 跳系统「使用情况访问」授权页（用户在系统页手动授权，App 不催）。
Future<bool> openUsageAccessSettings() async {
  try {
    final r = await _stateChannel.invokeMethod<bool>('openUsageSettings');
    return r == true;
  } catch (_) {
    return false;
  }
}

/// 已安装应用清单（敏感清单多选用；原生按启动器入口枚举，排除本 App）。
///
/// 通道不可用/旧包 → 返回空表（页面显示「本机拿不到应用清单」），不抛。
Future<List<Map<String, String>>> fetchInstalledApps() async {
  try {
    final r = await _stateChannel
        .invokeMethod<Map<Object?, Object?>>('installedApps');
    final raw = (r?['apps'] as List?) ?? const [];
    return raw
        .whereType<Map>()
        .map((e) => {
              'pkg': (e['pkg'] ?? '').toString(),
              'label': (e['label'] ?? '').toString(),
            })
        .where((e) => (e['pkg'] ?? '').isNotEmpty)
        .toList(growable: false);
  } catch (_) {
    return const [];
  }
}


// 服务端的默认全开不代表本设备已授权。只保存会话摘要，换账号需重新确认。
const _consentKey = 'peer.full.consent.v1';
bool _acceptSamples = false;
int _revision = 0;

Future<String?> peerSessionDigest() async {
  final token = await readSessionToken();
  if (token == null || token.isEmpty) return null;
  return sha256.convert(utf8.encode(token)).toString();
}

Future<bool> hasPeerConsent() async {
  try {
    final session = await peerSessionDigest();
    return session != null &&
        (await SharedPreferences.getInstance()).getString(_consentKey) == session;
  } catch (_) {
    return false;
  }
}

Future<void> stopPeerSharing() async {
  _revision++;
  _acceptSamples = false;
  await peerLogoutReset();
  await syncStateCollection(eventsOn: false);
  await applyPeerPolicy(const PeerPolicy(globalOff: true), force: true);
}

Future<void> revokePeerConsent() async {
  final stopping = stopPeerSharing();
  try {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove(_consentKey)) {
      throw StateError('无法清除本机授权');
    }
    await writePeerExpectedOn(false);
  } finally {
    await stopping;
  }
}

Future<bool> activatePeerSharing(PeerShareSettings settings, String session) async {
  if (!fullPeerSharing(settings) || session != await peerSessionDigest()) {
    return false;
  }
  final revision = ++_revision;
  final prefs = await SharedPreferences.getInstance();
  if (revision != _revision) return false;
  if (!await prefs.setString(_consentKey, session)) return false;
  if (revision != _revision) return false;
  var started = false;
  try {
    final applied = await applyPeerPolicy(settings.policy, force: true);
    if (revision != _revision || !applied) return false;
    final enabled = await syncStateCollection(eventsOn: true);
    if (revision != _revision || !enabled) return false;
    _acceptSamples = true;
    final result = await peerVerifyToggle(true);
    if (revision != _revision) {
      if (!_acceptSamples) await peerLogoutReset();
      return false;
    }
    started = result.ok;
    return started;
  } finally {
    if (!started && revision == _revision) await revokePeerConsent();
  }
}

/// 只恢复已确认的会话。网络失败、停用、旧版低档设置均不能走恢复路径。
Future<void> peerStateCollectionAutoStart({
  required Future<Dio> Function() dio,
  void Function(String)? onFailure,
}) async {
  installStateSampleHandler(dio: dio);
  final revision = ++_revision;
  try {
    final consent = await hasPeerConsent();
    if (revision != _revision) return;
    if (!consent) {
      await stopPeerSharing();
      return;
    }
    final client = await dio();
    late final PeerShareSettings settings;
    try {
      settings = await fetchPeerSettings(client, requirePolicy: true);
    } on DioException catch (e) {
      if (!const {
        DioExceptionType.connectionTimeout,
        DioExceptionType.connectionError,
        DioExceptionType.receiveTimeout,
        DioExceptionType.sendTimeout,
      }.contains(e.type)) {
        rethrow;
      }
      // 冷启动时网络可能还没接通。只重试一次，期间撤销或切换账号立即作废。
      await Future<void>.delayed(const Duration(seconds: 3));
      if (revision != _revision || !await hasPeerConsent()) return;
      if (revision != _revision) return;
      settings = await fetchPeerSettings(client, requirePolicy: true);
    }
    if (revision != _revision) return;
    if (!fullPeerSharing(settings)) {
      await revokePeerConsent();
      return;
    }
    final applied = await applyPeerPolicy(settings.policy, force: true);
    if (revision != _revision) return;
    if (!applied) throw StateError('policy');
    final enabled = await syncStateCollection(eventsOn: true);
    if (revision != _revision) return;
    if (!enabled) throw StateError('state');
    _acceptSamples = true;
    await peerLocatorAutoStart(resumeIfExpected: true);
    if (revision != _revision) {
      if (!_acceptSamples) await peerLogoutReset();
      return;
    }
    if (!peerVerifyOn) onFailure?.call('定位未恢复，请在报备设置中检查权限');
    // 不在重新授权后补交此前停用期间的历史用量；已授权恢复时执行 7 天快照自愈回补。
    if (revision != _revision || !await hasPeerConsent()) return;
    if (revision == _revision) await pullUsageSamples();
    if (revision == _revision && await hasPeerConsent()) {
      await syncUsageDays(days: 7);
    }
  } catch (_) {
    if (revision != _revision) return;
    await stopPeerSharing();
    onFailure?.call('报备未恢复，请检查网络和系统权限后重试');
  }
}
