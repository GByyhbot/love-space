/// 212 缩放聚散（Map Cluster）纯数学与作用域：
/// - 头像/标记位置按「聚类中心 + (原坐标 - 聚类中心) × 缩放展开系数」统一计算，
///   不单独给每个点写独立位移动画；
/// - 展开系数沿 `mix(0.55, 1.55, zoomProgress)` 随缩放连续变化（ui-motion #212），
///   放大散开、缩小聚拢无跳变；
/// - 标记尺寸随缩放略微收敛（1.10 → 0.88），次级地名标签随缩放进度淡入淡出。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 缩放进度归一（0 = 最小缩放聚拢，1 = 最大缩放完全散开）。
double mapZoomProgress(
  double zoom, {
  double minZoom = 1.0,
  double maxZoom = 3.5,
}) {
  if (maxZoom <= minZoom) return 1.0;
  return ((zoom - minZoom) / (maxZoom - minZoom)).clamp(0.0, 1.0);
}

/// 位置展开系数（ui-motion #212：mix(0.55, 1.55, progress) 经先快后缓曲线驱动，
/// 且在单点与聚簇边界内夹取，保证放大散开、缩小聚拢连续无跳变）。
double mapClusterSpreadFactor(
  double zoom, {
  double minZoom = 1.0,
  double maxZoom = 3.5,
}) {
  final p = Curves.easeOutCubic.transform(
    mapZoomProgress(zoom, minZoom: minZoom, maxZoom: maxZoom),
  );
  return 0.55 + (1.55 - 0.55) * p;
}

/// 标记缩放比例：缩小时叠放略大压层次（1.10），放大散开后略缩（0.88）呈完整圆。
double mapClusterPinScale(
  double zoom, {
  double minZoom = 1.0,
  double maxZoom = 3.5,
}) {
  final p = mapZoomProgress(zoom, minZoom: minZoom, maxZoom: maxZoom);
  return 1.10 - 0.22 * p;
}

/// 地名/停留标签透明度：主标签（rank 0）常驻，其余次级标签随缩放进度平滑淡入。
double mapLabelOpacity(
  int rank,
  double zoom, {
  double minZoom = 1.0,
  double maxZoom = 3.5,
  bool motionOn = true,
}) {
  if (!motionOn || rank <= 0) return 1.0;
  final p = mapZoomProgress(zoom, minZoom: minZoom, maxZoom: maxZoom);
  final start = (0.18 + (rank - 1) * 0.14).clamp(0.18, 0.65);
  return ((p - start) / 0.32).clamp(0.0, 1.0);
}

class MapClusterPoint {
  const MapClusterPoint({
    required this.index,
    required this.position,
    required this.clusterSize,
    required this.rankInCluster,
    required this.scale,
  });

  final int index;
  final Offset position;
  final int clusterSize;
  final int rankInCluster;
  final double scale;
}

/// 按缩放级别统一计算一组屏幕坐标点的聚散位置：
/// 1. 在基准半径 [clusterRadiusPx] 内形成稳定空间聚簇（不改数据层）；
/// 2. 簇内每个点围绕簇中心按 [mapClusterSpreadFactor] 统一缩放偏移；
///    - 缩放小（spread < 1）：各点向簇中心平滑聚拢叠放，前排略大压层次；
///    - 缩放大（spread >= 1）：各点沿原方向平滑散开成完整独立点，且不超过真实位置过多。
List<MapClusterPoint> computeZoomClusterPositions(
  List<Offset> rawPositions, {
  required double zoom,
  double minZoom = 1.0,
  double maxZoom = 3.5,
  double clusterRadiusPx = 44.0,
  bool motionOn = true,
}) {
  if (rawPositions.isEmpty) return const <MapClusterPoint>[];
  if (!motionOn) {
    return [
      for (var i = 0; i < rawPositions.length; i++)
        MapClusterPoint(
          index: i,
          position: rawPositions[i],
          clusterSize: 1,
          rankInCluster: 0,
          scale: 1.0,
        ),
    ];
  }

  final n = rawPositions.length;
  final visited = List<bool>.filled(n, false);
  final clusters = <List<int>>[];

  for (var i = 0; i < n; i++) {
    if (visited[i]) continue;
    visited[i] = true;
    final group = <int>[i];
    final anchor = rawPositions[i];
    for (var j = i + 1; j < n; j++) {
      if (visited[j]) continue;
      if ((rawPositions[j] - anchor).distance <= clusterRadiusPx) {
        visited[j] = true;
        group.add(j);
      }
    }
    clusters.add(group);
  }

  final spread = mapClusterSpreadFactor(zoom, minZoom: minZoom, maxZoom: maxZoom);
  // 聚散映射：zoomProgress 0→1 时簇内点从 0.25 聚拢态平滑过渡到 1.0 真实位置（高倍轻度外扩防重叠）
  final effectiveSpread = (spread - 0.30).clamp(0.25, 1.15);
  final basePinScale = mapClusterPinScale(zoom, minZoom: minZoom, maxZoom: maxZoom);
  final result = List<MapClusterPoint?>.filled(n, null);

  for (final group in clusters) {
    if (group.length == 1) {
      final idx = group.single;
      result[idx] = MapClusterPoint(
        index: idx,
        position: rawPositions[idx],
        clusterSize: 1,
        rankInCluster: 0,
        scale: basePinScale,
      );
      continue;
    }
    var sumX = 0.0;
    var sumY = 0.0;
    for (final idx in group) {
      sumX += rawPositions[idx].dx;
      sumY += rawPositions[idx].dy;
    }
    final center = Offset(sumX / group.length, sumY / group.length);
    for (var rank = 0; rank < group.length; rank++) {
      final idx = group[rank];
      final delta = rawPositions[idx] - center;
      // 若多点坐标几乎重合，给极小角向展开避免完全死叠
      final baseOffset = delta.distance < 1.0
          ? Offset(
              math.cos(rank * 2 * math.pi / group.length) * 6.0,
              math.sin(rank * 2 * math.pi / group.length) * 6.0,
            )
          : delta;
      final pos = center + baseOffset * effectiveSpread;
      // 聚拢时按层次微调尺寸（前排略大压层次），散开后趋于统一
      final layerFactor = 1.0 - (rank.clamp(0, 3) * 0.05) * (1.0 - mapZoomProgress(zoom, minZoom: minZoom, maxZoom: maxZoom));
      result[idx] = MapClusterPoint(
        index: idx,
        position: pos,
        clusterSize: group.length,
        rankInCluster: rank,
        scale: basePinScale * layerFactor,
      );
    }
  }
  return result.whereType<MapClusterPoint>().toList(growable: false);
}

/// 向下传递当前地图缩放倍率的轻量 InheritedWidget（零接口破坏）。
class MapZoomScaleScope extends InheritedWidget {
  const MapZoomScaleScope({
    super.key,
    required this.scale,
    required super.child,
  });

  final double scale;

  static double of(BuildContext context) {
    return context
            .dependOnInheritedWidgetOfExactType<MapZoomScaleScope>()
            ?.scale ??
        1.0;
  }

  @override
  bool updateShouldNotify(covariant MapZoomScaleScope oldWidget) =>
      (oldWidget.scale - scale).abs() > 0.01;
}
