import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/album/album_data.dart';
import 'album_controller.dart';

// 控制器按列表替换发布。加载、长按、封面选择和网格密度都不影响索引。
final albumPhotoIndexProvider = Provider.autoDispose<Map<PhotoItem, int>>((ref) {
  final photos = ref.watch(albumControllerProvider.select((s) => s.photos));
  return Map.unmodifiable({
    for (var i = 0; i < photos.length; i++) photos[i]: i,
  });
});

final albumMonthsProvider = Provider.autoDispose<List<PhotoMonthGroup>>((ref) {
  final (items, sort) = ref.watch(
    albumControllerProvider.select((s) => (s.items, s.sort)),
  );
  return groupPhotosByMonth(items, sort: sort);
});

int albumDecodeWidth(double width, double dpr, int columns) {
  final cell = albumGridCellSize(width,
      columns: columns, spacing: columns == 4 ? 3 : 4);
  return (cell * dpr).ceil().clamp(180, 540);
}

/// 仅合并尚未启动的邻图预热，不干预当前大图、缩放与原件下载。
class AlbumPreloadQueue {
  Timer? _pending;

  void schedule(int index, int count, void Function(int) load) {
    cancel();
    if (count < 2 || index < 0 || index >= count) return;
    _pending = Timer(const Duration(milliseconds: 160), () {
      _pending = null;
      if (index > 0) load(index - 1);
      if (index + 1 < count) load(index + 1);
    });
  }

  void cancel() {
    _pending?.cancel();
    _pending = null;
  }
}
