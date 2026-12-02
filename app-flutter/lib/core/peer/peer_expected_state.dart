/// 2.8.0 第 0 步 fix6 · 期望态（用户意图）落盘（**独立模块**）
/// + 2.8.8 L2 端侧期望态同步（`PUT /api/peer/collector-state`）。
///
/// 🔴 边界（三句）：
/// ① 期望态只用于**显示与恢复入口提示**以及 L2 后端断联巡检期望上报；
///    **永不自动开启未授权采集**。
/// ② 实态的唯一事实源仍是原生 `status`；期望态不得参与本地开关判定，
///    也不得覆盖 status 的回填结果。
/// ③ 落盘/读回/网络同步全走本模块，`peer_locator.dart` 只调用、不直引
///    持久化插件（既有护栏口径不变）；上报失败记待补报标记、绝不阻塞主流程。
library;

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart' as api;

/// 期望态 key（本机偏好，等价 Web localStorage 口径）。
const String kPeerExpectedKey = 'peer_verify_expected_on';

/// 待补报标记 key（最近一次 PUT /api/peer/collector-state 失败时置 true，下次进壳/切换补报）。
const String kPeerExpectedPendingKey = 'peer_verify_expected_sync_pending';

/// C2 采样周期偏好（30 或 60 分钟，默认 30）。
const String kPeerSampleIntervalMinKey = 'peer_sample_interval_min';

Future<int> readPeerSampleIntervalMin() async {
  try {
    final p = await SharedPreferences.getInstance();
    final v = p.getInt(kPeerSampleIntervalMinKey);
    return v == 60 ? 60 : 30;
  } catch (_) {
    return 30;
  }
}

Future<void> writePeerSampleIntervalMin(int intervalMin) async {
  try {
    final p = await SharedPreferences.getInstance();
    await p.setInt(kPeerSampleIntervalMinKey, intervalMin == 60 ? 60 : 30);
  } catch (_) {}
}

/// 读期望态（缺失/异常一律按「关」，避免误报恢复提示）。
Future<bool> readPeerExpectedOn() async {
  try {
    final p = await SharedPreferences.getInstance();
    return p.getBool(kPeerExpectedKey) ?? false;
  } catch (_) {
    return false;
  }
}

/// 写期望态（尽力而为，失败不抛——不得因落盘失败打断开关链）。
Future<void> writePeerExpectedOn(bool on) async {
  try {
    final p = await SharedPreferences.getInstance();
    await p.setBool(kPeerExpectedKey, on);
  } catch (_) {
    // 静默：期望态是旁路信息，丢了只影响提示，不影响采集
  }
}

/// 读待补报标记（默认 false）。
Future<bool> readPeerExpectedSyncPending() async {
  try {
    final p = await SharedPreferences.getInstance();
    return p.getBool(kPeerExpectedPendingKey) ?? false;
  } catch (_) {
    return false;
  }
}

/// 写待补报标记（静默不抛）。
Future<void> writePeerExpectedSyncPending(bool pending) async {
  try {
    final p = await SharedPreferences.getInstance();
    await p.setBool(kPeerExpectedPendingKey, pending);
  } catch (_) {}
}

/// 建上报用 Dio（公开以便单测核验请求头：写操作必须带 `X-Love-Space: 1`）。
Dio buildCollectorSyncDio(String baseUrl, String token) {
  final dio = Dio(BaseOptions(
    baseUrl: baseUrl,
    connectTimeout: const Duration(seconds: 5),
    receiveTimeout: const Duration(seconds: 5),
    sendTimeout: const Duration(seconds: 5),
    validateStatus: api.validateAppStatus,
    // 🔴 写操作必须带 X-Love-Space: 1（`main.py:283` 的跨站闸门）；
    // 漏带 → PUT 一律 403，落行永远 0（2.8.8 实测 5 次全 403 就是这个）。
    headers: {'Cookie': 'love_session=$token', 'X-Love-Space': '1'},
  ));
  final adapter = IOHttpClientAdapter();
  adapter.createHttpClient = () {
    final h = HttpClient();
    h.findProxy = (_) => 'DIRECT';
    return h;
  };
  dio.httpClientAdapter = adapter;
  return dio;
}

/// 上报本机定位采集期望态给服务端 `PUT /api/peer/collector-state`（`{"expected": bool}`）。
///
/// 时机：开关切换成功/关闭、冷启续跑对齐后、每次进壳（`enterShell`）。
/// 失败：置本地 [kPeerExpectedPendingKey] 待补报标记并静默返回 `false`，绝不阻塞或抛异常。
Future<bool> syncPeerCollectorExpected({
  bool? expected,
  int? sampleIntervalMin,
  Dio? dio,
  String? baseUrl,
  String? token,
}) async {
  bool target;
  if (expected != null) {
    target = expected;
  } else {
    target = await readPeerExpectedOn();
  }
  final intervalMin = sampleIntervalMin ?? await readPeerSampleIntervalMin();

  Dio? client = dio;
  var ownsClient = false;
  try {
    if (client == null) {
      final tok = token ?? await api.readSessionToken() ?? '';
      final base = baseUrl ?? await api.readLastRoute() ?? '';
      if (tok.isEmpty || base.isEmpty) {
        await writePeerExpectedSyncPending(true);
        return false;
      }
      client = buildCollectorSyncDio(base, tok);
      ownsClient = true;
    }

    final rsp = await client.put<Object?>(
      '/api/peer/collector-state',
      data: <String, Object?>{
        'expected': target,
        'sample_interval_min': intervalMin == 60 ? 60 : 30,
      },
    );
    final code = rsp.statusCode ?? 0;
    if (code >= 200 && code < 300) {
      await writePeerExpectedSyncPending(false);
      return true;
    }
    await writePeerExpectedSyncPending(true);
    return false;
  } catch (_) {
    await writePeerExpectedSyncPending(true);
    return false;
  } finally {
    if (ownsClient) {
      client?.close(force: true);
    }
  }
}
