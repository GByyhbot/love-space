/// 全屏视频播放页（段二）：/media/{mid}?preview=true（H.264 preview.mp4，
/// httpHeaders 带 Cookie）。极简控制：点画面播放/暂停 + 底部进度条，返回即释放。
library;

import '../shell/web_chrome.dart';
import '../../core/ui/apple_ui.dart';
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
    try {
      final VideoPlayerController c;
      final local = widget.localPath?.trim() ?? '';
      if (local.isNotEmpty) {
        c = VideoPlayerController.file(File(local));
      } else {
        final base = await ref.read(chatBaseProvider.future);
        final headers = await ref.read(mediaCookieHeadersProvider.future);
        c = VideoPlayerController.networkUrl(
          Uri.parse(mediaUrl(base, widget.mid)),
          httpHeaders: headers,
        );
      }
      _controller = c;
      await c.initialize();
      if (!mounted) {
        await c.dispose();
        return;
      }
      await c.play();
      setState(() {});
    } catch (e) {
      if (mounted) setState(() => _error = '视频加载失败，稍后再试');
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppleGlassAppBar(
        forceDark: true,
        scrimColor: Colors.black,
        collapsedTitle: '视频播放',
        collapseProgress: 1.0,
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
      ),
      body: Center(
        child: _error != null
            ? Text(_error!, style: const TextStyle(color: Colors.white70))
            : c == null || !c.value.isInitialized
                ? const CircularProgressIndicator(color: Colors.white70)
                : Column(mainAxisSize: MainAxisSize.min, children: [
                    GestureDetector(
                      onTap: () =>
                          setState(() => c.value.isPlaying ? c.pause() : c.play()),
                      child: AspectRatio(
                        aspectRatio: c.value.aspectRatio,
                        child: VideoPlayer(c),
                      ),
                    ),
                    VideoProgressIndicator(c, allowScrubbing: true,
                        colors: const VideoProgressColors(
                            playedColor: Color(0xFFE56B8C))),
                  ]),
      ),
    );
  }
}
