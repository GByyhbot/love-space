import '../shell/web_chrome.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui show ImageFilter;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/audio/music_lyrics.dart';
import '../../core/audio/song_playback.dart';
import '../../core/chat/chat_media.dart';
import '../../core/theme/glass_theme.dart';
import '../../core/ui/apple_ui.dart'
    show AppleGlassAppBar, AppleSheetContainer;
import '../../core/ui/liquid_glass_menu.dart';
import '../auth/auth_state.dart';
import '../chat/chat_toast.dart';

String musicTime(Duration time) =>
    '${time.inMinutes}:${(time.inSeconds % 60).toString().padLeft(2, '0')}';

String musicUser(WidgetRef ref) => ref.watch(authProvider.notifier).me?.user.id ?? '';

class MusicCover extends ConsumerWidget {
  const MusicCover(this.item, {super.key, required this.size, this.radius});
  final SongItem item;
  final double size;
  final double? radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final fallback = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [cs.primaryContainer, cs.tertiaryContainer],
        ),
      ),
      child: Center(
        child: Icon(Icons.music_note_rounded, size: size * .46, color: cs.onPrimaryContainer),
      ),
    );
    final base = item.art.isEmpty ? null : ref.watch(chatBaseProvider).value;
    final headers = base == null ? null : ref.watch(mediaCookieHeadersProvider).value;
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius ?? math.min(24, size * .24)),
      child: SizedBox.square(
        dimension: size,
        child: headers == null || base == null
            ? fallback
            : CachedNetworkImage(
                imageUrl: musicStreamUrl(base, item.art),
                httpHeaders: headers,
                fit: BoxFit.cover,
                memCacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).ceil(),
                errorWidget: (_, _, _) => fallback,
                placeholder: (_, _) => fallback,
              ),
      ),
    );
  }
}

class MusicFavorite extends ConsumerWidget {
  const MusicFavorite(this.item, {super.key, this.onDark = false});
  final SongItem item;
  final bool onDark;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = musicUser(ref);
    final provider = musicFavoritesProvider(user);
    final ids = ref.watch(provider).value;
    final liked = ids?.contains(item.identity) ?? false;
    final likedColor = onDark ? const Color(0xFFFF5A79) : Theme.of(context).colorScheme.primary;
    final unlikedColor = onDark ? Colors.white70 : null;
    return IconButton(
      tooltip: liked ? '取消喜欢' : '我喜欢',
      icon: Icon(
        liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        color: liked ? likedColor : unlikedColor,
      ),
      onPressed: user.isEmpty || ids == null
          ? null
          : () async {
              final prefs = await SharedPreferences.getInstance();
              final key = 'music.favorites.$user';
              final updated = (prefs.getStringList(key) ?? []).toSet();
              if (liked) {
                updated.remove(item.identity);
              } else {
                updated.add(item.identity);
              }
              final ok = await prefs.setStringList(key, updated.toList());
              if (!context.mounted) return;
              ref.invalidate(provider);
              if (!ok) {
                ref.read(chatToastProvider.notifier).show('保存喜欢失败', tone: ChatToastTone.error);
              }
            },
    );
  }
}

Future<void> openMusicPlayer(BuildContext context) => Navigator.of(context)
    .push<void>(MaterialPageRoute(builder: (_) => const MusicPlayerPage(), fullscreenDialog: true));

