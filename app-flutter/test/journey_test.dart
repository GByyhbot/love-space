import 'dart:convert';
import 'package:love_space/core/together/trip_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/together/trip.dart';
import 'package:love_space/core/together/journey.dart';

Trip journey({bool settled = false}) => Trip.fromRecord({
  'id': 'j',
  'body': <String, dynamic>{
    'title': '周末',
    'date': '2027-01-01',
    'days': 2,
    'budget': 20000,
    'journey': {
      'mode': '自驾',
      'daily': {'1': '骑行'},
      'price': 800,
      'fuel': 750,
    },
    'entries': <TripData>[
      {
        'uid': 'a',
        'type': 'stop',
        'name': 'A',
        'day': 1,
        'time': '09:00',
        'visit': {'stay': 90, 'estimate': 5000, 'per_person': true},
      },
      {
        'uid': 'b',
        'type': 'stop',
        'name': 'B',
        'day': 1,
        'time': '10:40',
        'leg': {'mode': '步行', 'minutes': 15, 'buffer': 5, 'estimate': 0},
      },
      {
        'type': 'cost',
        'name': '订金',
        'day': 1,
        'target': 'a',
        'cents': 4100,
        'refund': 100,
        'settled': settled,
      },
      {'type': 'cost', 'name': '餐饮', 'day': 2, 'cents': 500},
    ],
  },
});
void main() {
  test('仅有偏好的旧记录可读取，旧地点两次加载的编号一致', () {
    final base = <String, dynamic>{
      'id': 't',
      'body': <String, dynamic>{'plans': <String, dynamic>{}},
    };
    expect(Trip.fromRecord(base).entries, isEmpty);
    base['body']['entries'] = [
      <String, dynamic>{'type': 'stop', 'name': 'A'},
      <String, dynamic>{'type': 'stop', 'name': 'A'},
    ];
    final first = Trip.fromRecord(base);
    expect(
      first.entries.first['uid'],
      Trip.fromRecord(base).entries.first['uid'],
    );
    expect(first.entries.last['uid'], isNot(first.entries.first['uid']));
    expect(base['body']['entries'].first['uid'], isNull);
  });

  test('离线行程转义文本，日历折行，不导出私人备注', () {
    final t = journey();
    t.entries[0]['name'] = '<script>西湖</script>\nEND:VEVENT${'杭州' * 20}';
    t.entries[0]['note'] = 'private';
    final html = offlineItinerary(t);
    expect(html, isNot(contains('<script>')));
    expect(html, isNot(contains('private')));
    final ics = tripCalendar(t, DateTime.utc(2026));
    expect(ics, isNot(contains('private')));
    expect(ics, contains('DTSTART:20270101T090000'));
    expect(ics, contains('TRIGGER:-PT30M'));
    expect(ics.split('\r\n').every((l) => utf8.encode(l).length <= 75), isTrue);
    expect(ics.split('\r\n').where((l) => l == 'END:VEVENT').length, 2);
  });
  test('仅允许替换没有锁定、付款、照片和日记的 AI 地点', () {
    final t = journey();
    for (final e in t.ofType('stop')) {
      e['visit'] = {'source': 'AI'};
    }
    expect(replaceableSuggestions(t, {1}), [t.entries[1]]);
    t.entries[1]['diary'] = '记忆';
    expect(replaceableSuggestions(t, {1}), isEmpty);
  });

  test('交通优先顺序与油费单位', () {
    final t = journey();
    expect(travelMode(t, t.entries[1]), '步行');
    expect(travelMode(t, t.entries[0]), '骑行');
    expect(travelMode(t, {'day': 2}), '自驾');
    expect(fuelCost(t, 100), 6000);
    expect(scheduleAlerts(t, 1)[1], contains('10 分钟'));
  });
  test('结清后不重复计费，部分退款保留净额，免费与未知分开', () {
    final t = journey();
    final totals = JourneyTotals(t);
    expect(t.spent, 4500);
    expect(totals.estimated, 10000);
    expect(totals.forecast, 10500);
    expect(JourneyTotals(journey(settled: true)).forecast, 4500);
    expect(estimateFor(t.entries[1], true), 0);
    expect(estimateFor(t.entries[1], false), isNull);
    expect(totals.byDay, {1: 4000, 2: 500});
  });
  test('删除地点保留实际支出，手动顺序优先于时间', () {
    final t = journey();
    t.entries[1]['rank'] = 0;
    t.entries[0]['rank'] = 1;
    expect(t.indices('stop', 1), [1, 0]);
    final rows = removeJourneyEntry(t, 0);
    expect(rows[1]['target'], isNull);
    expect(netCost(rows[1]), 4000);
    expect(rows[1]['uid'], isNotEmpty);
  });
}
