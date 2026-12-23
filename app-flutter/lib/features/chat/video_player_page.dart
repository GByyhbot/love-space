/// 全屏视频播放页（段二）：/media/{mid}?preview=true（H.264 preview.mp4，
/// httpHeaders 带 Cookie）。极简控制：点画面播放/暂停 + 底部进度条，返回即释放。
library;

import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/chat/chat_media.dart';

class VideoPlayerPage extends ConsumerStatefulWidget {
  const VideoPlayerPage({
    super.key,
    this.mid = '',
    this.localPath,
    this.canDelete,
    this.onDelete,
  });
  final String mid;
  final String? localPath;

  /// 可选异步权限检测（如相册直传视频需校验 album_only && 作者本人）。
  final Future<bool> Function()? canDelete;

  /// 可选删除回调：返回 true 表示已删除并自动退出播放页。
  final Future<bool> Function()? onDelete;

  @override
  ConsumerState<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends ConsumerState<VideoPlayerPage> {
  VideoPlayerController? _controller;
  String? _error;
  bool _allowDelete = false;

  @override
  void initState() {
    super.initState();
    _allowDelete = widget.onDelete != null && widget.canDelete == null;
    if (widget.onDelete != null && widget.canDelete != null) {
      Future.microtask(() async {
        try {
          final ok = await widget.canDelete!.call();
          if (mounted && ok) setState(() => _allowDelete = true);
        } catch (_) {}
      });
    }
    _setup();
  }

  Future<void> _setup() async {
    VideoPlayerController? created;
    try {
      final local = widget.localPath?.trim() ?? '';
      if (local.isNotEmpty) {
        created = VideoPlayerController.file(File(local));
      } else {
        final base = await ref.read(chatBaseProvider.future);
        if (!mounted) return;
        final headers = await ref.read(mediaCookieHeadersProvider.future);
        if (!mounted) return;
        created = VideoPlayerController.networkUrl(
          Uri.parse(mediaUrl(base, widget.mid)),
          httpHeaders: headers,
        );
      }
      _controller = created;
      await created.initialize().timeout(const Duration(seconds: 25));
      if (!mounted) {
        if (identical(_controller, created)) {
          _controller = null;
          await created.dispose();
        }
        return;
      }
      await created.play();
      if (mounted) setState(() {});
    } catch (e) {
      if (created != null && identical(_controller, created)) {
        _controller = null;
        try {
          await created.dispose();
        } catch (_) {}
      }
      if (mounted) setState(() => _error = '视频加载失败，稍后再试');
    }
  }

  @override
  void dispose() {
    final c = _controller;
    _controller = null;
    c?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    return GlassPageScaffold(
      title: '视频播放',
      forceDark: true,
      scrimColor: Colors.black,
      backgroundColor: Colors.black,
      wrapBackground: false,
      leading: const WebBackButton(forceDark: true),
      actions: [
        if (_allowDelete && widget.onDelete != null)
          WebTopIconButton(
            key: const Key('video-player-delete'),
            tooltip: '删除视频',
            icon: Icons.delete_outline_rounded,
            forceDark: true,
            onPressed: () async {
              final wasPlaying = _controller?.value.isPlaying ?? false;
              if (wasPlaying) {
                await _controller?.pause();
              }
              final deleted = await widget.onDelete!.call();
              if (!context.mounted) return;
              if (deleted) {
                Navigator.of(context).pop();
              } else if (wasPlaying) {
                await _controller?.play();
              }
            },
          ),
      ],
      body: _error != null
          ? Center(
              child: Text(_error!, style: const TextStyle(color: Colors.white70)),
            )
          : c == null || !c.value.isInitialized
              ? const Center(
                  child: CircularProgressIndicator(color: Colors.white70),
                )
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () async {
                        if (c.value.isPlaying) {
                          await c.pause();
                        } else {
                          await c.play();
                        }
                        if (mounted) setState(() {});
                      },
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.contain,
                          child: SizedBox(
                            width: c.value.size.width > 0 ? c.value.size.width : 16,
                            height: c.value.size.height > 0 ? c.value.size.height : 9,
                            child: VideoPlayer(c),
                          ),
                        ),
                      ),
                    ),
                    if (!c.value.isPlaying)
                      IgnorePointer(
                        child: Center(
                          child: Container(
                            width: 64,
                            height: 64,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.black.withValues(alpha: 0.48),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.4),
                              ),
                            ),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              size: 38,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                          child: VideoProgressIndicator(
                            c,
                            allowScrubbing: true,
                            colors: const VideoProgressColors(
                              playedColor: Color(0xFFE56B8C),
                              bufferedColor: Color(0x55FFFFFF),
                              backgroundColor: Color(0x33FFFFFF),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}