class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(songPlaybackProvider);
    final engine = ref.read(songPlaybackProvider.notifier);
    final item = state.current;
    if (item == null) return const SizedBox.shrink();
    final player = engine.handlerPlayer;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: (isDark ? cs.surfaceContainerHigh : Colors.white).withValues(alpha: 0.94),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.10)
                  : Colors.black.withValues(alpha: 0.06),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.10),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: Material(
              color: Colors.transparent,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (player != null)
                    StreamBuilder<Duration>(
                      stream: player.positionStream,
                      builder: (_, snap) {
                        final total = player.duration?.inMilliseconds ?? 0;
                        return LinearProgressIndicator(
                          minHeight: 2.2,
                          backgroundColor: cs.onSurface.withValues(alpha: 0.06),
                          value: state.loading
                              ? null
                              : total == 0 || state.error != null
                              ? 0
                              : (player.position.inMilliseconds / total).clamp(0, 1),
                        );
                      },
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () => openMusicPlayer(context),
                            child: Row(
                              children: [
                                MusicCover(item, size: 44, radius: 12),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleSmall?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 1),
                                      Text(
                                        state.error != null
                                            ? '播放失败，点此查看'
                                            : state.loading
                                            ? '正在缓冲完整音频…'
                                            : item.artist.isEmpty
                                            ? '轻触打开播放器'
                                            : item.artist,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodySmall?.copyWith(
                                          color: state.error != null ? cs.error : cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        _PlayButton(state, engine),
                        if (state.canSkip)
                          IconButton(
                            tooltip: '下一首',
                            onPressed: state.hasNext ? engine.next : null,
                            icon: const Icon(Icons.skip_next_rounded),
                          ),
                        IconButton(
                          tooltip: '停止',
                          onPressed: engine.stop,
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton(this.state, this.engine, {this.large = false});
  final SongPlaybackState state;
  final SongPlaybackController engine;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final label = state.loading
        ? '准备中'
        : state.error != null
        ? '重试播放'
        : state.playing
        ? '暂停'
        : '继续播放';
    final iconData = state.error != null
        ? Icons.refresh_rounded
        : state.playing
        ? Icons.pause_rounded
        : Icons.play_arrow_rounded;

    if (!large) {
      final icon = state.loading
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(iconData);
      return IconButton(tooltip: label, onPressed: state.loading ? null : engine.toggle, icon: icon);
    }

    return Tooltip(
      message: label,
      child: Material(
        color: Colors.white,
        shape: const CircleBorder(),
        elevation: 6,
        shadowColor: Colors.black.withValues(alpha: 0.45),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: state.loading ? null : engine.toggle,
          child: SizedBox.square(
            dimension: 64,
            child: Center(
              child: state.loading
                  ? const SizedBox.square(
                      dimension: 24,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: Color(0xFF0E1320),
                      ),
                    )
                  : Icon(iconData, size: 36, color: const Color(0xFF0E1320)),
            ),
          ),
        ),
      ),
    );
  }
}

const _modes = {
  MusicMode.sequential: ('顺序播放', Icons.arrow_right_alt_rounded),
  MusicMode.repeatAll: ('列表循环', Icons.repeat_rounded),
  MusicMode.repeatOne: ('单曲循环', Icons.repeat_one_rounded),
  MusicMode.shuffle: ('随机播放', Icons.shuffle_rounded),
};

class _AmbientPlayerBackdrop extends ConsumerWidget {
  const _AmbientPlayerBackdrop({required this.item});
  final SongItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final base = item.art.isEmpty ? null : ref.watch(chatBaseProvider).value;
    final headers = base == null ? null : ref.watch(mediaCookieHeadersProvider).value;

    final fallback = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.lerp(const Color(0xFF172033), cs.primary, 0.24)!,
            const Color(0xFF101522),
            Color.lerp(const Color(0xFF141824), cs.tertiary, 0.16)!,
            const Color(0xFF090C12),
          ],
          stops: const [0.0, 0.38, 0.72, 1.0],
        ),
      ),
    );

    return Positioned.fill(
      child: Stack(
        fit: StackFit.expand,
        children: [
          fallback,
          if (base != null && headers != null)
            Transform.scale(
              scale: 1.18,
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: 48, sigmaY: 48),
                child: CachedNetworkImage(
                  imageUrl: musicStreamUrl(base, item.art),
                  httpHeaders: headers,
                  // sigma=48 强模糊背景，低分辨率解码视觉等价且省内存
                  memCacheWidth: 160,
                  fit: BoxFit.cover,
                  errorWidget: (_, _, _) => const SizedBox.shrink(),
                  placeholder: (_, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black.withValues(alpha: 0.42),
                  Colors.black.withValues(alpha: 0.56),
                  const Color(0xFF090B10).withValues(alpha: 0.84),
                ],
                stops: const [0.0, 0.52, 1.0],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GlassCircleButton extends StatelessWidget {
  const _GlassCircleButton({required this.tooltip, required this.icon, required this.onPressed});
  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.11),
        shape: CircleBorder(side: BorderSide(color: Colors.white.withValues(alpha: 0.14))),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox.square(
            dimension: 40,
            child: Icon(icon, color: Colors.white, size: 22),
          ),
        ),
      ),
    );
  }
}

