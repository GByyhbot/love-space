import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/sse/sse_client.dart';
import 'package:love_space/core/together/trip.dart';
import 'package:love_space/core/together/trip_tools.dart';
import 'package:love_space/features/together/trip_map.dart';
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
    bool visited = false,
  }) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final requests = <RequestOptions>[];
    final dio = Dio(BaseOptions(baseUrl: 'https://test.local'));
    var record = fixture();
    if (visited) {
      record['body']['entries'][0].addAll(<String, dynamic>{
        'done': true,
        'lat': 35.0,
        'lng': 100.0,
      });
    }
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (o, h) {
          requests.add(o);
          if (o.path == '/api/me') {
            h.resolve(
              Response(
                requestOptions: o,
                statusCode: 200,
                data: <String, dynamic>{
                  'user': {'id': 'member'},
                },
              ),
            );
            return;
          }
          if (o.path == '/api/trips/plan') {
            h.resolve(
              Response(
                requestOptions: o,
                statusCode: 200,
                data: <String, dynamic>{
                  'stops': [
                    entry('stop', '湖畔步道', time: '10:00'),
                    entry('stop', '环湖骑行', day: 2, time: '09:30'),
                    entry('stop', '车站', day: 3, time: '12:00'),
                  ],
                },
              ),
            );
            return;
          }
          if (o.method != 'GET') {
            record = {
              'id': 't1',
              'kind': 'trip',
              'client_id': o.data['client_id'],
              'body': <String, dynamic>{
                ...o.data['body'] as TripData,
                'revision': (o.data['body']['revision'] ?? 0) + 1,
              },
            };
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

  testWidgets('双方规划在窄屏显示日期和偏好，取消不提交', (tester) async {
    final requests = await open(tester);
    await tester.tap(find.textContaining('双人规划'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最早出发'), findsOneWidget);
    expect(find.textContaining('最晚返程'), findsOneWidget);
    expect(find.text('轻松'), findsOneWidget);
    expect(find.text('想去的地方'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(requests.every((r) => r.method == 'GET'), isTrue);
    expect(tester.takeException(), isNull);
  });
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

  test('订单识别按真实日期归档，不保留短信和身份信息，不重复导入', () {
    final trip = Trip.fromRecord(fixture());
    final rail = bookingStop(
      trip,
      '2028-02-29 8:05 G101 北京南→上海虹桥 订单号123456789',
    )!;
    expect(rail['day'], 2);
    expect(rail['time'], '08:05');
    expect(rail['name'], '列车 G101  北京南 → 上海虹桥');
    expect(rail.toString(), isNot(contains('123456789')));
    expect(bookingStop(trip, '03月01日 MU5102')?['name'], '航班 MU5102');
    expect(bookingStop(trip, '02/28 入住湖畔酒店')?['name'], '入住 湖畔酒店');
    expect(bookingStop(trip, '02/30 入住湖畔酒店'), isNull);
    expect(bookingStop(trip, '02/28 购物订单 3980'), isNull);
    expect(freshStops(trip, [rail, rail, ...trip.ofType('stop')]), [rail]);
  });
  test('路线优化仅缩短距离，保留定时、已到访和原始输入', () {
    final stops = [
      for (final i in [1, 4, 3, 2, 5, 6])
        {...entry('stop', '站点'), 'lat': 35.0, 'lng': 100.0 + i},
    ];
    stops[4]['done'] = true;
    stops[5]['time'] = '17:00';
    final result = shorterRoute(stops);
    expect(result, [
      stops[0],
      stops[3],
      stops[2],
      stops[1],
      stops[4],
      stops[5],
    ]);
    expect(routeMeters(result), lessThan(routeMeters(stops)));
    stops[2].remove('lat');
    expect(shorterRoute(stops), same(stops));
  });
  test('旅行相册按日期时间收录和去重，回忆报告仅列出到访地点', () {
    final trip = Trip.fromRecord(fixture());
    trip.entries[0]['photo'] = 'x';
    trip.entries[1]['photo'] = 'y';
    trip.entries[2]['photo'] = 'x';
    trip.entries[1]['done'] = true;
    expect(travelPhotos(trip).map((p) => p['photo']), ['y', 'x']);
    final report = tripReport(trip);
    expect(report, contains('青海湖日出'));
    expect(report, isNot(contains('晚餐')));
    expect(report, contains('17.75'));
    expect(report, contains('10.75'));
  });
  testWidgets('旅记工具窄屏预览订单，确认前不写入', (tester) async {
    final requests = await open(tester);
    await tester.tap(find.textContaining('旅行工具'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('导入车票'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '02月29日 09:00 G101');
    await tester.tap(find.text('识别预览'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('列车 G101'), findsOneWidget);
    expect(requests.every((r) => r.method == 'GET'), isTrue);
    await tester.tap(find.text('追加到旅记'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(
      requests
          .singleWhere((r) => r.method == 'PUT')
          .data['body']['entries']
          .last['day'],
      2,
    );
  });
  testWidgets('坐标示意图兼容重叠点', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TripMap(
            route: true,
            points: List.filled(2, {'lat': 33.0, 'lng': 101.0, 'name': '车站'}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('坐标示意图'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 预览只发送目的地、天数与偏好，取消不写入', (tester) async {
    final requests = await open(tester);
    await tester.tap(find.textContaining('旅行工具'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('AI 生成攻略'));
    await tester.pumpAndSettle();
    expect(find.textContaining('剩余 3 天'), findsOneWidget);
    expect(find.textContaining('预计调用 AI 1 次'), findsOneWidget);
    await tester.tap(find.text('生成预览'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('湖畔步道'), findsOneWidget);
    expect(requests.singleWhere((r) => r.method == 'POST').data, {
      'destination': '青海湖',
      'days': 3,
      'preference': '',
    });
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('湖畔步道'), findsNothing);
    expect(requests.where((r) => r.method == 'PUT'), isEmpty);
  });
  testWidgets('共同足迹只标记已到访地点，不画计划连线', (tester) async {
    await open(tester, home: true, visited: true);
    await tester.tap(find.text('共同旅行足迹'));
    await tester.pumpAndSettle();
    final map = tester.widget<TripMap>(find.byType(TripMap));
    expect(map.route, isFalse);
    expect(map.points.single['name'], '晚餐');
    expect(tester.takeException(), isNull);
  });
  testWidgets('双人回忆报告在窄屏可打开，无照片时保留报告', (tester) async {
    await open(tester);
    await tester.tap(find.textContaining('旅行工具'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('双人回忆报告'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.textContaining('自动收录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
