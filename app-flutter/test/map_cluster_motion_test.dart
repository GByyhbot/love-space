import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/peer/map_cluster_motion.dart';

void main() {
  group('212 地图缩放聚散（Map Cluster）', () {
    test('展开系数按 mix(0.55, 1.55, progress) 随缩放连续递增', () {
      final low = mapClusterSpreadFactor(1.0);
      final mid = mapClusterSpreadFactor(2.25);
      final high = mapClusterSpreadFactor(3.5);
      expect(low, closeTo(0.55, 1e-6));
      expect(high, closeTo(1.55, 1e-6));
      expect(mid, greaterThan(low));
      expect(mid, lessThan(high));
    });

    test('标记尺寸随缩放略微收敛（缩小叠放压层次，放大散开略缩）', () {
      expect(mapClusterPinScale(1.0), greaterThan(mapClusterPinScale(3.5)));
    });

    test('近邻点在低缩放向簇中心聚拢，放大后连续散开且无跳变', () {
      const pts = [
        Offset(100, 100),
        Offset(118, 104),
        Offset(108, 120),
      ];
      final gathered = computeZoomClusterPositions(pts, zoom: 1.0);
      final mid = computeZoomClusterPositions(pts, zoom: 2.0);
      final spread = computeZoomClusterPositions(pts, zoom: 3.5);

      double avgDist(List<MapClusterPoint> list) {
        final cx = list.fold<double>(0, (s, p) => s + p.position.dx) / list.length;
        final cy = list.fold<double>(0, (s, p) => s + p.position.dy) / list.length;
        final center = Offset(cx, cy);
        return list.fold<double>(0, (s, p) => s + (p.position - center).distance) /
            list.length;
      }

      expect(gathered.every((p) => p.clusterSize == 3), isTrue);
      expect(avgDist(gathered), lessThan(avgDist(mid)));
      expect(avgDist(mid), lessThan(avgDist(spread)));
    });

    test('动效关闭时直接返回原坐标不聚散变形', () {
      const pts = [Offset(100, 100), Offset(112, 105)];
      final res = computeZoomClusterPositions(pts, zoom: 1.0, motionOn: false);
      expect(res[0].position, pts[0]);
      expect(res[1].position, pts[1]);
      expect(res[0].scale, 1.0);
    });

    test('次级地名标签随缩放进度平滑淡入，主标签常驻', () {
      expect(mapLabelOpacity(0, 1.0), 1.0);
      expect(mapLabelOpacity(1, 1.0), 0.0);
      expect(mapLabelOpacity(1, 3.5), 1.0);
      expect(mapLabelOpacity(1, 1.0, motionOn: false), 1.0);
    });
  });
}
