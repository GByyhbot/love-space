/// 一起看放映室：竖屏上放映区、下聊天区，事件触发式同步 + 邀请卡发送 + 全屏切换。
library;

import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:video_player/video_player.dart';

import '../../core/chat/chat_models.dart';
import '../../core/chat/chat_state.dart';
import '../../core/sse/sse_client.dart';
import '../../core/ui/glass_button.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/liquid_glass_menu.dart';
import '../../core/watch/watch_api.dart';
import '../../core/watch/watch_controller.dart';
import '../auth/auth_state.dart';
import '../chat/chat_toast.dart';

class WatchRoomPage extends ConsumerStatefulWidget {
  const WatchRoomPage({super.key});

  @override
  ConsumerState<WatchRoomPage> createState() => _WatchRoomPageState();
}

class _WatchRoomPageState extends ConsumerState<WatchRoomPage> {
  final _chatInput = TextEditingController();
  final _chatScroll = ScrollController();
  bool _showOverlay = true;
  bool _sendingInvite = false;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    Future.microtask(() async {
      if (!mounted) return;
      await ref.read(watchControllerProvider.notifier).syncFromServer(initial: true);
      if (!mounted) return;
      final meId = ref.read(authProvider.notifier).me?.user.id ?? '';
      if (meId.isNotEmpty) {
        await ref.read(chatControllerProvider.notifier).bootstrap(meId);
      }
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _chatInput.dispose();
    _chatScroll.dispose();
    super.dispose();
  }

  void _toast(String text, {ChatToastTone tone = ChatToastTone.info}) {
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(text, tone: tone);
  }

  void _toggleOverlay() {
    setState(() => _showOverlay = !_showOverlay);
    _hideTimer?.cancel();
    if (_showOverlay) {
      _hideTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _showOverlay = false);
      });
    }
  }

  Future<void> _sendInvite() async {
    if (_sendingInvite) return;
    setState(() => _sendingInvite = true);
    try {
      final st = ref.read(watchControllerProvider);
      await ref.read(watchApiProvider).sendWatchInvite(
            title: st.remote.hasRemoteSource ? st.displayTitle : '',
            sourceLabel: st.remote.sourceType == 'hpp'
                ? '在线插件'
                : (st.remote.sourceType == 'capy' ? 'Happy Capy' : '空间视频'),
          );
      _toast('已发送一起看邀请到聊天', tone: ChatToastTone.success);
    } catch (e) {
      _toast(e.toString(), tone: ChatToastTone.error);
    } finally {
      if (mounted) setState(() => _sendingInvite = false);
    }
  }

  Future<void> _sendChat() async {
    final txt = _chatInput.text.trim();
    if (txt.isEmpty) return;
    _chatInput.clear();
    try {
      await ref.read(chatControllerProvider.notifier).send(txt);
      _scrollToBottom();
    } catch (e) {
      _toast(e.toString(), tone: ChatToastTone.error);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScroll.hasClients) return;
      _chatScroll.animateTo(
        _chatScroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  String _fmtDur(Duration d) {
    final s = d.inSeconds.clamp(0, 86400);
    final m = s ~/ 60;
    final rem = s % 60;
    return '${m.toString().padLeft(2, '0')}:${rem.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final ws = ref.watch(watchControllerProvider);
    final chatState = ref.watch(chatControllerProvider);
    final myId = ref.watch(authProvider.notifier).me?.user.id ?? '';
    final theme = Theme.of(context);

    ref.listen(sseEventsProvider, (_, next) {
      final ev = next.value;
      if (ev == null) return;
      if (ev.watch) {
        ref.read(watchControllerProvider.notifier).syncFromServer();
      }
      if (ev.chat || ev.refresh) {
        ref.read(chatControllerProvider.notifier).reconcile();
      }
    });

    final mediaSize = MediaQuery.sizeOf(context);
    final vc = ws.controller;
    final ratio = (vc != null && vc.value.isInitialized && vc.value.aspectRatio > 0.2)
        ? vc.value.aspectRatio
        : 16 / 9;
    final baseStageHeight = math.min(mediaSize.width / ratio, mediaSize.height * 0.40);

    return GlassPageScaffold(
      titleWidget: Builder(
        builder: (barCtx) {
          final inheritedInk = DefaultTextStyle.of(barCtx).style.color;
          final subInk = inheritedInk?.withValues(alpha: 0.72) ?? theme.colorScheme.outline;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('一起看',
                  style: theme.textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.2)),
              Text(
                ws.remote.hasRemoteSource || ws.isLocal
                    ? '${(vc?.value.isPlaying ?? ws.remote.playing) ? "一起看着" : "暂停中"} · ${ws.displayTitle}'
                    : '边看边聊 · 选一部一起看',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: subInk),
              ),
            ],
          );
        },
      ),
      actions: [
        WebTopIconButton(
          tooltip: '邀请TA一起看',
          icon: Icons.send_to_mobile_rounded,
          onPressed: _sendingInvite ? null : _sendInvite,
        ),
        const SizedBox(width: ChromeMetrics.topBtnGap),
        WebTopIconButton(
          tooltip: '选片源',
          icon: Icons.video_library_rounded,
          onPressed: () => context.push('/watch/browse'),
        ),
        const SizedBox(width: ChromeMetrics.topBtnGap),
        WebTopIconButton(
          tooltip: '插件管理',
          icon: Icons.extension_rounded,
          onPressed: () => context.push('/watch/plugins'),
        ),
      ],
      body: LayoutBuilder(
        builder: (bodyCtx, bodyConstraints) {
          final topIns = glassPageTopInset(bodyCtx);
          final availH = math.max(0.0, bodyConstraints.maxHeight - topIns);
          final keyboardOpen = MediaQuery.viewInsetsOf(bodyCtx).bottom > 0;
          final stageHeight = keyboardOpen
              ? math.min(baseStageHeight, math.max(110.0, availH * 0.34))
              : math.min(baseStageHeight, math.max(120.0, availH * 0.50));
          return Column(
            children: [
              // ── 上半放映区 ────────────────────────────────────────────
              Padding(
                padding: EdgeInsets.only(top: topIns),
                child: Container(
                  width: double.infinity,
                  height: stageHeight,
                  color: Colors.black,
                  child: _buildStage(bodyCtx, ws, vc),
                ),
              ),
            // ── 中间状态与控制带 ──────────────────────────────────────
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
              child: LiquidGlassCard(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Icon(
                      ws.isLocal ? Icons.smartphone_rounded : Icons.sync_rounded,
                      size: 16,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        ws.remote.hasRemoteSource || ws.isLocal
                            ? ws.displayTitle
                            : '还没有片源，点右上角或下方选片',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500),
                      ),
                    ),
                    if (ws.hasPrevEpisode)
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: '上一集',
                        icon: const Icon(Icons.skip_previous_rounded, size: 20),
                        onPressed: () =>
                            ref.read(watchControllerProvider.notifier).stepEpisode(-1),
                      ),
                    if (ws.hasNextEpisode)
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: '下一集',
                        icon: const Icon(Icons.skip_next_rounded, size: 20),
                        onPressed: () =>
                            ref.read(watchControllerProvider.notifier).stepEpisode(1),
                      ),
                    if (ws.remote.hasRemoteSource)
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () =>
                            ref.read(watchControllerProvider.notifier).alignWithPartner(),
                        child: const Text('对齐进度', style: TextStyle(fontSize: 12)),
                      ),
                  ],
                ),
              ),
            ),
            // ── 下半实时聊天区 ────────────────────────────────────────
            Expanded(
              child: _buildChatList(context, chatState.rows, myId),
            ),
            // ── 底部边看边说输入框 ────────────────────────────────────
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                child: LiquidGlassCard(
                  padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _chatInput,
                          minLines: 1,
                          maxLines: 3,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _sendChat(),
                          decoration: const InputDecoration(
                            hintText: '边看边说…',
                            border: InputBorder.none,
                            isDense: true,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '发送消息',
                        icon: Icon(Icons.send_rounded, color: theme.colorScheme.primary),
                        onPressed: _sendChat,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
        },
      ),
    );
  }

  Widget _buildStage(BuildContext context, WatchRoomState ws, VideoPlayerController? vc) {
    if (ws.loading) {
      return const Center(child: CircularProgressIndicator(color: Colors.white));
    }
    if (ws.error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded, color: Colors.white70, size: 32),
              const SizedBox(height: 8),
              Text(ws.error!, textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13)),
              const SizedBox(height: 10),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GlassButton(
                    label: '重新加载',
                    forceDark: true,
                    onPressed: () =>
                        ref.read(watchControllerProvider.notifier).retryPlayback(),
                  ),
                  const SizedBox(width: 8),
                  GlassButton(
                    label: '换个片源',
                    variant: GlassButtonVariant.primary,
                    onPressed: () => context.push('/watch/browse'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    if (vc == null || !vc.value.isInitialized) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.live_tv_rounded, color: Colors.white54, size: 42),
            const SizedBox(height: 8),
            const Text('还没有片源，选一部一起看吧',
                style: TextStyle(color: Colors.white70, fontSize: 13)),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                GlassButton(
                  label: '在线片源 / 相册',
                  variant: GlassButtonVariant.primary,
                  onPressed: () => context.push('/watch/browse'),
                ),
                GlassButton(
                  label: '插件管理',
                  forceDark: true,
                  onPressed: () => context.push('/watch/plugins'),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: vc,
      builder: (context, val, _) {
        final durMs = math.max(1, val.duration.inMilliseconds);
        final posMs = val.position.inMilliseconds.clamp(0, durMs).toDouble();
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _toggleOverlay,
          child: Stack(
            alignment: Alignment.center,
            children: [
              AspectRatio(
                aspectRatio: val.aspectRatio > 0.2 ? val.aspectRatio : 16 / 9,
                child: VideoPlayer(vc),
              ),
              if (ws.waitingJoin)
                Container(
                  color: Colors.black54,
                  alignment: Alignment.center,
                  child: GlassButton(
                    icon: Icons.play_arrow_rounded,
                    label: '点一下继续播放',
                    variant: GlassButtonVariant.primary,
                    onPressed: () =>
                        ref.read(watchControllerProvider.notifier).joinPlayback(),
                  ),
                ),
              if (_showOverlay && !ws.waitingJoin)
                Positioned.fill(
                  child: Container(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.black45, Colors.transparent, Colors.black54],
                      ),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // 顶栏：倍速 + 换线
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              if (ws.servers.length > 1)
                                LiquidGlassPopupMenuButton<String>(
                                  tooltip: '切换线路',
                                  forceDark: true,
                                  onSelected: (sid) => ref
                                      .read(watchControllerProvider.notifier)
                                      .switchServer(sid),
                                  itemBuilder: (_) => [
                                    for (final s in ws.servers)
                                      LiquidGlassMenuItem(
                                        value: s.id,
                                        label: s.label,
                                        icon: Icons.dns_outlined,
                                      ),
                                  ],
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: Colors.black45,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: const Text('换线',
                                        style: TextStyle(color: Colors.white, fontSize: 12)),
                                  ),
                                ),
                              const SizedBox(width: 6),
                              LiquidGlassPopupMenuButton<double>(
                                tooltip: '播放倍速',
                                initialValue: ws.playbackRate,
                                forceDark: true,
                                onSelected: (r) => ref
                                    .read(watchControllerProvider.notifier)
                                    .setPlaybackRate(r),
                                itemBuilder: (_) => const [
                                  LiquidGlassMenuItem(value: 1.0, label: '1.0x', icon: Icons.speed_rounded),
                                  LiquidGlassMenuItem(value: 1.25, label: '1.25x', icon: Icons.speed_rounded),
                                  LiquidGlassMenuItem(value: 1.5, label: '1.5x', icon: Icons.speed_rounded),
                                  LiquidGlassMenuItem(value: 2.0, label: '2.0x', icon: Icons.speed_rounded),
                                ],
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: Colors.black45,
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Text('${ws.playbackRate}x',
                                      style: const TextStyle(color: Colors.white, fontSize: 12)),
                                ),
                              ),
                            ],
                          ),
                        ),
                        // 中央播放/暂停
                        IconButton(
                          iconSize: 48,
                          color: Colors.white,
                          icon: Icon(val.isPlaying
                              ? Icons.pause_circle_filled_rounded
                              : Icons.play_circle_filled_rounded),
                          onPressed: () =>
                              ref.read(watchControllerProvider.notifier).togglePlayPause(),
                        ),
                        // 底栏进度条 + 全屏（直接用 Slider 自身颜色属性）
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Row(
                            children: [
                              Text(_fmtDur(val.position),
                                  style: const TextStyle(color: Colors.white, fontSize: 11)),
                              Expanded(
                                child: Slider(
                                  activeColor: Colors.white,
                                  inactiveColor: Colors.white30,
                                  thumbColor: Colors.white,
                                  value: posMs,
                                  max: durMs.toDouble(),
                                  onChanged: (v) => ref
                                      .read(watchControllerProvider.notifier)
                                      .seekTo(v / 1000.0),
                                ),
                              ),
                              Text(_fmtDur(val.duration),
                                  style: const TextStyle(color: Colors.white, fontSize: 11)),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                color: Colors.white,
                                tooltip: '全屏播放',
                                icon: const Icon(Icons.fullscreen_rounded),
                                onPressed: () => Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) => const _FullscreenWatchPage(),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildChatList(BuildContext context, List<ChatRow> rows, String myId) {
    final theme = Theme.of(context);
    final items = rows.length > 60 ? rows.sublist(rows.length - 60) : rows;
    if (items.isEmpty) {
      return Center(
        child: Text('发句话，边看边聊～',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
      );
    }
    return ListView.builder(
      controller: _chatScroll,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      itemCount: items.length,
      itemBuilder: (context, i) {
        final row = items[i];
        String text;
        bool mine = false;
        if (row is ChatPendingRow) {
          mine = true;
          text = row.content.isNotEmpty ? row.content : '[发送中]';
        } else if (row is ChatRecordRow) {
          final r = row.record;
          mine = r.author == myId;
          final vis = chatVisualOf(r);
          if (r.body.recalled) {
            text = '撤回了一条消息';
          } else if (vis.watchInvite != null) {
            text = '📺 发起一起看${vis.watchInvite!.title.isNotEmpty ? "《${vis.watchInvite!.title}》" : ""}';
          } else if (vis.song != null) {
            text = '🎵 ${vis.song!.title}';
          } else if (vis.location != null) {
            text = '📍 分享了位置';
          } else if (vis.sticker != null) {
            text = '[表情]';
          } else if (vis.textLines.isNotEmpty) {
            text = vis.textLines.join(' ');
          } else if (vis.imageMids.isNotEmpty) {
            text = '[图片]';
          } else if (vis.videoMids.isNotEmpty) {
            text = '[视频]';
          } else if (vis.voiceMids.isNotEmpty) {
            text = '[语音]';
          } else {
            text = '[消息]';
          }
        } else {
          return const SizedBox.shrink();
        }
        return Align(
          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 3),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
            decoration: BoxDecoration(
              color: mine
                  ? theme.colorScheme.primaryContainer
                  : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(
              text,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: mine ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.onSurface,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _FullscreenWatchPage extends ConsumerStatefulWidget {
  const _FullscreenWatchPage();

  @override
  ConsumerState<_FullscreenWatchPage> createState() => _FullscreenWatchPageState();
}

class _FullscreenWatchPageState extends ConsumerState<_FullscreenWatchPage> {
  bool _overlay = true;

  @override
  void initState() {
    super.initState();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void dispose() {
    SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ws = ref.watch(watchControllerProvider);
    final vc = ws.controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _overlay = !_overlay),
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (vc != null && vc.value.isInitialized)
              Center(
                child: AspectRatio(
                  aspectRatio: vc.value.aspectRatio > 0.2 ? vc.value.aspectRatio : 16 / 9,
                  child: VideoPlayer(vc),
                ),
              ),
            if (_overlay && vc != null && vc.value.isInitialized)
              ValueListenableBuilder<VideoPlayerValue>(
                valueListenable: vc,
                builder: (context, val, _) {
                  final durMs = math.max(1, val.duration.inMilliseconds);
                  final posMs = val.position.inMilliseconds.clamp(0, durMs).toDouble();
                  return SafeArea(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            IconButton(
                              color: Colors.white,
                              icon: const Icon(Icons.arrow_back_rounded),
                              onPressed: () => Navigator.of(context).pop(),
                            ),
                            Expanded(
                              child: Text(
                                ws.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white, fontSize: 15),
                              ),
                            ),
                          ],
                        ),
                        Row(
                          children: [
                            IconButton(
                              color: Colors.white,
                              icon: Icon(val.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded),
                              onPressed: () => ref
                                  .read(watchControllerProvider.notifier)
                                  .togglePlayPause(),
                            ),
                            Expanded(
                              child: Slider(
                                activeColor: Colors.white,
                                inactiveColor: Colors.white30,
                                thumbColor: Colors.white,
                                value: posMs,
                                max: durMs.toDouble(),
                                onChanged: (v) => ref
                                    .read(watchControllerProvider.notifier)
                                    .seekTo(v / 1000.0),
                              ),
                            ),
                            IconButton(
                              color: Colors.white,
                              icon: const Icon(Icons.fullscreen_exit_rounded),
                              onPressed: () => Navigator.of(context).pop(),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
