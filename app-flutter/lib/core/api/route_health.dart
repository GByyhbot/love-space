import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool transientFailure(Object error) =>
    error is DioException &&
    (const {
          DioExceptionType.connectionError,
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
        }.contains(error.type) ||
        const {502, 503, 504}.contains(error.response?.statusCode));

bool replayable(RequestOptions r) =>
    r.path.startsWith('/api/') &&
    (r.method == 'GET' ||
        (r.method == 'POST' &&
            r.path == '/api/records' &&
            r.data is Map &&
            r.data['client_id'] is String &&
            (r.data['client_id'] as String).isNotEmpty));

/// 优先窗口结束后，自动选线只等第一个成功结果。手动线路仍等其自身探测结束。
Future<String?> firstHealthyRoute(
  Map<String, Future<bool>> probes, {
  String? manual,
}) async {
  if (probes.isEmpty) return null;
  final winner = Completer<String?>();
  var remaining = probes.length;
  final checked = <String, Future<bool>>{};
  for (final entry in probes.entries) {
    checked[entry.key] = entry.value.then<bool>((ok) => ok,
        onError: (Object _) => false).then((ok) {
      remaining--;
      if (!winner.isCompleted) {
        if (ok) {
          winner.complete(entry.key);
        } else if (remaining == 0) {
          winner.complete(null);
        }
      }
      return ok;
    });
  }
  final preferred = checked[manual];
  if (preferred != null && await preferred) return manual;
  return winner.future;
}

class RouteHealth {
  RouteHealth(this.routes, this.probe, {DateTime Function()? clock})
    : now = clock ?? DateTime.now;
  final List<String> routes;
  final Future<bool> Function(String) probe;
  final DateTime Function() now;
  String? next;
  String reason = '';
  DateTime? switched, checked;
  Future<String?>? _flight;
  final _history = <String, List<List<int>>>{};
  static const key = 'connection_samples_v1';

  Future<void> restore() async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(key);
      if (raw == null) return;
      final data = jsonDecode(raw) as Map;
      for (final base in routes) {
        final rows = data[base] as List?;
        if (rows != null) {
          _history.putIfAbsent(
            base,
            () => rows.map((r) => List<int>.from(r)).toList(),
          );
        }
      }
      reason = data['reason'] as String? ?? '';
    } catch (_) {}
  }

  void record(String base, int ms) {
    if (!routes.contains(base)) return;
    final hour = now().millisecondsSinceEpoch ~/ 3600000;
    final list = _history.putIfAbsent(base, () => []);
    list.removeWhere((r) => r.first <= hour - 24);
    if (list.isEmpty || list.last.first != hour) list.add([hour, 0, 0, 0]);
    final bucket = list.last;
    bucket[1]++;
    if (ms >= 0) {
      bucket[2]++;
      bucket[3] += ms;
    }
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode({..._history, 'reason': reason}));
    } catch (_) {}
  }

  String summary(String base) {
    final hour = now().millisecondsSinceEpoch ~/ 3600000;
    int total = 0, good = 0, ms = 0;
    for (final row in _history[base] ?? <List<int>>[]) {
      if (row[0] <= hour - 24) continue;
      total += row[1];
      good += row[2];
      ms += row[3];
    }
    if (total == 0) return '24 小时内暂无探测';
    final mean = good == 0 ? '' : ' · 均值 ${(ms / good).round()} ms';
    return '24h 探测 ${(good * 100 / total).round()}% · $good/$total 次$mean';
  }

  Future<bool> test(String base) async {
    final watch = Stopwatch()..start();
    var ok = false;
    try {
      ok = await probe(base);
    } catch (_) {}
    record(base, ok ? watch.elapsedMilliseconds : -1);
    return ok;
  }

  DateTime? _unreachable;
  void allFailed() => _unreachable = now();

  Future<String?> choose(String current, {bool recovery = false}) {
    if (!routes.contains(current)) return Future.value();
    if (_flight != null) return _flight!;
    final time = now();
    if (_unreachable != null &&
        time.difference(_unreachable!) < const Duration(seconds: 30)) {
      return Future.value();
    }
    if (switched != null &&
        time.difference(switched!) < const Duration(seconds: 30)) {
      return Future.value();
    }
    if (recovery &&
        (current == routes.first ||
            switched == null ||
            (checked != null &&
                time.difference(checked!) < const Duration(minutes: 2)))) {
      return Future.value();
    }
    if (recovery) checked = time;
    return _flight = _select(
      current,
      recovery,
    ).whenComplete(() => _flight = null);
  }

  Future<String?> _select(String current, bool recovery) async {
    final choices = (recovery ? routes.take(1) : routes)
        .where((s) => s != current && s.startsWith('https://'))
        .toList();
    final results = await Future.wait(choices.map(test));
    final i = results.indexOf(true);
    if (i < 0) {
      if (!recovery) allFailed();
      unawaited(save());
      return null;
    }
    switched = now();
    reason = recovery ? '首选线路恢复' : '网络超时或网关不可用';
    unawaited(save());
    return choices[i];
  }
}
