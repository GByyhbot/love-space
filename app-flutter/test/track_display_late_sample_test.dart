import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/peer/peer_track_data.dart';
import 'package:love_space/features/together/amap_track_map.dart';

// The real-day fixture contains private location history. It stays outside git.
Map<String, dynamic> _fixture(String path, String key) {
  final raw = File(path).readAsStringSync();
  return (jsonDecode(raw) as Map<String, dynamic>)[key] as Map<String, dynamic>;
}

int _runIndexOf(TrackPresentation display, double ts) =>
    display.runs.indexWhere((run) => run.first.ts <= ts && ts <= run.last.ts);

void main() {
  final fixturePath = Platform.environment['LOVE_TRACK_DISPLAY_FIXTURE'];
  if (fixturePath == null) {
    test(
      '真实日期样本 A / B',
      () {},
      skip: 'Set LOVE_TRACK_DISPLAY_FIXTURE to the local fixture.',
    );
  } else {
    group('样本 A：413 米步行被迟到点误切', () {
      final side = PeerTrackSide.fromJson(_fixture(fixturePath, 'sample_a'));
      final points = [...side.points]..sort((a, b) => a.ts.compareTo(b.ts));

      test('整段呈现为一段，标记只剩起点/终点（停留点另画），无散点', () {
        final display = trackPresentation(side);
        expect(points, hasLength(54));
        expect(display.runs, hasLength(1));
        expect(display.singles, isEmpty);
        expect(trackMapMarkers(side).map((m) => m.label), ['起点', '终点']);
        expect(side.stays, hasLength(2));
        expect(trackPolylineSpans(side), isNotEmpty);
      });

      test('原两刀（895 秒/125 米、240 秒/191 米）按迟到采样连上', () {
        final display = trackPresentation(side);
        // 18:07:00 → 18:21:55：静止心跳后首个移动采样，隐含 0.14 m/s。
        expect(points[33].ts, closeTo(26115.1, 0.1));
        expect(points[34].ts, closeTo(27009.9, 0.1));
        // 18:24:55 → 18:28:55：解锁迟滞，隐含 0.80 m/s，端速 0.52 > 0.5。
        expect(points[38].ts, closeTo(27189.9, 0.1));
        expect(points[39].ts, closeTo(27429.9, 0.1));
        final walk = _runIndexOf(display, points[33].ts);
        expect(walk, isNonNegative);
        for (final i in [34, 38, 39, 41]) {
          expect(_runIndexOf(display, points[i].ts), walk);
        }
      });

      test('里程仍按原展示线计，不随显示分段变化', () {
        expect(side.continuousDistanceM, closeTo(412.9, 0.05));
      });
    });

    group('样本 B：58 公里往返防回归', () {
      final side = PeerTrackSide.fromJson(_fixture(fixturePath, 'sample_b'));

      test('段数不多于 13，返程腿不比原来碎（原 2 段）', () {
        final display = trackPresentation(side);
        expect(side.points, hasLength(295));
        expect(display.runs, hasLength(1));
        // 返程 17:54:59–18:55:31（相对首点 64098–67731 秒）。
        final returnRuns = display.runs
            .where((run) => run.last.ts >= 64098 && run.first.ts <= 67731)
            .length;
        expect(returnRuns, 1);
        expect(side.continuousDistanceM, closeTo(58038.0, 0.05));
      });
    });
  }

  group('迟到采样覆盖的边界', () {
    PeerTrackPoint p(double ts, double lng, double? speed, {double? acc}) =>
        PeerTrackPoint(ts: ts, lat: 31, lng: lng, speed: speed, acc: acc);

    test('快速语境不覆盖：两端 ≥2.5 m/s 的 180 秒缺口照断', () {
      // 180 秒走 300 米（隐含 1.7 m/s）也不连：此刻应是密集采样。
      final side = PeerTrackSide(
        level: 'exact',
        points: [p(0, 121, 3), p(30, 121.0001, 3), p(210, 121.0033, 3)],
      );
      expect(trackPresentation(side).runs.single.map((x) => x.ts), [0, 30]);
    });

    test('慢速语境隐含速度超出步行上限仍断', () {
      // 300 秒 1 公里（3.2 m/s）不是步行迟到点。
      final side = PeerTrackSide(
        level: 'exact',
        points: [p(0, 121, 1), p(30, 121.0001, 1), p(330, 121.0106, 1)],
      );
      expect(trackPresentation(side).runs.single.map((x) => x.ts), [0, 30]);
    });

    test('位移近零或在定位精度内的长间隔不当移动', () {
      // 600 秒挪 30 米：低于 50 米下限；600 秒挪 70 米但两端精度合计 80 米。
      final side = PeerTrackSide(
        level: 'exact',
        points: [
          p(0, 121, 0),
          p(30, 121, 0),
          p(630, 121.00032, 0),
          p(660, 121.00032, 0, acc: 40),
          p(1260, 121.00106, 0, acc: 40),
          p(1290, 121.00106, 0, acc: 40),
        ],
      );
      expect(trackPresentation(side).runs, hasLength(3));
    });

    test('同一停留簇的延迟心跳保持原锚点，超出数据层上限才断', () {
      final side = PeerTrackSide(
        level: 'exact',
        points: [
          p(0, 121, 0),
          p(960, 121, 0),
          p(1920, 121, 0),
          p(3721, 121, 0),
        ],
        stays: const [PeerTrackStay(lat: 31, lng: 121, arrivedAt: 0)],
      );
      final display = trackPresentation(side);
      expect(display.runs.single.map((point) => point.ts), [0, 960, 1920]);
      expect(display.singles.single.ts, 3721);
    });

    test('慢速迟到采样连上；超过 30 分钟的数据层缺口与 C2 点照断', () {
      final side = PeerTrackSide(
        level: 'exact',
        points: [
          p(0, 121, 0),
          p(600, 121.003, 1), // 600 秒 286 米：迟到采样，连
          p(630, 121.0033, 1),
          const PeerTrackPoint(
            ts: 700,
            lat: 31,
            lng: 121.0036,
            trigger: 'unlock',
          ),
          p(760, 121.0039, 1),
          p(790, 121.0042, 1),
          p(2600, 121.02, 1), // 1810 秒：数据层断
          p(2630, 121.0203, 1),
        ],
      );
      final display = trackPresentation(side);
      expect(display.runs.map((run) => run.map((x) => x.ts)), [
        [0, 600, 630],
        [760, 790],
        [2600, 2630],
      ]);
      expect(display.singles.single.trigger, 'unlock');
    });
  });
}
