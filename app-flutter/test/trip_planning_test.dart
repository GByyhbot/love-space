import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/together/trip.dart';
import 'package:love_space/core/together/trip_planning.dart';

void main() {
  test('时间交集包含首尾、单日和闰日，无共同日期不自动排程', () {
    final a = <String, dynamic>{'start': '2028-02-28', 'end': '2028-02-29'};
    final b = <String, dynamic>{'start': '2028-02-29', 'end': '2028-03-02'};
    expect(commonWindow([a]), isNull);
    final range = commonWindow([a, b])!;
    expect(calendarDays(range.$1, range.$2), 1);
    expect(calendarDays(DateTime(2028, 2, 28), DateTime(2028, 3, 1)), 3);
    b['start'] = '2028-03-01';
    expect(commonWindow([a, b]), isNull);
  });

  test('只带授权偏好，不包含空闲日期或账号', () {
    final trip = Trip.fromRecord({
      'id': 't',
      'body': <String, dynamic>{
        'budget': 230000,
        'plans': {
          'account-a': <String, dynamic>{'likes': '保密', 'share_ai': false},
          'account-b': <String, dynamic>{
            'start': '2029-05-20',
            'pace': '轻松',
            'likes': '自然',
            'places': '海滩',
            'avoid': '夜爬',
            'share_ai': true,
          },
        },
      },
    });
    final text = sharedBrief(trip);
    for (final word in ['自然', '海滩', '夜爬', '轻松', '2300.00']) {
      expect(text, contains(word));
    }
    for (final word in ['account', '保密', '2029']) {
      expect(text, isNot(contains(word)));
    }
  });

  test('15 天总路线只生成一次，失败从第 8 天继续，正确衔接终点', () async {
    expect([1, 7, 8, 15, 366].map(planCalls), [1, 1, 3, 4, 54]);
    final plan = TripDraft('江南', 15, '', '2028-02-27');
    final calls = <TripData>[];
    Future<TripData> send(TripData data) async {
      calls.add(data);
      if (data['stage'] == 'outline') {
        return {
          'route': ['杭州', '苏州', '上海'],
        };
      }
      if (calls.length == 3) throw const FormatException();
      return {
        'stops': [
          for (int i = 1; i <= data['days']; i++)
            {'day': i, 'name': '地点${data['offset'] + i}'},
        ],
      };
    }

    Future<bool> run() =>
        plan.generate(request: send, active: () => true, progress: (_) {});
    await expectLater(run(), throwsFormatException);
    expect(plan.completed, 7);
    expect(await run(), isTrue);
    expect(calls.map((c) => c['offset']), [null, 0, 7, 7, 14]);
    expect(calls.last['previous_stop'], '地点14');
    expect(calls.last['visited'], contains('地点1'));
    expect(plan.stops.map((r) => r['day']), List.generate(15, (i) => i + 1));
    expect(await run(), isTrue);
    expect(calls, hasLength(5));
  });

  test('关闭表单后不再提交后续计费请求', () async {
    final plan = TripDraft('四川', 10, '', '2029-04-01');
    var active = true;
    var calls = 0;
    expect(
      await plan.generate(
        active: () => active,
        progress: (_) {},
        request: (data) async {
          calls++;
          active = false;
          return {
            'route': ['成都', '乐山'],
          };
        },
      ),
      isFalse,
    );
    expect(calls, 1);
    expect(plan.stops, isEmpty);
  });
}
