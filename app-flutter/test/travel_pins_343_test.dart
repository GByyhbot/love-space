import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/together/trip.dart';
import 'package:love_space/features/album/photo_map_page.dart';

Trip journey(String id, List<TripData> entries) => Trip.fromRecord({
  'id': id,
  'body': {
    'title': id,
    'date': '2024-02-29',
    'entries': entries,
  },
});

TripData stop(num? lat, num? lng, {bool done = true}) => {
  'type': 'stop', 'day': 2, 'name': '海边',
  'done': done, 'lat': lat, 'lng': lng, 'photo': 'pic',
};

void main() {
  test('照片和计划不能代替到访，丢弃无效位置', () {
    final pins = TravelPins([
      journey('a', [
        stop(30, 120, done: false), stop(null, 120), stop(31, null),
        stop(double.nan, 0), stop(91, 0), stop(0, -181),
        {...stop(30, 120), 'type': 'cost'},
      ]),
    ]);
    expect(pins.visits, isEmpty);
    expect(pins.bounds(null), isNull);
  });

  test('同址保留两段旅记，日期按行程天数跨月', () {
    final pins = TravelPins([
      journey('a', [stop(30, 120)]),
      journey('b', [stop(30.0, 120.0)]),
    ]);
    final group = pins.visits.values.single;
    expect(group.map((e) => e['tripId']), ['a', 'b']);
    expect(group.first['date'], '2024-03-01');
    expect(pins.bounds(null), {
      'min_lat': 30, 'max_lat': 30, 'min_lng': 120, 'max_lng': 120,
    });
  });

  test('合并全景不改写照片坐标范围', () {
    final pins = TravelPins([journey('a', [stop(-5, 125), stop(20, 120)])]);
    const photos = <String, double>{
      'min_lat': 0, 'max_lat': 30, 'min_lng': 90, 'max_lng': 100,
    };
    expect(pins.bounds(photos), {
      'min_lat': -5, 'max_lat': 30, 'min_lng': 90, 'max_lng': 125,
    });
    expect(TravelPins(const []).bounds(photos), photos);
  });
}
