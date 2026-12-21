import 'trip.dart';

const travelModes = [
  '默认',
  '步行',
  '骑行',
  '自驾',
  '打车',
  '公交',
  '地铁',
  '高铁',
  '火车',
  '飞机',
  '轮船',
  '其他',
];
const travelKinds = ['地点', '出发', '景点', '餐饮', '住宿', '车站', '机场', '返程', '其他'];
const categories = ['交通', '住宿', '餐饮', '门票', '购物', '其他'];

String travelMode(Trip t, TripData e) {
  final j = t.body['journey'];
  for (final m in [
    e['leg']?['mode'],
    j?['daily']?["${e['day']}"],
    j?['mode'],
  ]) {
    if (m is String && m != '默认') return m;
  }
  return '待定';
}

int? estimateFor(TripData e, bool transit) {
  final item = e[transit ? 'leg' : 'visit'];
  if (!transit && item?['booking'] == '已取消') return 0;
  final n = item?['estimate'] as int?;
  return n == null ? null : n * (item['per_person'] == true ? 2 : 1);
}

int? fuelCost(Trip t, int km) {
  final fuel = t.body['journey']?['fuel'] as int? ?? 0;
  final price = t.body['journey']?['price'] as int? ?? 0;
  if (km <= 0 || fuel <= 0 || price <= 0) return null;
  return (km * fuel * price / 10000).round();
}

class JourneyTotals {
  JourneyTotals(Trip t) {
    final closed = <String>{};
    for (final cost in t.ofType('cost')) {
      final n = netCost(cost);
      final key = "${cost['target']}:${cost['transit'] == true}";
      if (cost['target'] != null) {
        paid[key] = (paid[key] ?? 0) + n;
        if (cost['settled'] != false) closed.add(key);
      }
      final category = cost['category'] as String? ?? '其他';
      final name = cost['payer'] as String? ?? '';
      final payer = name.isEmpty ? '未指定' : name;
      byCategory[category] = (byCategory[category] ?? 0) + n;
      byPayer[payer] = (byPayer[payer] ?? 0) + n;
      final day = cost['day'] as int;
      byDay[day] = (byDay[day] ?? 0) + n;
      actual += n;
    }
    forecast = actual;
    for (final e in t.ofType('stop')) {
      for (final transit in [false, true]) {
        final key = "${e['uid']}:$transit";
        final n = estimateFor(e, transit);
        if (n == null) {
          if (!closed.contains(key) &&
              (!transit || e['leg'] != null || travelMode(t, e) != '待定')) {
            unknown++;
          }
          continue;
        }
        estimated += n;
        final rest = n - (paid[key] ?? 0);
        if (!closed.contains(key) && rest > 0) forecast += rest;
      }
    }
  }
  int actual = 0, estimated = 0, forecast = 0, unknown = 0;
  final byCategory = <String, int>{},
      byPayer = <String, int>{},
      paid = <String, int>{};
  final byDay = <int, int>{};
}

List<TripData> removeJourneyEntry(Trip t, int i) {
  final removed = t.entries[i];
  final rows = t.entries.toList()..removeAt(i);
  return [
    for (final e in rows)
      if (e['target'] != null && e['target'] == removed['uid'])
        {...e, 'target': null, 'transit': false}
      else
        e,
  ];
}

int? clockMinutes(String? clock) {
  if (clock == null || !RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(clock)) {
    return null;
  }
  return int.parse(clock.substring(0, 2)) * 60 + int.parse(clock.substring(3));
}

String clockText(int m) =>
    "${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}";

Map<int, String> scheduleAlerts(Trip t, int day) {
  final alerts = <int, String>{};
  int? end;
  for (final i in t.indices('stop', day)) {
    final e = t.entries[i];
    final start = clockMinutes(e['time']);
    final need =
        (end ?? 0) +
        (e['leg']?['minutes'] as int? ?? 0) +
        (e['leg']?['buffer'] as int? ?? 0);
    if (start != null && end != null && start < need) {
      alerts[i] = '时间冲突，至少差 ${need - start} 分钟';
    }
    if (start != null || end != null) {
      end =
          (start == null || end != null && need > start ? need : start) +
          (e['visit']?['stay'] as int? ?? 0);
      if (end > 1440) alerts[i] = '预计跨天，请核对次日安排';
    }
  }
  return alerts;
}

List<String> journeyReminders(Trip t, DateTime now) {
  final result = <String>[];
  final today = DateTime(now.year, now.month, now.day);
  final left = DateTime.utc(
    t.start.year,
    t.start.month,
    t.start.day,
  ).difference(DateTime.utc(today.year, today.month, today.day)).inDays;
  if (left > 0) result.add('还有 $left 天出发');
  for (final e in t.ofType('stop')) {
    final v = e['visit'];
    if (v?['booking'] == '已取消') continue;
    if (v?['booking'] == '待订') result.add("${e['name']} · 尚未预订");
    final due = DateTime.tryParse(v?['deadline'] ?? '');
    if (due != null && due.isAfter(now)) {
      result.add("${e['name']} · ${v['deadline']} 前可取消");
    }
    if (t.date(e['day']) == today && e['done'] != true && e['time'] != '') {
      result.add("今天 ${e['time']} · ${e['name']}");
    }
  }
  return result;
}

// 仅允许显式替换未编辑、未消费的 AI 建议。手动、已订和已执行的数据不可被批量重排覆盖。
List<TripData> replaceableSuggestions(Trip t, Set<int> days) {
  final linked = t.ofType('cost').map((e) => e['target']).toSet();
  return t.ofType('stop').where((e) {
    final visit = e['visit'];
    return days.contains(e['day']) &&
        visit?['source'] == 'AI' &&
        visit['locked'] != true &&
        (visit['booking'] ?? '无') == '无' &&
        e['done'] != true &&
        !linked.contains(e['uid']) &&
        e['lat'] == null &&
        e['rank'] == null &&
        ['arrived', 'left', 'photo', 'diary'].every((k) => (e[k] ?? '') == '');
  }).toList();
}
