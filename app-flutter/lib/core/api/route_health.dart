import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool transientFailure(Object error) =>
    error is DioException &&
    error.type != DioExceptionType.cancel &&
    error.requestOptions.cancelToken?.isCancelled != true &&
    (const {
          DioExceptionType.connectionError,
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
        }.contains(error.type) ||
        const {502, 503, 504}.contains(error.response?.statusCode));

bool replayable(RequestOptions r) =>
    r.cancelToken?.isCancelled != true &&
    r.extra['rerouted'] != true &&
    r.path.startsWith('/api/') &&
    r.responseType != ResponseType.stream &&
    ((r.method == 'GET' && r.data == null) ||
        (r.method == 'POST' &&
            r.path == '/api/records' &&
            r.data is Map &&
            r.data['client_id'] is String &&
            (r.data['client_id'] as String).trim().isNotEmpty &&
            (r.data['client_id'] as String).length <= 100));

/// 仅重放可安全重试的请求，目标线路由 CookieManager 重新匹配 Cookie。
RequestOptions? routeReplay(RequestOptions request, String dest) {
  if (!replayable(request) || !dest.startsWith('https://') ||
      dest == request.baseUrl) {
    return null;
  }
  return request.copyWith(
    baseUrl: dest,
    headers: Map<String, dynamic>.of(request.headers)
      ..removeWhere((key, _) => key.toLowerCase() == 'cookie'),
    extra: {...request.extra, 'rerouted': true},
  );
}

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
    checked[entry.key] = entry.value
        .then<bool>((ok) => ok, onError: (Object _) => false)
        .then((ok) {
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
  String? _from;
  bool _recovering = false;
  int _revision = 0;
  int get revision => _revision;
  final _probes = <String, Future<bool>>{};

  static const _cooldown = Duration(seconds: 30);
  final _failedReplays = <String, DateTime>{};

  // 探针成功但实际请求失败。只暂避失败目标，下一次独立请求仍可选择其他线路。
  void replayFailed(String dest, int revision) {
    if (revision != _revision || !routes.contains(dest)) return;
    _failedReplays[dest] = now();
    switched = null;
    reason = '备用线路请求失败';
  }

  void selectManual() {
    _failedReplays.clear();
    _revision++;
    _flight = null;
    next = null;
    switched = null;
    checked = null;
    _unreachable = null;
    reason = '手动选线';
    unawaited(save());
  }

  final _history = <String, List<List<int>>>{};
  static const key = 'connection_samples_v1';

  Future<void> restore() async {
    final revision = _revision;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(key);
      if (raw == null) return;
      final data = jsonDecode(raw) as Map;
      for (final base in routes) {
        final rows = data[base] as List?;
        if (rows != null) {
          _history.putIfAbsent(
            base,
            () => rows
                .whereType<List>()
                .where(
                  (row) =>
                      row.length == 4 &&
                      row.every((v) => v is int && v >= 0) &&
                      (row[2] as int) <= (row[1] as int),
                )
                .map((r) => List<int>.from(r))
                .toList(),
          );
        }
      }
      if (revision == _revision && reason.isEmpty) {
        reason = data['reason'] as String? ?? '';
      }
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

  Future<bool> test(String base) => _probes.putIfAbsent(
    base,
    () => _test(base).whenComplete(() {
      _probes.remove(base);
    }),
  );

  Future<bool> _test(String base) async {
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
    if (_flight != null && current == _from) {
      // 正常响应触发的首选回切不得消费故障切换的结果。
      if (recovery == _recovering) return _flight!;
      if (recovery) return Future.value();
    }
    final time = now();
    if (_unreachable != null &&
        time.difference(_unreachable!) < _cooldown) {
      return Future.value();
    }
    if (switched != null &&
        time.difference(switched!) < _cooldown &&
        (recovery || current == _from)) {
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
    _from = current;
    _recovering = recovery;
    final revision = ++_revision;
    return _flight = _select(current, recovery, revision).whenComplete(() {
      if (revision == _revision) _flight = null;
    });
  }

  Future<String?> _select(String current, bool recovery, int revision) async {
    _failedReplays.removeWhere((_, failed) => now().difference(failed) >= _cooldown);
    final probes = {
      for (final route in recovery ? routes.take(1) : routes)
        if (route != current && !_failedReplays.containsKey(route) && route.startsWith('https://'))
          route: test(route),
    };
    final winner = await firstHealthyRoute(probes);
    if (_revision != revision) return null;
    if (winner == null) {
      if (!recovery && probes.isNotEmpty) allFailed();
    } else {
      _unreachable = null;
      switched = now();
      reason = recovery ? '首选线路恢复' : '网络超时或网关不可用';
    }
    unawaited(save());
    // 慢线路仍完成统计，但不阻塞换线，也不能覆盖当前决定。
    if (winner != null && probes.length > 1) {
      unawaited(Future.wait(probes.values).then((_) => save()));
    }
    return winner;
  }
}
