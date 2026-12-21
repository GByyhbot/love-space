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

  Future<bool> generate({
    required Future<TripData> Function(TripData) request,
    required bool Function() active,
    required void Function(String) progress,
  }) async {
    final base = {
      'destination': destination,
      'preference': preference,
      if (days > 7) ...{'total_days': days, 'departure': departure},
    };
    while (active() && completed < days) {
      final outline = days > 7 && route.isEmpty;
      final size = (days - completed).clamp(1, 7);
      final label = outline
          ? '正在规划整体路线'
          : '正在规划第 ${completed + 1}–${completed + size} 天';
      progress(label);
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
        final retry = e.response?.headers.value('retry-after');
        final wait = int.tryParse(retry ?? '') ?? 0;
        if (e.response?.statusCode != 429 || wait <= 0 || wait > 301) rethrow;
        for (var left = wait; left > 0 && active(); left--) {
          progress('已完成 $completed 天，限流等待 $left 秒后继续');
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        continue;
      }
      if (!active()) return false;
      if (outline) {
        final parts = (result['route'] as List).cast<String>().toList();
        if (parts.length != (days + 6) ~/ 7) throw const FormatException();
        route = parts;
        continue;
      }
      final chunk = <TripData>[];
      for (final item in result['stops'] as List) {
        final row = Map<String, dynamic>.from(item);
        final day = row['day'] as int;
        if (day < 1 || day > size) throw const FormatException();
        chunk.add({...row, 'day': completed + day});
      }
      if (chunk.isEmpty ||
          (days > 7 && chunk.map((e) => e['day']).toSet().length != size)) {
        throw const FormatException();
      }
      stops.addAll(chunk);
      completed += size;
    }
    return active() && completed == days;
  }
}
