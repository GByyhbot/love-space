import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/core/together/trip.dart';
import 'package:love_space/features/together/trip_page.dart';

TripData entry(
  String type,
  String name, {
  String time = '',
  int day = 1,
  int cents = 0,
}) => {
  'type': type,
  'name': name,
  'time': time,
  'day': day,
  'cents': cents,
  'photo': '',
  'note': '私密备注',
  'done': false,
};
TripData fixture() => {
  'id': 't1',
  'kind': 'trip',
  'body': <String, dynamic>{
    'title': '青海湖',
    'date': '2028-02-28',
    'days': 3,
    'budget': 5000,
    'revision': 2,
    'entries': [
      entry('stop', '晚餐', time: '19:00'),
      entry('stop', '青海湖日出', time: '06:30'),
      entry('stop', '西海镇', day: 2),
      entry('pack', '防晒霜'),
      entry('cost', '午餐', cents: 3025),
      entry('cost', '公交', cents: 200),
    ],
  },
};

void main() {
  test('旅费按分合计，拒绝超限、小数超过两位和负数', () {
    expect(tripCents('0.01'), 1);
    expect(tripCents('12.5'), 1250);
    for (final bad in ['1.999', '-1', 'NaN', '100000000.01']) {
      expect(tripCents(bad), isNull);
    }
    expect(tripMoney(Trip.fromRecord(fixture()).spent), '32.25');
  });
  test('行程跨闰日，按时间排序，复制时去掉备注、行李和花费', () {
    final trip = Trip.fromRecord(fixture());
    expect(tripDate(trip.date(3)), '2028-03-01');
    expect(trip.indices('stop', 1), [1, 0]);
    final text = trip.itinerary();
    expect(text, contains('2028-02-29'));
    for (final secret in ['私密备注', '防晒霜', '午餐']) {
      expect(text, isNot(contains(secret)));
    }
  });
  Future<List<RequestOptions>> open(
    WidgetTester tester, {
    bool home = false,
  }) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final requests = <RequestOptions>[];
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'));
    var record = fixture();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (o, h) {
          requests.add(o);
          if (o.method != 'GET') {
            record = {'id': 't1', 'kind': 'trip', 'body': o.data['body']};
          }
          h.resolve(
            Response(
              requestOptions: o,
              statusCode: 200,
              data: o.method == 'GET' ? [record] : record,
            ),
          );
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          api.dioProvider.overrideWith((ref) async => dio),
          sseEventsProvider.overrideWith(
            (ref) => const Stream<SseEvent>.empty(),
          ),
        ],
        child: MaterialApp(home: TripPage(id: home ? null : 't1')),
      ),
    );
    await tester.pumpAndSettle();
    return requests;
  }

  testWidgets('320 宽切日、勾选行李、核对预算', (tester) async {
    final requests = await open(tester);
    await tester.tap(find.byTooltip('下一天'));
    await tester.pumpAndSettle();
    expect(find.text('西海镇'), findsOneWidget);
    await tester.tap(find.text('行李'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    final changed = requests.singleWhere((r) => r.method == 'PUT');
    expect(changed.data['body']['revision'], 2);
    expect(changed.data['body']['entries'][3]['done'], true);
    await tester.tap(find.text('花费'));
    await tester.pumpAndSettle();
    expect(find.textContaining('剩余 ¥17.75'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('新建旅记使用共享记录并预填行李', (tester) async {
    final requests = await open(tester, home: true);
    await tester.tap(find.text('新建旅记'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, '海边周末');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    final body = requests.singleWhere((r) => r.method == 'POST').data;
    expect(body['kind'], 'trip');
    expect(body['body']['title'], '海边周末');
    expect(body['body']['entries'], isNotEmpty);
  });
}