class _ModeSegmentedPill extends StatelessWidget {
  const _ModeSegmentedPill({required this.lyrics, required this.onChanged});
  final bool lyrics;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PillTab(label: '封面', selected: !lyrics, onTap: () => onChanged(false)),
          _PillTab(label: '歌词', selected: lyrics, onTap: () => onChanged(true)),
        ],
      ),
    );
  }
}

class _PillTab extends StatelessWidget {
  const _PillTab({required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: AnimatedContainer(
        duration: context.motionOn ? const Duration(milliseconds: 180) : Duration.zero,
        curve: Curves.easeOut,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? Colors.white.withValues(alpha: 0.22) : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? Colors.white : Colors.white60,
          ),
        ),
      ),
    );
  }
}

class MusicPlayerPage extends ConsumerStatefulWidget {
  const MusicPlayerPage({super.key});
  @override
  ConsumerState<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends ConsumerState<MusicPlayerPage> {
  bool lyrics = false;

  Future<void> _queue() => showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    builder: (sheet) => Consumer(
      builder: (_, ref, _) {
        final state = ref.watch(songPlaybackProvider);
        final cs = Theme.of(sheet).colorScheme;
        return AppleSheetContainer(
          title: '播放队列 · ${state.items.length} 首',
          onClose: () => Navigator.pop(sheet),
          maxHeightFactor: 0.65,
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
          child: ListView.builder(
            itemCount: state.items.length,
            itemBuilder: (_, index) {
              final item = state.items[index];
              final active = index == state.index;
              return ListTile(
                leading: MusicCover(item, size: 42, radius: 10),
                selected: active,
                title: Text(
                  item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: active ? FontWeight.w600 : FontWeight.normal),
                ),
                subtitle: Text(
                  item.artist.isEmpty ? '未知歌手' : item.artist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: active ? Icon(Icons.equalizer_rounded, color: cs.primary) : null,
                onTap: () {
                  final engine = ref.read(songPlaybackProvider.notifier);
                  if (index != state.index) unawaited(engine.select(index));
                  Navigator.pop(sheet);
                },
              );
            },
          ),
        );
      },
    ),
  );

