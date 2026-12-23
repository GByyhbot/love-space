import 'package:dio/dio.dart';

import 'trip.dart';

int calendarDays(DateTime first, DateTime last) =>
    DateTime.utc(
      last.year,
      last.month,
      last.day,
    ).difference(DateTime.utc(first.year, first.month, first.day)).inDays +
    1;

List<TripData> travelPlans(Trip trip) =>
    (trip.body['plans'] as Map? ?? {}).values.cast<TripData>().toList();

(DateTime, DateTime)? commonWindow(List<TripData> plans) {
  if (plans.length != 2) return null;
  final starts = plans.map((p) => DateTime.parse(p['start'])).toList()..sort();
  final ends = plans.map((p) => DateTime.parse(p['end'])).toList()..sort();
  return starts.last.isAfter(ends.first) ? null : (starts.last, ends.first);
}

String planSummary(TripData p) => [
  '节奏：${p['pace']}',
  if (p['likes'] != '') '喜欢：${p['likes']}',
  if (p['places'] != '') '想去：${p['places']}',
  if (p['avoid'] != '') '避开：${p['avoid']}',
].join(' · ');

String sharedBrief(Trip trip) {
  final plans = travelPlans(trip).where((p) => p['share_ai'] == true).toList();
  return [
    if (trip.budget > 0) '双人全程预算 ${tripMoney(trip.budget)} 元',
    for (var i = 0; i < plans.length; i++)
      '同行者 ${i + 1}：${planSummary(plans[i])}',
  ].join('\n');
}

int planCalls(int days) => days <= 7 ? 1 : 1 + (days + 6) ~/ 7;

/// 一个表单内保存进度。没有确认预览前不写入共享记录。
class TripDraft {
  TripDraft(this.destination, this.days, this.preference, this.departure);

  final String destination, preference, departure;
  final int days;
  final stops = <TripData>[];
  List<String> route = [];
  int completed = 0;

  static final _clock = RegExp(r'^([01][0-9]|2[0-3]):[0-5][0-9]$');
  bool _running = false;

  Future<bool> generate({
    required Future<TripData> Function(TripData) request,
    required bool Function() active,
    required void Function(String) progress,
  }) async {
    if (_running) return false;
    _running = true;
    try {
      return await _generate(request: request, active: active, progress: progress);
    } finally {
      _running = false;
    }
  }

  Future<bool> _generate({
    required Future<TripData> Function(TripData) request,
    required bool Function() active,
    required void Function(String) progress,
  }) async {
    final base = {
      'destination': destination,
      'preference': preference,
      if (days > 7) ...{'total_days': days, 'departure': departure},
    };
    var retried = false;
    while (active() && completed < days) {
      final outline = days > 7 && route.isEmpty;
      final size = (days - completed).clamp(1, 7);
      final label = outline
          ? '正在规划整体路线'
          : '正在规划第 ${completed + 1}–${completed + size} 天';
      progress(label);
      if (!active()) return false;
      final TripData result;
      try {
        result = await request({
          ...base,
          'days': outline ? 1 : size,
          if (outline) 'stage': 'outline',
          if (!outline && days > 7) ...{
            'stage': 'segment',
            'offset': completed,
            'route': route.join('\n'),
            if (stops.isNotEmpty) 'previous_stop': stops.last['name'],
            'visited': stops.reversed.take(100).map((e) => e['name']).toList(),
          },
        });
      } on DioException catch (e) {
        // 仅重排后端在调用模型前明确拒绝的请求，不自动重发计费请求。
        final response = e.response;
        final body = response?.data;
        final values = response?.headers['retry-after'];
        final wait = values != null && values.length == 1
            ? int.tryParse(values.single) ?? 0
            : 0;
        if (retried ||
            response?.statusCode != 429 ||
            e.requestOptions.uri.path != '/api/trips/plan' ||
            body is! Map ||
            body['detail'] != '规划请求频繁，请 $wait 秒后再试' ||
            wait <= 0 ||
            wait > 301) {
          rethrow;
        }
        retried = true;
        for (var left = wait; left > 0 && active(); left--) {
          progress('已完成 $completed 天，限流等待 $left 秒后继续');
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        continue;
      }
      if (!active()) return false;
      retried = false;
      if (outline) {
        final parts = result['route'];
        if (parts is! List ||
            parts.length != (days + 6) ~/ 7 ||
            parts.any((p) => p is! String || p.trim().isEmpty || p.runes.length > 100)) {
          throw const FormatException();
        }
        route = parts.cast<String>().map((p) => p.trim()).toList();
        continue;
      }
      // 整段校验通过才推进进度，避免缺天或半段结果污染重试。
      final rows = result['stops'];
      if (rows is! List || rows.isEmpty || rows.length > size * 6) {
        throw const FormatException();
      }
      final chunk = <TripData>[];
      for (final row in rows) {
        if (row is! TripData) throw const FormatException();
        final day = row['day'];
        final name = row['name'];
        final time = row['time'];
        if (day is! int || day < 1 || day > size ||
            name is! String || name.trim().isEmpty || name.runes.length > 80 ||
            time is! String || !_clock.hasMatch(time) ||
            row['type'] != 'stop') {
          throw const FormatException();
        }
        chunk.add({...row, 'day': completed + day});
      }
      if (chunk.map((e) => e['day']).toSet().length != size) {
        throw const FormatException();
      }
      chunk.sort((a, b) {
        final byDay = (a['day'] as int).compareTo(b['day'] as int);
        return byDay != 0 ? byDay : (a['time'] as String).compareTo(b['time'] as String);
      });
      stops.addAll(chunk);
      completed += size;
    }
    return active() && completed == days;
  }
}
