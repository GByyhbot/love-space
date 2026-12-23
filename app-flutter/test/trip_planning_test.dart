import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/together/trip.dart';
import 'package:love_space/core/together/trip_planning.dart';

TripData _stop(int day, String name) =>
    {'type': 'stop', 'day': day, 'name': name, 'time': '09:00'};

DioException _limited({String path = '/api/trips/plan', String? detail}) {
  final options = RequestOptions(path: path, baseUrl: 'https://test.local');
  return DioException(
    requestOptions: options,
    response: Response(
      requestOptions: options,
      statusCode: 429,
      headers: Headers.fromMap({'retry-after': ['1']}),
      data: {'detail': detail ?? '规划请求频繁，请 1 秒后再试'},
    ),
  );
}

void main() {
  test('短行程缺天或字段异常时整段拒绝，重试不混入失败结果', () async {
    final plan = TripDraft('杭州', 2, '', '2028-02-27');
    Future<bool> run(Object? rows) => plan.generate(
      request: (_) async => {'stops': rows},
      active: () => true,
      progress: (_) {},
    );
    for (final bad in [
      null,
      'invalid',
      [_stop(1, '西湖')],
      [_stop(1, '西湖'), null],
      [_stop(1, '西湖'), _stop(2, ' ')],
      [_stop(1, '西湖'), _stop(2, '车站')..['time'] = '25:00'],
      [_stop(1, '西湖'), _stop(2, '车站')..['type'] = 'cost'],
    ]) {
      await expectLater(run(bad), throwsFormatException);
      expect(plan.completed, 0);
      expect(plan.stops, isEmpty);
    }
    expect(await run([_stop(2, '车站'), _stop(1, '市区')]), isTrue);
    expect(plan.stops.map((e) => e['name']), ['市区', '车站']);
  });

  test('总路线空段不能触发分段请求', () async {
    final plan = TripDraft('江南', 8, '', '2028-02-27');
    var calls = 0;
    await expectLater(plan.generate(
      request: (_) async {
        calls++;
        return {'route': ['杭州', ' ']};
      },
      active: () => true,
      progress: (_) {},
    ), throwsFormatException);
    expect(calls, 1);
    expect(plan.route, isEmpty);
  });

  test('连续点击不重复提交，完成后复用草稿', () async {
    final plan = TripDraft('杭州', 1, '', '2028-02-27');
    final gate = Completer<TripData>();
    var calls = 0;
    Future<bool> run() => plan.generate(
      request: (_) {
        calls++;
        return gate.future;
      },
      active: () => true,
      progress: (_) {},
    );
    final first = run();
    expect(await run(), isFalse);
    gate.complete({'stops': [_stop(1, '西湖')]});
    expect(await first, isTrue);
    expect(await run(), isTrue);
    expect(calls, 1);
  });

  test('仅后端明确限流允许重试一次，其他 429 不重发', () async {
    for (final error in [
      _limited(),
      _limited(path: '/api/records/t1'),
      _limited(detail: 'gateway'),
    ]) {
      var calls = 0;
      final plan = TripDraft('杭州', 1, '', '2028-02-27');
      await expectLater(plan.generate(
        request: (_) async {
          calls++;
          if (calls > 2) throw StateError('重复重试');
          throw error;
        },
        active: () => true,
        progress: (_) {},
      ), throwsA(same(error)));
      final local = error.requestOptions.path == '/api/trips/plan' &&
          error.response!.data['detail'] != 'gateway';
      expect(calls, local ? 2 : 1);
      expect(plan.completed, 0);
    }
  });

  test('限流等待期间退出后不再重发', () async {
    final plan = TripDraft('杭州', 1, '', '2028-02-27');
    var active = true;
    var calls = 0;
    final result = await plan.generate(
      request: (_) async {
        calls++;
        throw _limited();
      },
      active: () => active,
      progress: (text) {
        if (text.contains('限流')) active = false;
      },
    );
    expect(result, isFalse);
    expect(calls, 1);
  });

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
            _stop(i, '地点${data['offset'] + i}'),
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