  Future<void> _localLyrics(SongItem item, String user, bool clear) async {
    final key = localLyricsKey(user, item);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (clear) {
        await prefs.remove(key);
      } else {
        final picked = await FilePicker.platform.pickFiles(type: FileType.any, withData: false);
        if (picked == null) return;
        final file = picked.files.single;
        if (!['txt', 'lrc'].contains(file.extension?.toLowerCase()) || file.size > 256 * 1024) {
          throw const FormatException();
        }
        final text = utf8.decode(await file.xFile.readAsBytes());
        if (SongLyrics.parse(text).lines.isEmpty || !await prefs.setString(key, text)) {
          throw const FormatException();
        }
      }
      if (!mounted) return;
      ref.invalidate(lyricsProvider((user, item)));
      if (ref.read(songPlaybackProvider).current == item) setState(() => lyrics = true);
    } catch (_) {
      if (mounted) {
        ref
            .read(chatToastProvider.notifier)
            .show('请选择 256 KB 以内的 UTF-8 LRC 或 TXT 歌词', tone: ChatToastTone.error);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(songPlaybackProvider);
    final item = state.current;
    final engine = ref.read(songPlaybackProvider.notifier);
    final user = musicUser(ref);
    if (item == null) {
      return Scaffold(
        backgroundColor: const Color(0xFF0C101A),
        extendBodyBehindAppBar: true,
        appBar: const AppleGlassAppBar(
          forceDark: true,
          scrimColor: Colors.black,
          leading: WebBackButton(forceDark: true),
        ),
        body: Center(
          child: TextButton.icon(
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.library_music_rounded, color: Colors.white70),
            label: const Text('播放结束，返回', style: TextStyle(color: Colors.white70)),
          ),
        ),
      );
    }

    final player = engine.handlerPlayer;
    final mode = _modes[state.mode]!;
    final asleep = state.sleepAt;
    final statusParts = [
      mode.$1,
      '${state.index + 1} / ${state.queueLength}',
      if (state.speed != 1.0) '${state.speed}x',
      if (asleep != null) '${TimeOfDay.fromDateTime(asleep).format(context)} 停止',
    ];

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFF090C12),
        body: Stack(
          fit: StackFit.expand,
          children: [
            _AmbientPlayerBackdrop(item: item),
            SafeArea(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _GlassCircleButton(
                          tooltip: '收起播放器',
                          icon: Icons.keyboard_arrow_down_rounded,
                          onPressed: () => Navigator.pop(context),
                        ),
                        _ModeSegmentedPill(
                          lyrics: lyrics,
                          onChanged: (v) => setState(() => lyrics = v),
                        ),
                        LiquidGlassPopupMenuButton<String>(
                          tooltip: '歌词、倍速和定时关闭',
                          forceDark: true,
                          onSelected: (value) {
                            if (value == 'import' || value == 'clear') {
                              unawaited(_localLyrics(item, user, value == 'clear'));
                            } else if (value.startsWith('speed:')) {
                              final s = double.tryParse(value.substring(6)) ?? 1.0;
                              unawaited(engine.setSpeed(s));
                            } else {
                              final minutes = int.parse(value);
                              engine.setSleep(minutes == 0 ? null : Duration(minutes: minutes));
                            }
                          },
                          itemBuilder: (_) => [
                            if (user.isNotEmpty)
                              const LiquidGlassMenuItem(
                                value: 'import',
                                label: '导入本机歌词',
                                icon: Icons.subtitles_outlined,
                              ),
                            if (user.isNotEmpty)
                              const LiquidGlassMenuItem(
                                value: 'clear',
                                label: '清除本机歌词',
                                icon: Icons.delete_outline_rounded,
                                destructive: true,
                              ),
                            if (user.isNotEmpty)
                              const LiquidGlassMenuDivider(),
                            for (final s in [0.75, 1.0, 1.25, 1.5, 2.0])
                              LiquidGlassMenuItem(
                                value: 'speed:$s',
                                label: '倍速 ${s}x',
                                icon: Icons.speed_rounded,
                                selected: state.speed == s,
                              ),
                            const LiquidGlassMenuDivider(),
                            for (final n in [15, 30, 60])
                              LiquidGlassMenuItem(
                                value: '$n',
                                label: '$n 分钟后停止',
                                icon: Icons.timer_outlined,
                              ),
                            if (asleep != null)
                              const LiquidGlassMenuItem(
                                value: '0',
                                label: '取消定时关闭',
                                icon: Icons.timer_off_outlined,
                                destructive: true,
                              ),
                          ],
                          child: Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.11),
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
                            ),
                            child: const Icon(Icons.more_horiz_rounded, color: Colors.white, size: 22),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, bounds) {
                        if (lyrics) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
                            child: _LyricsView(key: ObjectKey(item), user: user, item: item),
                          );
                        }
                        final coverSize = math
                            .min(bounds.maxHeight - 36, bounds.maxWidth * 0.72)
                            .clamp(96.0, 310.0);
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => lyrics = true),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AnimatedScale(
                                  scale: state.playing ? 1.0 : 0.94,
                                  duration: context.motionOn
                                      ? const Duration(milliseconds: 280)
                                      : Duration.zero,
                                  curve: Curves.easeOutCubic,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(24),
                                      border: Border.all(
                                        color: Colors.white.withValues(alpha: 0.18),
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(alpha: 0.55),
                                          blurRadius: 36,
                                          spreadRadius: 2,
                                          offset: const Offset(0, 18),
                                        ),
                                      ],
                                    ),
                                    child: MusicCover(item, size: coverSize, radius: 24),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                _ActiveLyricTeaser(user: user, item: item),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 4, 22, 14),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 21,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.3,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    item.artist.isEmpty ? '未知歌手' : item.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 14.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            MusicFavorite(item, onDark: true),
                          ],
                        ),
                        if (state.error != null)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(top: 6),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            decoration: BoxDecoration(
                              color: Colors.redAccent.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.redAccent.withValues(alpha: 0.35)),
                            ),
                            child: Text(
                              state.error!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Color(0xFFFFB4AB), fontSize: 12.5),
                            ),
                          ),
                        if (player != null && !state.loading && state.error == null)
                          _SeekBar(key: ObjectKey(item))
                        else
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 18),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                minHeight: 3.5,
                                value: state.loading ? null : 0,
                                backgroundColor: Colors.white.withValues(alpha: 0.18),
                                valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
                              ),
                            ),
                          ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            LiquidGlassPopupMenuButton<MusicMode>(
                              tooltip: mode.$1,
                              initialValue: state.mode,
                              forceDark: true,
                              onSelected: engine.setMode,
                              itemBuilder: (_) => [
                                for (final entry in _modes.entries)
                                  if (state.canSkip ||
                                      entry.key == MusicMode.repeatOne ||
                                      entry.key == MusicMode.sequential)
                                    LiquidGlassMenuItem(
                                      value: entry.key,
                                      label: entry.value.$1,
                                      icon: entry.value.$2,
                                    ),
                              ],
                              child: Padding(
                                padding: const EdgeInsets.all(10),
                                child: Icon(mode.$2, color: Colors.white70, size: 22),
                              ),
                            ),
                            IconButton(
                              tooltip: '上一首',
                              iconSize: 34,
                              color: Colors.white,
                              disabledColor: Colors.white24,
                              onPressed: state.hasPrevious ? engine.previous : null,
                              icon: const Icon(Icons.skip_previous_rounded),
                            ),
                            _PlayButton(state, engine, large: true),
                            IconButton(
                              tooltip: '下一首',
                              iconSize: 34,
                              color: Colors.white,
                              disabledColor: Colors.white24,
                              onPressed: state.hasNext ? engine.next : null,
                              icon: const Icon(Icons.skip_next_rounded),
                            ),
                            IconButton(
                              tooltip: '播放队列',
                              color: Colors.white70,
                              onPressed: _queue,
                              icon: const Icon(Icons.queue_music_rounded, size: 24),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            statusParts.join('  ·  '),
                            style: const TextStyle(
                              color: Colors.white60,
                              fontSize: 11.5,
                              letterSpacing: 0.2,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActiveLyricTeaser extends ConsumerWidget {
  const _ActiveLyricTeaser({required this.user, required this.item});
  final String user;
  final SongItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(songPlaybackProvider);
    final player = ref.read(songPlaybackProvider.notifier).handlerPlayer;
    final asyncLyrics = ref.watch(lyricsProvider((user, item)));
    return asyncLyrics.maybeWhen(
      data: (lyrics) {
        if (lyrics.lines.isEmpty) {
          return const Text(
            '轻触封面查看词幕',
            style: TextStyle(color: Colors.white38, fontSize: 12.5),
          );
        }
        return StreamBuilder<Duration>(
          stream: state.loading || state.error != null ? null : player?.positionStream,
          builder: (_, _) {
            final idx = lyrics.activeIndex(
              state.loading || state.error != null ? Duration.zero : player?.position ?? Duration.zero,
            );
            final lineText = idx >= 0
                ? lyrics.lines[idx].text.replaceAll('\n', ' · ')
                : lyrics.lines.first.text.replaceAll('\n', ' · ');
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                lineText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            );
          },
        );
      },
      orElse: () => const SizedBox(height: 18),
    );
  }
}

