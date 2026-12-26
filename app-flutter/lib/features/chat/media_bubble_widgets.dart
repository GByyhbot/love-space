/// 媒体气泡组件（段二 · Step 5 渲染）：
/// · 图片：/media/{mid}?preview=true（cached_network_image，httpHeaders 带 Cookie，
///   缓存键=URL 天然含 mid+preview）；加载失败中性占位绝不崩；
/// · 视频：poster 封面 + 播放角标 → 点击全屏播放（video_player_page）；
/// · 语音：voice chip（时长 + 点击整 chip 播放，对齐 Web voice-chip）；
/// · 贴纸：内置包走公开静态（无需 Cookie），webm 循环视频 / 其余静态图；
///   ListView.builder 惰性构建 = 可视区才解码/播放，滚出屏 item 被 dispose 即停
///   （对齐 Web lazyStickerVideos 的 IO 门控语义）。
library;

import 'dart:async';

import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../together/music_player.dart' show openMusicPlayer;
import '../../core/audio/song_playback.dart' show songPlaybackProvider;
import 'package:video_player/video_player.dart';

import '../../core/chat/chat_media.dart';
import '../../core/chat/chat_models.dart';
import '../../core/chat/local_video_poster.dart'
    show LocalVideoPosterCache, extractAndCacheRemoteVideoPoster;
import '../../core/sse/sse_client.dart' show sseEventsProvider;
import 'chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../../core/chat/map_launcher.dart';
import 'video_player_page.dart';
import 'voice_playback.dart';
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/theme/tokens.dart';

/// 统一的媒体中性占位（加载中 / 失败 / 数据未就绪）
class MediaPlaceholder extends StatelessWidget {
  const MediaPlaceholder(
      {super.key, this.label = '[图片]', this.size = 96, this.height});
  final String label;
  final double size;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: size,
      height: height ?? size,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      alignment: Alignment.center,
      child: Text(label,
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
    );
  }
}

/// 图片媒体（preview 图；支持点按进全屏大图查看器）
class MediaImageView extends ConsumerWidget {
  const MediaImageView({
    super.key,
    required this.mid,
    this.size = 180,
    this.width,
    this.height,
    this.borderRadius,
    this.onTap,
  });
  final String mid;
  final double size;

  /// 时光页媒体网格用：显式宽/高铺满卡片。不传时完全沿用聊天气泡的正方形
  /// size 语义（聊天侧所有调用点零改动）。
  final double? width;
  final double? height;

  /// 2.3.4（推广段一重做）：可选圆角（时光页传 12，style.css:602-604/:1434）；
  /// 不传沿用 AppRadius.sm（聊天侧零变化）。
  final BorderRadius? borderRadius;

  /// 点击图片回调（聊天消息点击进大图查看器）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final w = width ?? size;
    final h = height ?? size;
    final radius =
        borderRadius ?? BorderRadius.circular(AppRadius.sm);
    final base = ref.watch(chatBaseProvider).value;
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    final Widget imageWidget;
    if (base == null || headers == null) {
      final placeholder = MediaPlaceholder(size: w, height: h);
      imageWidget = borderRadius == null
          ? placeholder
          : ClipRRect(borderRadius: radius, child: placeholder);
    } else {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final cacheW = w.isFinite ? (w * dpr).round().clamp(120, 1440) : null;
      imageWidget = ClipRRect(
        borderRadius: radius,
        child: CachedNetworkImage(
          imageUrl: mediaUrl(base, mid),
          httpHeaders: headers,
          width: w,
          height: h,
          memCacheWidth: cacheW,
          fit: BoxFit.cover,
          placeholder: (_, _) => MediaPlaceholder(size: w, height: h),
          errorWidget: (_, _, _) => MediaPlaceholder(size: w, height: h),
        ),
      );
    }
    if (onTap == null) return imageWidget;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: imageWidget,
    );
  }
}

