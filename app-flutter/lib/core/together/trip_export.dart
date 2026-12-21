import 'dart:convert';

import 'journey.dart';
import 'trip.dart';

// 只导出行程所需信息，凭证、付款人、备注、订单编号和坐标均不进入文件。
String offlineItinerary(Trip trip) {
  String safe(String value) => const HtmlEscape().convert(value);
  final out = StringBuffer(
    '<!doctype html><html lang="zh-CN"><meta charset="utf-8">'
    '<meta name="viewport" content="width=device-width, initial-scale=1">'
    '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'">'
    '<style>body{font:16px/1.65 system-ui;margin:2em auto;max-width:42em;padding:0 1em;color:#18354a}h2{color:#246863;border-bottom:1px solid #abc}p{break-inside:avoid}small{color:#536576}h2{break-after:avoid}</style>',
  );
  out.write(
    '<title>${safe(trip.title)}</title><h1>${safe(trip.title)}</h1><small>${trip.range}</small>',
  );
  for (var d = 1; d <= trip.days; d++) {
    final ids = trip.indices('stop', d);
    if (ids.isEmpty) continue;
    out.write('<h2>第 $d 天 · ${tripDate(trip.date(d))}</h2>');
    for (final i in ids) {
      final e = trip.entries[i];
      final stay = e['visit']?['stay'] ?? 0;
      final minutes = e['leg']?['minutes'] ?? 0;
      out.write(
        '<p><b>${safe(e['time'] ?? '')}  ${safe(e['name'])}</b><br><small>${safe(travelMode(trip, e))}',
      );
      if (minutes > 0) out.write(' · 在途 $minutes 分钟');
      if (stay > 0) out.write(' · 停留 $stay 分钟');
      out.write('</small></p>');
    }
  }
  return '${out.toString()}</html>';
}

// 浮动本地时间。折行按 UTF-8 字节处理，避免截断中文。
String tripCalendar(Trip t, DateTime now) {
  final lines = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//Love Space//Journey//ZH',
    'CALSCALE:GREGORIAN',
  ];
  String stamp(DateTime d) =>
      d.toIso8601String().split('.').first.replaceAll(RegExp('[-:]'), '');
  String escape(String text) => text
      .replaceAll('\\', '\\\\')
      .replaceAll(RegExp(r'[\r\n]+'), ' ')
      .replaceAll(',', '\\,')
      .replaceAll(';', '\\;');
  void event(String id, String title, DateTime start, int minutes) {
    lines.addAll([
      'BEGIN:VEVENT',
      'UID:${escape(id)}@love-space',
      'DTSTAMP:${stamp(now.toUtc())}Z',
      'DTSTART:${stamp(start)}',
      'DTEND:${stamp(start.add(Duration(minutes: minutes)))}',
      'SUMMARY:${escape(title)}',
      'BEGIN:VALARM',
      'ACTION:DISPLAY',
      'TRIGGER:-PT30M',
      'DESCRIPTION:旅行提醒',
      'END:VALARM',
      'END:VEVENT',
    ]);
  }

  for (final e in t.ofType('stop')) {
    final v = e['visit'];
    if (v?['booking'] == '已取消' || e['done'] == true) continue;
    final start = clockMinutes(e['time']);
    final id = "${t.id}-${e['uid']}";
    if (start != null) {
      final date = t.date(e['day']);
      final stay = v?['stay'] as int? ?? 0;
      event(
        id,
        e['name'],
        DateTime(date.year, date.month, date.day, start ~/ 60, start % 60),
        stay == 0 ? 30 : stay,
      );
    }
    final deadline = DateTime.tryParse(v?['deadline'] ?? '');
    if (deadline != null && deadline.isAfter(now)) {
      event('$id-cancel', "取消截止 · ${e['name']}", deadline, 5);
    }
  }
  if (lines.length == 4) return '';
  lines.add('END:VCALENDAR');
  final output = StringBuffer();
  for (final line in lines) {
    var count = 0;
    for (final rune in line.runes) {
      final ch = String.fromCharCode(rune);
      final size = utf8.encode(ch).length;
      if (count + size > 75) {
        output.write('\r\n ');
        count = 1;
      }
      output.write(ch);
      count += size;
    }
    output.write('\r\n');
  }
  return output.toString();
}