class _SeekBar extends ConsumerStatefulWidget {
  const _SeekBar({super.key});
  @override
  ConsumerState<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends ConsumerState<_SeekBar> {
  double? drag;
  @override
  Widget build(BuildContext context) {
    final engine = ref.read(songPlaybackProvider.notifier);
    final player = engine.handlerPlayer!;
    return StreamBuilder<Duration>(
      stream: player.positionStream,
      builder: (_, snap) {
        final total = player.duration ?? Duration.zero;
        final max = total.inMilliseconds;
        final ms = (drag ?? player.position.inMilliseconds.toDouble()).clamp(0.0, max.toDouble());
        return Column(
          children: [
            Slider(
              padding: const EdgeInsets.fromLTRB(0, 12, 0, 4),
              activeColor: Colors.white,
              inactiveColor: Colors.white.withValues(alpha: 0.22),
              thumbColor: Colors.white,
              value: ms,
              max: math.max(1.0, max.toDouble()),
              onChanged: max <= 0 ? null : (v) => setState(() => drag = v),
              onChangeEnd: (v) async {
                await engine.seek(Duration(milliseconds: v.round()));
                if (mounted) setState(() => drag = null);
              },
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  musicTime(Duration(milliseconds: ms.round())),
                  style: const TextStyle(
                    color: Colors.white60,
                    fontSize: 11.5,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                Text(
                  musicTime(total),
                  style: const TextStyle(
                    color: Colors.white60,
                    fontSize: 11.5,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _LyricsView extends ConsumerStatefulWidget {
  const _LyricsView({super.key, required this.user, required this.item});
  final String user;
  final SongItem item;
  @override
  ConsumerState<_LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends ConsumerState<_LyricsView> {
  final _scroll = ScrollController();
  int _last = -1;
  Timer? _manual;
  @override
  void dispose() {
    _manual?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final source = lyricsProvider((widget.user, widget.item));
    final engine = ref.read(songPlaybackProvider.notifier);
    final state = ref.watch(songPlaybackProvider);
    final player = engine.handlerPlayer;
    return ref
        .watch(source)
        .when(
          loading: () => const Center(
            child: CircularProgressIndicator(color: Colors.white70),
          ),
          error: (_, _) => Center(
            child: TextButton(
              onPressed: () => ref.invalidate(source),
              child: const Text('歌词加载失败，点击重试', style: TextStyle(color: Colors.white70)),
            ),
          ),
          data: (lyrics) {
            if (lyrics.lines.isEmpty) {
              return const Center(
                child: Text(
                  '暂无词幕，可从右上角导入 LRC 或 TXT',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white54),
                ),
              );
            }
            final extent = MediaQuery.textScalerOf(context).scale(18) * 3.8;
            return ShaderMask(
              shaderCallback: (bounds) => const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
                stops: [0.0, 0.10, 0.88, 1.0],
              ).createShader(bounds),
              blendMode: BlendMode.dstIn,
              child: LayoutBuilder(
                builder: (_, bounds) => StreamBuilder<Duration>(
                  stream: state.loading || state.error != null ? null : player?.positionStream,
                  builder: (_, snap) {
                    final active = lyrics.activeIndex(
                      state.loading || state.error != null
                          ? Duration.zero
                          : player?.position ?? Duration.zero,
                    );
                    if (active != _last && active >= 0 && _manual == null) {
                      _last = active;
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (!mounted || !_scroll.hasClients || _manual != null) return;
                        final target = (active * extent).clamp(
                          0.0,
                          _scroll.position.maxScrollExtent,
                        );
                        if (context.motionOn) {
                          _scroll.animateTo(
                            target,
                            duration: const Duration(milliseconds: 280),
                            curve: Curves.easeOutCubic,
                          );
                        } else {
                          _scroll.jumpTo(target);
                        }
                      });
                    }
                    return NotificationListener<ScrollUpdateNotification>(
                      onNotification: (n) {
                        if (n.dragDetails != null && lyrics.timed) {
                          _manual?.cancel();
                          _manual = Timer(const Duration(seconds: 3), () {
                            _manual = null;
                            if (mounted) setState(() => _last = -1);
                          });
                        }
                        return false;
                      },
                      child: ListView.builder(
                        controller: _scroll,
                        padding: EdgeInsets.symmetric(
                          vertical: lyrics.timed ? math.max(0, (bounds.maxHeight - extent) / 2) : 16,
                        ),
                        itemExtent: lyrics.timed ? extent : null,
                        itemCount: lyrics.lines.length,
                        itemBuilder: (_, i) {
                          final line = lyrics.lines[i];
                          final isActive = active == i;
                          return InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: line.time == null
                                ? null
                                : () {
                                    _manual?.cancel();
                                    _manual = null;
                                    _last = -1;
                                    final duration = player?.duration;
                                    if (duration != null && line.time! <= duration) {
                                      unawaited(
                                        engine.seek(
                                          line.time!.isNegative ? Duration.zero : line.time!,
                                        ),
                                      );
                                    }
                                  },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
                              child: Center(
                                child: AnimatedDefaultTextStyle(
                                  duration: context.motionOn
                                      ? const Duration(milliseconds: 180)
                                      : Duration.zero,
                                  style: TextStyle(
                                    fontSize: isActive ? 19.5 : 15.5,
                                    height: 1.35,
                                    color: isActive
                                        ? Colors.white
                                        : Colors.white.withValues(alpha: 0.45),
                                    fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                  child: Text(
                                    line.text,
                                    textAlign: TextAlign.center,
                                    maxLines: lyrics.timed ? 2 : null,
                                    overflow: lyrics.timed ? TextOverflow.ellipsis : null,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    );
                  },
                ),
              ),
            );
          },
        );
  }
}