/// 视频卡片：poster 封面 + 播放角标（对齐 Web media-video：poster + play-badge），
/// 点击进全屏播放页。
///
/// 新上传视频由服务端 worker 异步转码并抽取 `<mid>.preview.jpg`，刚发布时
/// `?poster=true` 可能短暂返回 404；本组件在收到 404 时：
/// 1) 监听 SSE `other`/`refresh`（worker 转码完成会 `bump_shared`）立即驱逐失败缓存并重拉；
/// 2) 真机环境下按指数退避（3s/6s/10s/15s/25s）自动重试，避免永久卡在占位态；
/// 3) 加载中/无封面时使用深色视频卡片底，不再在播放按钮背后露出「[视频]」文字。
class VideoCardView extends ConsumerStatefulWidget {
  const VideoCardView({
    super.key,
    required this.mid,
    this.size = 200,
    this.retryDelays,
  });

  final String mid;
  final double size;

  /// 测试可注入短退避序列；生产默认 `[3s, 6s, 10s, 15s, 25s]`。
  final List<Duration>? retryDelays;

  @override
  ConsumerState<VideoCardView> createState() => _VideoCardViewState();
}

class _VideoCardViewState extends ConsumerState<VideoCardView> {
  static const List<Duration> _defaultRetryDelays = <Duration>[
    Duration(seconds: 3),
    Duration(seconds: 6),
    Duration(seconds: 10),
    Duration(seconds: 15),
    Duration(seconds: 25),
  ];

  int _attempt = 0;
  bool _posterFailed = false;
  Timer? _retryTimer;

  List<Duration> get _delays => widget.retryDelays ?? _defaultRetryDelays;

  bool get _autoRetryEnabled {
    if (widget.retryDelays != null) return true;
    // 常规 widget 测试树不做后台长定时器，避免未释放 FakeTimer 报错。
    return !WidgetsBinding.instance.runtimeType.toString().contains('Test');
  }

  @override
  void didUpdateWidget(covariant VideoCardView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mid != widget.mid) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _attempt = 0;
      _posterFailed = false;
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  void _triggerRetry(String url) {
    if (!mounted) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    // 驱逐失败的磁盘/内存缓存，确保下一次真正重新请求服务端 poster。
    final prevKey = '$url#$_attempt';
    unawaited(CachedNetworkImage.evictFromCache(url, cacheKey: prevKey));
    setState(() {
      _posterFailed = false;
      _attempt++;
    });
  }

  void _scheduleRetryIfNeeded(String url) {
    _posterFailed = true;
    if (!_autoRetryEnabled || _retryTimer != null) return;
    if (_attempt >= _delays.length) return;
    _retryTimer = Timer(_delays[_attempt], () => _triggerRetry(url));
  }

  Widget _posterFallback() {
    final localBytes = LocalVideoPosterCache.get(widget.mid);
    if (localBytes != null) {
      return Image.memory(
        localBytes,
        width: widget.size,
        height: widget.size,
        fit: BoxFit.cover,
        gaplessPlayback: true,
      );
    }
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[Color(0xFF28282D), Color(0xFF151518)],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final base = ref.watch(chatBaseProvider).value;
    final headers = ref.watch(mediaCookieHeadersProvider).value;

    // 服务端转码完成触发 bump_shared → SSE other/refresh：若封面此前 404，立刻重拉。
    ref.listen(sseEventsProvider, (prev, next) {
      final ev = next.value;
      if (_posterFailed &&
          base != null &&
          (ev?.other == true || ev?.refresh == true)) {
        _triggerRetry(mediaUrl(base, widget.mid, preview: false, poster: true));
      }
    });

    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cacheW =
        widget.size.isFinite ? (widget.size * dpr).round().clamp(120, 1080) : null;
    final posterUrl = base == null
        ? null
        : mediaUrl(base, widget.mid, preview: false, poster: true);
    if (posterUrl == null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: ValueListenableBuilder<int>(
          valueListenable: LocalVideoPosterCache.revision,
          builder: (_, _, _) => _posterFallback(),
        ),
      );
    }

