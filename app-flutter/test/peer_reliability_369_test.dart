import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/peer/peer_track_data.dart';
import 'package:love_space/features/together/amap_track_map.dart';

void main() {
  PeerTrackPoint point(double ts, {String trigger = '', double lat = 30}) =>
      PeerTrackPoint(ts: ts, lat: lat, lng: 120, trigger: trigger);

  test('同一时刻的两个位置均作单点，前后正常轨迹保留', () {
    final side = PeerTrackSide(level: 'exact', points: [
      point(10), point(20), point(30), point(30, lat: 31), point(40), point(50),
    ]);
    final display = trackPresentation(side);
    expect(display.singles.map((p) => p.lat), unorderedEquals([30, 31]));
    expect(display.runs.map((r) => r.map((p) => p.ts)), [
      [10, 20],
      [40, 50],
    ]);
  });

  test('服务端给出整条线时仍按原始 C2 和长缺口断开', () {
    final points = [
      point(10), point(20), point(30, trigger: 'unlock'),
      point(40), point(50), point(1851), point(1861),
    ];
    final display = trackPresentation(PeerTrackSide(
      level: 'exact',
      points: points,
      trackRuns: [points.where((p) => p.trigger.isEmpty).toList()],
    ));
    expect(display.singles.single.trigger, 'unlock');
    expect(display.runs.map((r) => r.map((p) => p.ts)), [
      [10, 20],
      [40, 50],
      [1851, 1861],
    ]);
  });
}
