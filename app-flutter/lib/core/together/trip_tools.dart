import '../peer/peer_report_data.dart' show haversineMeters;
import 'trip.dart';

bool pinned(TripData stop) => stop['lat'] is num && stop['lng'] is num;
double _distance(TripData a, TripData b) => haversineMeters(
  a['lat'].toDouble(),
  a['lng'].toDouble(),
  b['lat'].toDouble(),
  b['lng'].toDouble(),
);
double routeMeters(List<TripData> points) {
  double total = 0;
  for (var i = 1; i < points.length; i++) {
    total += _distance(points[i - 1], points[i]);
  }
  return total;
}

// 固定首站、已到访与定时点，逐段尝试反转，只有总距离缩短才接受。
List<TripData> shorterRoute(List<TripData> stops) {
  if (stops.length > 80 || !stops.every(pinned)) return stops;
  bool fixed(TripData e) =>
      e['done'] == true ||
      e['time'] != '' ||
      e['visit']?['locked'] == true ||
      e['visit']?['booking'] == '已订' ||
      e['visit']?['kind'] == '返程';
  final out = stops.toList();
  for (var pass = 0; pass < 8; pass++) {
    var changed = false;
    for (var i = 1; i < out.length - 1; i++) {
      if (fixed(out[i])) continue;
      for (var j = i + 1; j < out.length; j++) {
        if (fixed(out[j])) break;
        double edges(int first, int last) =>
            _distance(out[i - 1], out[first]) +
            (j + 1 < out.length ? _distance(out[last], out[j + 1]) : 0);
        if (edges(j, i) + 1 < edges(i, j)) {
          out.setRange(i, j + 1, out.sublist(i, j + 1).reversed);
          changed = true;
        }
      }
    }
    if (!changed) break;
  }
  return out;
}

List<TripData> freshStops(Trip trip, Iterable<TripData> rows) {
  String key(TripData e) => '${e['day']}|${e['time']}|${e['name'].trim()}';
  final seen = trip.ofType('stop').map(key).toSet();
  return rows.where((r) => seen.add(key(r))).toList();
}

// 一行一笔，不保存短信原文、订单号、乘客身份等字段。
TripData? bookingStop(Trip trip, String text) {
  final match = RegExp(
    r'(?:(\d{4})[-年/.])?(\d{1,2})[-月/.](\d{1,2})日?(?!\d)',
  ).firstMatch(text);
  if (match == null) return null;
  int? day;
  for (var i = 1; i <= trip.days; i++) {
    final date = trip.date(i);
    if ((match[1] == null || int.parse(match[1]!) == date.year) &&
        date.month == int.parse(match[2]!) &&
        date.day == int.parse(match[3]!)) {
      day = i;
      break;
    }
  }
  if (day == null) return null;
  final clock = RegExp(
    r'(?<!\d)([01]?\d|2[0-3])[:：]([0-5]\d)(?!\d)',
  ).firstMatch(text);
  final time = clock == null ? '' : '${clock[1]!.padLeft(2, '0')}:${clock[2]}';
  final hotel = RegExp(
    r'[\u4e00-\u9fffA-Za-z·]{1,36}(?:酒店|宾馆|民宿|客栈|度假村)',
  ).firstMatch(text);
  final code = RegExp(
    r'(?<![A-Z0-9])([GDCZTKYS]\d{1,4}|[A-Z][A-Z0-9]\d{3,4}|\d[A-Z]\d{3,4})(?![A-Z0-9])',
  ).firstMatch(text.toUpperCase());
  String name;
  if (hotel != null) {
    name = '入住 ${hotel[0]!.replaceFirst(RegExp(r"^.*(?:入住|预订|预定)"), "")}';
  } else if (code != null) {
    final id = code[0]!;
    final rail =
        RegExp(r'^[GDCZTKYS]\d{1,4}$').hasMatch(id) && !text.contains('航班');
    final route = RegExp(
      r'([\u4e00-\u9fff]{2,12})\s*(?:→|至|到|[-—]+|->)\s*([\u4e00-\u9fff]{2,12})',
    ).firstMatch(text);
    name =
        '${rail ? "列车" : "航班"} $id${route == null ? "" : "  ${route[1]} → ${route[2]}"}';
  } else {
    return null;
  }
  return {
    'type': 'stop',
    'name': name,
    'visit': <String, dynamic>{
      'source': '订单',
      'booking': '已订',
      'locked': true,
      'kind': hotel != null
          ? '住宿'
          : name.startsWith('列车')
          ? '车站'
          : '机场',
      if (code != null && hotel == null) 'code': code[0],
    },
    if (hotel == null)
      'leg': <String, dynamic>{'mode': name.startsWith('列车') ? '火车' : '飞机'},
    'time': time,
    'day': day,
    'photo': '',
    'note': '',
    'done': false,
  };
}

List<TripData> travelPhotos(Trip trip) {
  final seen = <String>{};
  return [
    for (var d = 1; d <= trip.days; d++)
      for (final i in trip.indices('stop', d))
        if ((trip.entries[i]['photo'] ?? '') != '' &&
            seen.add(trip.entries[i]['photo']))
          trip.entries[i],
  ];
}

String tripReport(Trip trip) {
  final stops = trip.ofType('stop'), pack = trip.ofType('pack');
  final done = stops.where((e) => e['done'] == true).length;
  final costs = trip.ofType('cost');
  final lines = [
    trip.title,
    '${tripDate(trip.start)} — ${tripDate(trip.date(trip.days))}',
    '${trip.days} 天 · 到访 $done / ${stops.length} 站 · ${travelPhotos(trip).length} 张照片',
    '已备行李 ${pack.where((e) => e['done'] == true).length} / ${pack.length} 件',
    '共花费 ¥${tripMoney(trip.spent)} · 日均 ¥${tripMoney((trip.spent / trip.days).round())}',
    if (trip.budget > 0)
      '${trip.spent > trip.budget ? "超预算" : "预算剩余"} ¥${tripMoney((trip.budget - trip.spent).abs())}',
  ];
  for (var day = 1; day <= trip.days; day++) {
    final places = trip
        .indices('stop', day)
        .map((i) => trip.entries[i])
        .where((e) => e['done'] == true);
    final spent = costs
        .where((e) => e['day'] == day)
        .fold<int>(0, (s, e) => s + netCost(e));
    if (places.isEmpty && spent == 0) continue;
    lines.add(
      '\n第 $day 天 · ${tripDate(trip.date(day))} · ¥${tripMoney(spent)}',
    );
    if (places.isNotEmpty) lines.add(places.map((e) => e['name']).join(' → '));
  }
  return lines.join('\n');
}
