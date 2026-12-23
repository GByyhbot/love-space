import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/album/album_lock_service.dart';
import 'album_controller.dart';

/// 二级页面持有独立的媒体快照，不能仅依赖底层网格清空。
class AlbumPrivacyGate extends ConsumerWidget {
  const AlbumPrivacyGate({super.key, required this.albumId, required this.child});

  final String albumId;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (albumId.isEmpty) return child;
    final mode = ref.watch(albumControllerProvider.select(
      (state) => state.albums.where((album) => album.id == albumId).firstOrNull?.lockMode,
    ));
    if (mode != null && ref.watch(albumLockProvider).isUnlocked(mode)) return child;
    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: Center(
        child: TextButton.icon(
          icon: const Icon(Icons.lock_outline),
          label: const Text('相册已锁定，点击返回'),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
      ),
    );
  }
}