    return InkWell(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => VideoPlayerPage(mid: widget.mid))),
      child: Stack(children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: ValueListenableBuilder<int>(
            valueListenable: LocalVideoPosterCache.revision,
            builder: (_, _, _) {
              if (LocalVideoPosterCache.get(widget.mid) != null) {
                return _posterFallback();
              }
              return headers == null
                  ? _posterFallback()
                  : CachedNetworkImage(
                      key: ValueKey('video-poster-${widget.mid}-$_attempt'),
                      imageUrl: posterUrl,
                      cacheKey: '$posterUrl#$_attempt',
                      httpHeaders: headers,
                      width: widget.size,
                      height: widget.size,
                      memCacheWidth: cacheW,
                      fit: BoxFit.cover,
                      placeholder: (_, _) => _posterFallback(),
                      errorWidget: (_, _, _) {
                        _scheduleRetryIfNeeded(posterUrl);
                        if (_autoRetryEnabled) {
                          unawaited(extractAndCacheRemoteVideoPoster(
                            mid: widget.mid,
                            videoUrl: mediaUrl(base!, widget.mid, preview: true),
                            headers: headers,
                          ));
                        }
                        return _posterFallback();
                      },
                    );
            },
          ),
        ),
        Positioned.fill(
          child: Center(
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: const BoxDecoration(
                  color: Colors.black45, shape: BoxShape.circle),
              child: const Icon(Icons.play_arrow_rounded,
                  color: Colors.white, size: 30),
            ),
          ),
        ),
      ]),
    );
  }
}

/// 语音气泡宽度（纯函数，可单测）：基线 72dp + 每秒 4.5dp，夹 72~200dp。
/// 无时长数据（null）按下限 72。播放中宽度只由秒数决定，不随进度变（不跳动）。
double voiceChipWidth(int? sec) => (72 + (sec ?? 0) * 4.5).clamp(72.0, 200.0);

/// 语音时长文本（Web fmtVoiceTime 同款，纯函数可单测）：
/// `<60s → N″`、`≥60s → M:SS`；无数据显示 `--`。
String voiceDurationText(int? sec) {
  if (sec == null) return '--';
  if (sec < 60) return '$sec″';
  final m = sec ~/ 60;
  final s = (sec % 60).toString().padLeft(2, '0');
  return '$m:$s';
}

/// 语音 chip（皮肤化重构）：**无自带底色/圆角**，内容直接坐进气泡皮肤
/// （SkinBubble）/默认气泡，结构与 Web voice-chip 对齐。
/// 内容 Row：播放/暂停图标(18) + 波形（5 根静态竖条，播放时跳动）+ 时长文本；
/// [mine] 侧 Row 反转（图标在右，Web row-reverse 同款）。
/// 播放态/时长全部从 voicePlaybackProvider 读，不自持 AudioPlayer；
/// 点击 → controller.toggle(mid)（全局互斥由控制器保证）。
class VoiceChipView extends ConsumerStatefulWidget {
  const VoiceChipView({super.key, required this.mid, this.mine = false});
  final String mid;

  /// 我方消息：图标在右（Web row-reverse 同款）
  final bool mine;

  @override
  ConsumerState<VoiceChipView> createState() => _VoiceChipViewState();
}

class _VoiceChipViewState extends ConsumerState<VoiceChipView> {
  bool _prefetchRequested = false;

  @override
  void initState() {
    super.initState();
    _prefetch();
  }

  @override
  void didUpdateWidget(VoiceChipView old) {
    super.didUpdateWidget(old);
    if (old.mid != widget.mid) {
      _prefetchRequested = false;
      _prefetch();
    }
  }

