import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/album/album_data.dart';
import 'package:love_space/features/album/album_controller.dart';
import 'package:love_space/features/album/album_rendering.dart';
import 'package:love_space/features/timeline/post_media.dart';

class _Album extends AlbumController {
  @override
  AlbumState build() => const AlbumState();

  void publish(AlbumState next) => state = next;
}

void main() {
  test('390dp 屏按内边距、列数和间距计算解码宽度，保留上下限', () {
    expect(albumDecodeWidth(390, 3, 3), 358);
    expect(albumDecodeWidth(390, 3, 4), 268);
    expect(albumDecodeWidth(320, 1, 4), 180);
    expect(albumDecodeWidth(1024, 3, 3), 540);
  });

  test('同一月份同一时间保留输入顺序，缺少拍摄时间仍排在最后', () {
    const photos = [
      PhotoItem(id: 'z', created: 1700000000, takenAt: 1650000000),
      PhotoItem(id: 'missing', created: 1800000000),
      PhotoItem(id: 'a', created: 1700000000, takenAt: 1650000000),
    ];
    final groups = groupPhotosByMonth(photos, sort: AlbumSort.taken);
    expect(groups.first.photos.map((p) => p.id), ['z', 'a']);
    expect(groups.last.photos.single.id, 'missing');
  });

  test('5000 张照片切换密度和加载状态 100 次复用索引及分月结果', () {
    final container = ProviderContainer(overrides: [
      albumControllerProvider.overrideWith(_Album.new),
    ]);
    addTearDown(container.dispose);
    final album = container.read(albumControllerProvider.notifier) as _Album;
    final photos = List.generate(5000, (i) => PhotoItem(
      id: 'p$i', created: 1700000000.0 + i, takenAt: 1650000000.0 + i,
    ));
    const video = PhotoItem(id: 'v', mime: 'video/mp4');
    final initial = AlbumState(photos: photos, items: [video, ...photos]);
    album.publish(initial);
    final indices = container.listen(albumPhotoIndexProvider, (_, _) {});
    final months = container.listen(albumMonthsProvider, (_, _) {});
    final first = indices.read();
    final groups = months.read();
    expect(first[photos.last], 4999);
    expect(first.containsKey(video), isFalse);
    expect(groups.expand((g) => g.photos).length, 5001);
    for (var i = 0; i < 100; i++) {
      album.publish(initial.copyWith(gridColumns: i.isEven ? 4 : 3,
          loadingMore: i.isOdd));
      expect(indices.read(), same(first));
      expect(months.read(), same(groups));
    }
    album.publish(initial.copyWith(view: AlbumView.byTime));
    expect(indices.read(), same(first));
    expect(months.read().first.key, isNot(groups.first.key));
    final remaining = photos.sublist(1);
    album.publish(AlbumState(photos: remaining, items: remaining));
    expect(indices.read()[photos[1]], 0);
    expect(indices.read().containsKey(photos.first), isFalse);
    expect(months.read().expand((g) => g.photos).length, 4999);
    album.publish(const AlbumState(selectedAlbum: 'new'));
    expect(indices.read(), isEmpty);
    expect(months.read(), isEmpty);
  });

  test('时光互动复用附件分类，替换媒体和离开视口后不保留旧结果', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final media = <Map<String, dynamic>>[
      {'id': 'a', 'mime': 'IMAGE/JPEG'},
      {'id': 'b', 'mime': 'video/mp4'},
      {'id': 'c', 'mime': 'audio/aac'},
      {'id': 'd', 'mime': 'image/png'},
      {'id': 'e', 'mime': 'other'},
    ];
    final provider = postMediaProvider(media);
    final sub = container.listen(provider, (_, _) {});
    final result = sub.read();
    expect(result.images.map((m) => m.id), ['a', 'd']);
    expect(result.videos.single.id, 'b');
    expect(result.voices.single.id, 'c');
    for (var i = 0; i < 100; i++) {
      expect(container.read(postMediaProvider(media)).images, same(result.images));
    }
    expect(container.read(postMediaProvider(media.sublist(1))).images.single.id, 'd');
    sub.close();
    await container.pump();
    expect(container.exists(provider), isFalse);
  });

  testWidgets('快速翻页只预热最终页两侧，首尾不越界，退出取消排队', (tester) async {
    final queue = AlbumPreloadQueue();
    final loads = <int>[];
    for (var i = 0; i < 20; i++) {
      queue.schedule(i, 30, loads.add);
      await tester.pump(const Duration(milliseconds: 30));
    }
    expect(loads, isEmpty);
    await tester.pump(const Duration(milliseconds: 130));
    expect(loads, [18, 20]);
    loads.clear();
    queue.schedule(0, 3, loads.add);
    await tester.pump(const Duration(milliseconds: 160));
    queue.schedule(2, 3, loads.add);
    await tester.pump(const Duration(milliseconds: 160));
    expect(loads, [1, 1]);
    loads.clear();
    queue.schedule(1, 3, loads.add);
    queue.cancel();
    await tester.pump(const Duration(seconds: 1));
    expect(loads, isEmpty);
  });
}
