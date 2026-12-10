import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/audio/music_lyrics.dart';
import '../../core/audio/song_playback.dart';
import '../../core/chat/chat_media.dart';
import '../../core/theme/glass_theme.dart';
import '../auth/auth_state.dart';
import '../chat/chat_toast.dart';

String musicTime(Duration time) =>
    '${time.inMinutes}:${(time.inSeconds % 60).toString().padLeft(2, '0')}';

String musicUser(WidgetRef ref) => ref.watch(authProvider.notifier).me?.user.id ?? '';

class MusicCover extends ConsumerWidget {
  const MusicCover(this.item, {super.key, required this.size});
  final SongItem item;
  final double size;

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
        child: Icon(Icons.music_note_rounded, size: size * .48, color: cs.onPrimaryContainer),
      ),
    );
    final base = item.art.isEmpty ? null : ref.watch(chatBaseProvider).value;
    final headers = base == null ? null : ref.watch(mediaCookieHeadersProvider).value;
    return ClipRRect(
      borderRadius: BorderRadius.circular(math.min(24, size * .24)),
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
  const MusicFavorite(this.item, {super.key});
  final SongItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = musicUser(ref);
    final provider = musicFavoritesProvider(user);
    final ids = ref.watch(provider).value;
    final liked = ids?.contains(item.identity) ?? false;
    return IconButton(
      tooltip: liked ? '取消喜欢' : '我喜欢',
      icon: Icon(
        liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        color: liked ? Theme.of(context).colorScheme.primary : null,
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
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (player != null)
              StreamBuilder<Duration>(
                stream: player.positionStream,
                builder: (_, snap) {
                  final total = player.duration?.inMilliseconds ?? 0;
                  return LinearProgressIndicator(
                    minHeight: 2,
                    value: state.loading
                        ? null
                        : total == 0 || state.error != null
                        ? 0
                        : (player.position.inMilliseconds / total).clamp(0, 1),
                  );
                },
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: () => openMusicPlayer(context),
                      child: Row(
                        children: [
                          MusicCover(item, size: 46),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall,
                                ),
                                Text(
                                  state.error != null
                                      ? '播放失败，点此查看'
                                      : state.loading
                                      ? '正在准备…'
                                      : item.artist.isEmpty
                                      ? '查看歌词'
                                      : item.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall,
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
                    icon: const Icon(Icons.close_rounded),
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
    final icon = state.loading
        ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
        : Icon(
            state.error != null
                ? Icons.refresh_rounded
                : state.playing
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded,
          );
    return large
        ? IconButton.filled(
            tooltip: label,
            iconSize: 38,
            padding: const EdgeInsets.all(12),
            onPressed: state.loading ? null : engine.toggle,
            icon: icon,
          )
        : IconButton(tooltip: label, onPressed: state.loading ? null : engine.toggle, icon: icon);
  }
}

const _modes = {
  MusicMode.sequential: ('顺序播放', Icons.arrow_right_alt_rounded),
  MusicMode.repeatAll: ('列表循环', Icons.repeat_rounded),
  MusicMode.repeatOne: ('单曲循环', Icons.repeat_one_rounded),
  MusicMode.shuffle: ('随机播放', Icons.shuffle_rounded),
};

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
    showDragHandle: true,
    builder: (sheet) => Consumer(
      builder: (_, ref, _) {
        final state = ref.watch(songPlaybackProvider);
        return SafeArea(
          child: Column(
            children: [
              Text('播放队列 · ${state.items.length} 首', style: Theme.of(sheet).textTheme.titleMedium),
              Expanded(
                child: ListView.builder(
                  itemCount: state.items.length,
                  itemBuilder: (_, index) {
                    final item = state.items[index];
                    return ListTile(
                      leading: MusicCover(item, size: 40),
                      selected: index == state.index,
                      title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(item.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: index == state.index ? const Icon(Icons.equalizer_rounded) : null,
                      onTap: () {
                        final engine = ref.read(songPlaybackProvider.notifier);
                        if (index != state.index) unawaited(engine.select(index));
                        Navigator.pop(sheet);
                      },
                    );
                  },
                ),
              ),
            ],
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
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (item == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(
          child: TextButton.icon(
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.library_music_rounded),
            label: const Text('播放结束，返回'),
          ),
        ),
      );
    }
    final player = engine.handlerPlayer;
    final mode = _modes[state.mode]!;
    final asleep = state.sleepAt;
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          tooltip: '收起播放器',
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.keyboard_arrow_down_rounded),
        ),
        title: const Text('正在播放'),
        centerTitle: true,
        actions: [
          PopupMenuButton<String>(
            tooltip: '歌词、倍速和定时关闭',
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
              if (user.isNotEmpty) const PopupMenuItem(value: 'import', child: Text('导入本机歌词')),
              if (user.isNotEmpty) const PopupMenuItem(value: 'clear', child: Text('清除本机歌词')),
              const PopupMenuDivider(),
              for (final s in [0.75, 1.0, 1.25, 1.5, 2.0])
                PopupMenuItem(
                  value: 'speed:$s',
                  child: Text('倍速 ${s}x${state.speed == s ? ' ✓' : ''}'),
                ),
              const PopupMenuDivider(),
              for (final n in [15, 30, 60]) PopupMenuItem(value: '$n', child: Text('$n 分钟后停止')),
              if (asleep != null) const PopupMenuItem(value: '0', child: Text('取消定时关闭')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [cs.surface, cs.primaryContainer.withValues(alpha: .42), cs.surface],
            ),
          ),
          child: LayoutBuilder(
            builder: (context, bounds) {
              final pane = (bounds.maxHeight - 290).clamp(200.0, 520.0);
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Column(
                  children: [
                    SizedBox(
                      height: pane,
                      child: lyrics
                          ? _LyricsView(key: ObjectKey(item), user: user, item: item)
                          : Center(
                              child: GestureDetector(
                                onTap: () => setState(() => lyrics = true),
                                child: MusicCover(
                                  item,
                                  size: math.min(pane - 20, bounds.maxWidth * .74),
                                ),
                              ),
                            ),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.title,
                                style: theme.textTheme.titleLarge,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                item.artist.isEmpty ? '未知歌手' : item.artist,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        MusicFavorite(item),
                        TextButton(
                          onPressed: () => setState(() => lyrics = !lyrics),
                          child: Text(lyrics ? '封面' : '歌词'),
                        ),
                      ],
                    ),
                    if (state.error != null)
                      Text(
                        state.error!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: cs.error),
                      ),
                    if (player != null && !state.loading && state.error == null)
                      _SeekBar(key: ObjectKey(item))
                    else
                      const SizedBox(
                        height: 60,
                        child: Center(child: LinearProgressIndicator(value: 0)),
                      ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        PopupMenuButton<MusicMode>(
                          tooltip: mode.$1,
                          initialValue: state.mode,
                          icon: Icon(mode.$2),
                          onSelected: engine.setMode,
                          itemBuilder: (_) => [
                            for (final entry in _modes.entries)
                              if (state.canSkip ||
                                  entry.key == MusicMode.repeatOne ||
                                  entry.key == MusicMode.sequential)
                                PopupMenuItem(value: entry.key, child: Text(entry.value.$1)),
                          ],
                        ),
                        IconButton(
                          tooltip: '上一首',
                          iconSize: 32,
                          onPressed: state.hasPrevious ? engine.previous : null,
                          icon: const Icon(Icons.skip_previous_rounded),
                        ),
                        _PlayButton(state, engine, large: true),
                        IconButton(
                          tooltip: '下一首',
                          iconSize: 32,
                          onPressed: state.hasNext ? engine.next : null,
                          icon: const Icon(Icons.skip_next_rounded),
                        ),
                        IconButton(
                          tooltip: '播放队列',
                          onPressed: _queue,
                          icon: const Icon(Icons.queue_music_rounded),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      [
                        mode.$1,
                        '${state.index + 1} / ${state.queueLength}',
                        if (state.speed != 1.0) '${state.speed}x',
                        if (asleep != null) '${TimeOfDay.fromDateTime(asleep).format(context)} 停止',
                      ].join('   ·   '),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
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
              padding: const EdgeInsets.symmetric(vertical: 16),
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
                Text(musicTime(Duration(milliseconds: ms.round()))),
                Text(musicTime(total)),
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
    final cs = Theme.of(context).colorScheme;
    return ref
        .watch(source)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => Center(
            child: TextButton(
              onPressed: () => ref.invalidate(source),
              child: const Text('歌词加载失败，点击重试'),
            ),
          ),
          data: (lyrics) {
            if (lyrics.lines.isEmpty) {
              return const Center(
                child: Text('暂无歌词，可从右上角导入 LRC 或 TXT', textAlign: TextAlign.center),
              );
            }
            final extent = MediaQuery.textScalerOf(context).scale(17) * 3.9;
            return LayoutBuilder(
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
                      final target = (active * extent).clamp(0.0, _scroll.position.maxScrollExtent);
                      if (context.motionOn) {
                        _scroll.animateTo(
                          target,
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOut,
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
                        vertical: lyrics.timed ? math.max(0, (bounds.maxHeight - extent) / 2) : 12,
                      ),
                      itemExtent: lyrics.timed ? extent : null,
                      itemCount: lyrics.lines.length,
                      itemBuilder: (_, i) {
                        final line = lyrics.lines[i];
                        return InkWell(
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
                            padding: const EdgeInsets.symmetric(vertical: 5),
                            child: Center(
                              child: Text(
                                line.text,
                                textAlign: TextAlign.center,
                                maxLines: lyrics.timed ? 2 : null,
                                overflow: lyrics.timed ? TextOverflow.ellipsis : null,
                                style: TextStyle(
                                  fontSize: 17,
                                  height: 1.35,
                                  color: active == i ? cs.primary : cs.onSurfaceVariant,
                                  fontWeight: active == i ? FontWeight.bold : FontWeight.normal,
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
            );
          },
        );
  }
}