  /// 触发控制器时长探测（串行队列，绝不打断当前播放）；
  /// 结果落缓存后经 durationRev 版本号刷新本 chip。
  void _prefetch() {
    if (_prefetchRequested) return;
    _prefetchRequested = true;
    Future.microtask(() {
      if (!mounted) return;
      ref.read(voicePlaybackProvider.notifier).prefetchDuration(widget.mid);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final st = ref.watch(voicePlaybackProvider);
    final ctrl = ref.read(voicePlaybackProvider.notifier);
    final isPlaying = st.playingMid == widget.mid && st.playing;
    // 秒数来源优先级：探测缓存 > 播放器已加载时长 > 无数据（--，宽 72）
    final sec = ctrl.cachedDuration(widget.mid) ??
        (isPlaying ? st.loadedSec : null);
    final inheritedColor = DefaultTextStyle.of(context).style.color;
    final bool lightInk =
        inheritedColor != null && inheritedColor.computeLuminance() > 0.55;
    final accent = lightInk ? inheritedColor : theme.colorScheme.primary;
    final children = <Widget>[
      Icon(isPlaying ? Icons.pause_rounded : Icons.volume_up_rounded,
          size: 18, color: accent),
      _VoiceWave(playing: isPlaying, color: accent),
      // 吃 DefaultTextStyle——皮肤态与默认暗气泡均自动匹配前景色
      Text(voiceDurationText(sec)),
    ];
    return InkWell(
      onTap: () => ref.read(voicePlaybackProvider.notifier).toggle(widget.mid),
      child: SizedBox(
        width: voiceChipWidth(sec),
        child: Row(
          // mine 侧 Row 反转：图标在右（Web row-reverse 同款）
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: widget.mine ? children.reversed.toList() : children,
        ),
      ),
    );
  }
}

/// 波形：5 根静态竖条（高度错落）。播放时 AnimationController repeat 正弦
/// 跳动；停止/复位回静态（ playing 由 provider 状态流驱动，无进度动画——
/// 播放中宽度/形态只由状态决定，不跳动）。
class _VoiceWave extends StatefulWidget {
  const _VoiceWave({required this.playing, required this.color});
  final bool playing;
  final Color color;

  @override
  State<_VoiceWave> createState() => _VoiceWaveState();
}

class _VoiceWaveState extends State<_VoiceWave>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 800));

  /// 静态高度（错落）
  static const List<double> _base = [8.0, 15.0, 11.0, 17.0, 9.0];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_VoiceWave old) {
    super.didUpdateWidget(old);
    _sync();
  }

  /// 播放中且动效开启才跑循环；动效关闭时播放态以静态竖条呈现。
  void _sync() {
    final run = widget.playing && context.motionOn;
    if (run && !_ctrl.isAnimating) {
      _ctrl.repeat();
    } else if (!run && (_ctrl.isAnimating || _ctrl.value != 0)) {
      _ctrl.stop();
      _ctrl.value = 0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) => Row(mainAxisSize: MainAxisSize.min, children: [
        for (var i = 0; i < _base.length; i++)
          Container(
            width: 3,
            margin: const EdgeInsets.symmetric(horizontal: 1),
            height: widget.playing && _ctrl.isAnimating
                ? _base[i] *
                    (0.55 +
                        0.45 *
                            (0.5 +
                                0.5 * math.sin(2 * math.pi * (_ctrl.value + i / _base.length))))
                : _base[i],
            decoration: BoxDecoration(
                color: widget.color, borderRadius: BorderRadius.circular(1.5)),
          ),
      ]),
    );
  }
}

/// 贴纸（无气泡整条渲染）：内置包 = 公开静态（无需 Cookie）；
/// 自定义表情 = 媒体 id（需 Cookie）。webm → 循环视频，其余静态图。
class StickerView extends ConsumerWidget {
  const StickerView({super.key, required this.sticker});
  final ChatStickerVisual sticker;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final base = ref.watch(chatBaseProvider).value;
    if (base == null) return const MediaPlaceholder(label: '[贴纸]');
    final url = sticker.mid != null
        ? mediaUrl(base, sticker.mid!)
        : '$base${sticker.path ?? ''}';
    if (sticker.isVideo) {
      // 自定义表情 video/webm 走 /media/{mid} 需要 Cookie；内置包 /static 公开不带
      return StickerVideoView(
          url: url,
          headers:
              sticker.mid != null ? ref.watch(mediaCookieHeadersProvider).value : null);
    }
    final headers = sticker.mid != null
        ? ref.watch(mediaCookieHeadersProvider).value
        : null; // 公开静态无需 Cookie
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: CachedNetworkImage(
        imageUrl: url,
        memCacheWidth: (140 * MediaQuery.devicePixelRatioOf(context)).ceil(),
        httpHeaders: headers,
        width: 140,
        height: 140,
        fit: BoxFit.contain,
        placeholder: (_, _) => const MediaPlaceholder(label: '[贴纸]'),
        errorWidget: (_, _, _) => const MediaPlaceholder(label: '[贴纸]'),
      ),
    );
  }
}

/// webm 循环视频贴纸：initState 才初始化播放器（ListView.builder 惰性构建，
/// 滚出屏 dispose → 解码停止），对齐 Web「可视区才解码/播放」。
/// [headers] 供 /media/{mid} 自定义表情带 Cookie；/static 内置包传 null。
class StickerVideoView extends ConsumerStatefulWidget {
  const StickerVideoView({super.key, required this.url, this.headers});
  final String url;
  final Map<String, String>? headers;

  @override
  ConsumerState<StickerVideoView> createState() => _StickerVideoState();
}

class _StickerVideoState extends ConsumerState<StickerVideoView> {
  VideoPlayerController? _controller;
  bool _ready = false;
  bool _animate = false;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: (_) => _syncPlayback());
    _setup();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _animate = TickerMode.valuesOf(context).enabled && context.motionOn;
    _syncPlayback();
  }

  @override
  void didUpdateWidget(covariant StickerVideoView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.url == oldWidget.url && mapEquals(widget.headers, oldWidget.headers)) return;
    _ready = false;
    unawaited(_controller?.dispose());
    _setup();
  }

  Future<void> _syncPlayback() async {
    final c = _controller;
    if (!_ready || c == null) return;
    final play = _animate && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (play == c.value.isPlaying) return;
    try {
      await (play ? c.play() : c.pause());
    } catch (_) {
      if (mounted && c == _controller) setState(() => _ready = false);
    }
  }

  Future<void> _setup() async {
    final c = VideoPlayerController.networkUrl(
        Uri.parse(widget.url),
        httpHeaders: widget.headers ?? const <String, String>{});
    _controller = c;
    bool current() => mounted && c == _controller;
    try {
      await c.initialize();
      if (!current()) return;
      await c.setLooping(true);
      if (!current()) return;
      await c.setVolume(0);
      if (!current()) return;
      setState(() => _ready = true);
      await _syncPlayback();
    } catch (_) {
      if (current()) setState(() => _ready = false);
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_controller?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready || _controller == null) {
      return const MediaPlaceholder(label: '[贴纸]', size: 140);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: SizedBox(
        width: 140,
        height: 140,
        child: FittedBox(
          fit: BoxFit.contain,
          child: SizedBox(
            width: _controller!.value.size.width,
            height: _controller!.value.size.height,
            child: VideoPlayer(_controller!),
          ),
        ),
      ),
    );
  }
}

/// 歌卡（段三 · Step 8，对齐 Web songCardMarkup 语义）：封面 + 歌名 + 歌手 +
/// 30 秒试听（同源 /api/music/stream 转发，just_audio 带 Cookie 头）。
/// 点击卡片除按钮区外不触发播放（对齐 Web：试听只走右侧小按钮）。
class SongCardView extends ConsumerStatefulWidget {
  const SongCardView({
    super.key,
    required this.song,
    this.width = 230,
    this.unavailable = false,
  });
  final ChatSong song;
  /// 2.4.12：PostCard 等宽容器可传更宽的卡片宽度（默认 230 聊天不变）。
  final double width;
  /// 2.4.12 裁定3：动态三呈现面的「歌曲已不可用」占位（聊天不传=false）。
  final bool unavailable;

  @override
  ConsumerState<SongCardView> createState() => _SongCardViewState();
}

class _SongCardViewState extends ConsumerState<SongCardView> {
  /// 2.4.12 条目五：不再自持 player——全局引擎是唯一播放源，
  /// 从 songPlaybackProvider 读 playing/loading，通知栏与锁屏同步由引擎负责。
  bool get _isCurrent {
    final cur = ref.watch(songPlaybackProvider).current;
    return cur != null && (cur.mid.isNotEmpty
        ? cur.mid == widget.song.mid
        : widget.song.mid.isEmpty && (cur.src.isNotEmpty
            ? cur.src == widget.song.src
            : cur.songId.isNotEmpty && cur.songId == widget.song.songId && cur.provider == widget.song.provider));
  }

  Future<void> _toggle() async {
    if (_isCurrent) {
      await ref.read(songPlaybackProvider.notifier).toggle();
      return;
    }
    final err = await ref.read(songPlaybackProvider.notifier).playSong(widget.song);
    if (err != null && mounted) {
      ref.read(chatToastProvider.notifier).show(err, tone: ChatToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = ref.watch(chatBaseProvider).value;
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    final engine = ref.watch(songPlaybackProvider);
    final playing = _isCurrent && engine.playing;
    final loading = _isCurrent && engine.loading;
    return Container(
      width: widget.width,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Row(children: [
        GestureDetector(
          onTap: !widget.unavailable && _isCurrent ? () => openMusicPlayer(context) : null,
          child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: (base != null && widget.song.art.isNotEmpty)
              ? CachedNetworkImage(
                  imageUrl: musicStreamUrl(base, widget.song.art),
                  memCacheWidth: (46 * MediaQuery.devicePixelRatioOf(context)).ceil(),
                  httpHeaders: headers,
                  width: 46, height: 46, fit: BoxFit.cover,
                  placeholder: (_, _) => _noteIcon(theme),
                  errorWidget: (_, _, _) => _noteIcon(theme))
              : _noteIcon(theme),
        )),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min, children: [
            Text(widget.song.title,
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall),
            Text(widget.song.artist,
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ]),
        ),
        IconButton(
          tooltip: widget.unavailable ? '歌曲已不可用' : '试听',
          onPressed: widget.unavailable ? null : _toggle,
          icon: Icon(widget.unavailable
              ? Icons.broken_image_outlined
              : (loading
                  ? Icons.hourglass_top_rounded
                  : (playing ? Icons.pause_rounded : Icons.play_arrow_rounded)),
              color: widget.unavailable ? theme.colorScheme.outline : theme.colorScheme.primary),
        ),
      ]),
    );
  }

  Widget _noteIcon(ThemeData theme) => Container(
        width: 46, height: 46,
        decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer, borderRadius: BorderRadius.circular(8)),
        child: Icon(Icons.music_note_rounded, color: theme.colorScheme.onPrimaryContainer),
      );
}

/// 位置卡片（段三 · Step 8，对齐 Web chat-loc）：「位置 · 点开用高德地图看」
/// → androidamap:// scheme，未装回退网页地图（openAmap）。
/// 皮肤化：Web `.chat-loc{background:transparent}`——无卡片底色/圆角/描边，
/// 内容直接坐进气泡皮肤；仅 40×40 图标容器保留底色；宽度 230 与点击行为不变。
class LocationCardView extends StatelessWidget {
  const LocationCardView({super.key, required this.location, this.foreground});
  final ChatLocation location;
  final Color? foreground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = foreground ?? DefaultTextStyle.of(context).style.color ?? theme.colorScheme.onSurface;
    final muted = ink.withValues(alpha: 0.72);
    return InkWell(
      onTap: () => openAmap(location.lat, location.lng),
      child: Container(
        width: 230,
        padding: const EdgeInsets.all(10),
        child: Row(children: [
          Container(
            width: 40, height: 40,
            decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(8)),
            child: Icon(Icons.location_on_rounded, color: theme.colorScheme.primary),
          ),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min, children: [
            Text('位置', style: theme.textTheme.titleSmall?.copyWith(color: ink)),
            Text('点开用高德地图看',
                style: theme.textTheme.bodySmall?.copyWith(color: muted)),
          ])),
          Icon(Icons.chevron_right_rounded, color: muted),
        ]),
      ),
    );
  }
}

/// 一起看邀请卡（body.watch_invite = {v: 1, title?, source_label?}）
class WatchInviteCardView extends StatelessWidget {
  const WatchInviteCardView({super.key, required this.invite, this.foreground});
  final Color? foreground;
  final ChatWatchInvite invite;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = foreground ?? theme.colorScheme.onSurface;
    final sub = invite.title.isNotEmpty
        ? '《${invite.title}》 · 点开加入放映室'
        : '点开加入同步放映室';
    return InkWell(
      onTap: () => context.push('/watch'),
      child: Container(
        width: 236,
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(Icons.live_tv_rounded, color: theme.colorScheme.primary),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('邀请你一起看', style: theme.textTheme.titleSmall?.copyWith(color: ink)),
                  Text(
                    sub,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: ink.withValues(alpha: 0.86)),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, color: ink.withValues(alpha: 0.86)),
          ],
        ),
      ),
    );
  }
}
