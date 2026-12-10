/// 在线搜歌（段三 · Step 8，对齐 Web music.js songPicker 在线 tab）：
/// 输入防抖搜索 GET /api/music/search?q=&limit=20 → {items:[{title,artist,album,
/// art,preview,dur}], error?}；行=封面+歌名+歌手+30 秒试听按钮；点行发送
/// song{title,artist,mid:'',src:preview,art,dur}（对齐 Web sendOnlineSong）。
/// 「从歌单选」入口不出现（主人定版，歌单属条目 6）。文案对照 Web：
/// 提示「接的是 Apple 公开曲库，听到的是 30 秒试听片段。搜中文歌名或英文都行。」
/// 搜索框 placeholder「搜歌名或歌手，例如：晚安」；空结果「没搜到，换个关键词试试。」
library;

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:just_audio/just_audio.dart';

import '../../core/audio/song_playback.dart';
import '../../core/audio/tagged_sources.dart' show taggedFileSource;
import '../../core/chat/chat_models.dart';

import '../../core/api/api_client.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/chat_state.dart';
import '../../core/ui/apple_ui.dart';
import 'chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../../core/theme/tokens.dart';

class MusicSearchResult {
  const MusicSearchResult({
    this.id = '',
    this.provider = 'netease',
    this.title = '',
    this.artist = '',
    this.album = '',
    this.art = '',
    this.preview = '',
    this.dur = 0,
    this.vip = false,
    this.downloadable = true,
    this.inLibrary = false,
  });
  final String id;
  final String provider;
  final String title;
  final String artist;
  final String album;
  final String art;
  final String preview;
  final double dur;
  final bool vip;
  final bool downloadable;
  final bool inLibrary;

  String get downloadBadge => inLibrary
      ? '已在库'
      : (downloadable ? '可下载' : (vip ? 'VIP' : '仅试听'));

  factory MusicSearchResult.fromJson(Map<String, dynamic> j) =>
      MusicSearchResult(
        id: (j['id'] ?? '').toString(),
        provider: (j['provider'] ?? 'netease').toString(),
        title: (j['title'] ?? '').toString(),
        artist: (j['artist'] ?? '').toString(),
        album: (j['album'] ?? '').toString(),
        art: (j['art'] ?? '').toString(),
        preview: (j['preview'] ?? '').toString(),
        dur: (j['dur'] as num?)?.toDouble() ?? 0,
        vip: j['vip'] == true,
        downloadable: j['downloadable'] != false,
        inLibrary: j['in_library'] == true,
      );
}

/// 选用在线音乐后自动下载到音乐库（POST /api/music/import，服务端按曲目/哈希去重）。
/// 成功返回 `{mid, record_id, dur, deduplicated, song}`；失败返回 null（调用方可回退在线地址）。
Future<Map<String, dynamic>?> importOnlineMusicToLibrary(
  Dio dio,
  MusicSearchResult it, {
  bool addToPlaylist = true,
}) async {
  try {
    final r = await dio.post('/api/music/import', data: {
      'title': it.title.isEmpty ? '未命名' : it.title.substring(0, it.title.length.clamp(0, 120)),
      'artist': it.artist.isEmpty ? '' : it.artist.substring(0, it.artist.length.clamp(0, 200)),
      'album': it.album.isEmpty ? '' : it.album.substring(0, it.album.length.clamp(0, 200)),
      'provider': it.provider,
      'song_id': it.id,
      'src': it.preview,
      'art': it.art,
      'dur': it.dur.round(),
      'add_to_playlist': addToPlaylist,
    });
    if (r.statusCode != null && r.statusCode! >= 200 && r.statusCode! < 300 && r.data is Map) {
      return Map<String, dynamic>.from((r.data as Map).cast<String, dynamic>());
    }
  } catch (_) {}
  return null;
}

/// 在线搜歌（GET /api/music/search?q=&limit=20；返回 items 与 error 文案）
Future<(List<MusicSearchResult>, String?)> searchOnlineMusic(
    Dio dio, String q) async {
  final r = await dio
      .get('/api/music/search', queryParameters: {'q': q, 'limit': 20});
  final data = (r.data ?? const {}) as Map;
  final items = ((data['items'] ?? const []) as List)
      .whereType<Map>()
      .map((e) => MusicSearchResult.fromJson(e.cast<String, dynamic>()))
      .toList();
  final error = data['error']?.toString();
  return (items, error);
}

Future<void> showSongPicker(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    builder: (_) => const _SongSheet(),
  );
}

class _SongSheet extends ConsumerStatefulWidget {
  const _SongSheet();

  @override
  ConsumerState<_SongSheet> createState() => _SongSheetState();
}

class _SongSheetState extends ConsumerState<_SongSheet> {
  final _q = TextEditingController();
  List<MusicSearchResult> _items = const [];
  String? _error;
  bool _searching = false;
  int _seq = 0;
  AudioPlayer? _previewPlayer;
  int? _previewingIdx;
  StreamSubscription<PlayerState>? _previewSub; // 播完归位订阅
  // 音乐 tab（定版反转补齐：只做选择+发送，歌单管理归条目 6）
  String _tab = 'online';
  List<ChatRecord> _playlist = const [];
  bool _playlistLoading = false;

  @override
  void dispose() {
    _q.dispose();
    _previewSub?.cancel();
    _previewPlayer?.dispose();
    super.dispose();
  }

  /// 音乐：GET /api/records?kind=music（对齐 Web renderSongPane 歌单 tab）
  Future<void> _loadPlaylist() async {
    if (_playlistLoading) return;
    _playlistLoading = true;
    try {
      final dio = await ref.read(dioProvider.future);
      final r = await dio
          .get('/api/records', queryParameters: {'kind': 'music', 'limit': 100});
      final list = ((r.data ?? const []) as List)
          .whereType<Map>()
          .map((e) => ChatRecord.fromJson(e.cast<String, dynamic>()))
          .toList()
        ..sort((a, b) => b.created.compareTo(a.created));
      if (mounted) setState(() { _playlist = list; _playlistLoading = false; });
    } catch (_) {
      if (mounted) setState(() => _playlistLoading = false);
    }
  }

  SongItem _libraryItem(ChatRecord r) {
    final song = r.body.song;
    final media = r.media.where((m) => m.mime.startsWith('audio/')).firstOrNull;
    return SongItem(title: r.body.title.isNotEmpty ? r.body.title : song?.title ?? '',
      artist: song != null && song.artist.isNotEmpty ? song.artist : r.body.content,
      mid: media?.id ?? song?.mid ?? '', src: song?.src ?? '',
      provider: song?.provider ?? '', songId: song?.songId ?? '', art: song?.art ?? '');
  }

  /// 发送歌单里的歌（对齐 Web sendSong body：song{title,artist,mid}）
  Future<void> _sendPlaylistSong(ChatRecord r) async {
    final item = _libraryItem(r);
    _previewPlayer?.dispose();
    _previewPlayer = null;
    final chat = ref.read(chatControllerProvider.notifier);
    Navigator.of(context).pop();
    final title = item.title;
    final artist = item.artist;
    await chat.sendPlaylistSong(
          title: title.isEmpty
              ? '未命名'
              : (title.length > 120 ? title.substring(0, 120) : title),
          artist: artist.length > 200 ? artist.substring(0, 200) : artist,
          mid: item.mid, art: item.art, provider: item.provider, songId: item.songId, src: item.src,
        );
  }

  /// 歌单歌曲试听：mid 走 /media/{mid} preview（带 Cookie）。
  /// 🔴 下载优先（与语音/歌单同款）：downloadAudioToCache 全量 GET（无
  /// Range）→ 本地 → setFilePath——中转线对原生播放器 Range 请求有缺陷。
  /// 🔴 play() 不 await（just_audio 的 Future 在播完才完成——2.1.3 真机
  /// 假失败根因），播完经 playerStateStream 自动归位。
  Future<void> _togglePlaylistPreview(int i, ChatRecord r) async {
    final item = _libraryItem(r);
    if (!item.playable) return;
    if (_previewingIdx == i && _previewPlayer != null) {
      final st = _previewPlayer!.playerState;
      if (st.playing) {
        await _previewPlayer!.pause();
      } else {
        unawaited(_previewPlayer!.play());
      }
      return;
    }
    try {
      final dio = await ref.read(dioProvider.future);
      final file = item.mid.isNotEmpty
          ? await downloadAudioToCache(dio, cacheKey: 'mid_${item.mid}', urlPath: '/media/${item.mid}', query: const {'preview': 'true'})
          : await downloadAudioToCache(dio, cacheKey: 'src_${item.identity.hashCode}', urlPath: '/api/music/stream',
              query: {'u': item.src, 'id': item.songId, 'provider': item.provider});
      if (!mounted) return;
      await ref.read(songPlaybackProvider.notifier).stop();
      if (!mounted) return;
      final player = _previewPlayer ?? AudioPlayer();
      await player.stop().timeout(const Duration(seconds: 3));
      await player.setAudioSource(taggedFileSource(file, MediaItem(
          id: item.identity, title: item.title, artist: item.artist)))
          .timeout(const Duration(seconds: 15));
      _listenPreviewEnd(player);
      _previewPlayer = player;
      setState(() => _previewingIdx = i);
      unawaited(player.play());
    } catch (e) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show('试听失败：$e',
            tone: ChatToastTone.error);
      }
    }
  }

  /// 订阅播完归位（processingState==completed）
  void _listenPreviewEnd(AudioPlayer player) {
    _previewSub?.cancel();
    _previewSub = player.playerStateStream.listen((st) {
      if (st.processingState == ProcessingState.completed && mounted) {
        _previewSub?.cancel();
        setState(() => _previewingIdx = null);
      }
    });
  }

  /// 30 秒试听（单播放器：点另一行切歌；再点当前行暂停）
  Future<void> _togglePreview(int i, MusicSearchResult it) async {
    if (it.preview.isEmpty) return;
    if (_previewingIdx == i && _previewPlayer != null) {
      final st = _previewPlayer!.playerState;
      if (st.playing) {
        await _previewPlayer!.pause();
      } else {
        unawaited(_previewPlayer!.play());
      }
      return;
    }
    try {
      final dio = await ref.read(dioProvider.future);
      final file = await downloadAudioToCache(dio,
          cacheKey: 'src_${it.preview.hashCode}',
          urlPath: '/api/music/stream',
          query: {'u': it.preview});
      if (!mounted) return;
      await ref.read(songPlaybackProvider.notifier).stop();
      if (!mounted) return;
      final player = _previewPlayer ?? AudioPlayer();
      await player.stop().timeout(const Duration(seconds: 3));
      await player.setAudioSource(taggedFileSource(file, MediaItem(
          id: 'src:${it.preview.hashCode}', title: it.title, artist: it.artist)))
          .timeout(const Duration(seconds: 15));
      _listenPreviewEnd(player);
      _previewPlayer = player;
      setState(() => _previewingIdx = i);
      unawaited(player.play());
    } catch (e) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show('试听失败：$e',
            tone: ChatToastTone.error);
      }
    }
  }

  /// 480ms 防抖（对齐 Web runSongSearch 的 debounce）
  void _onQueryChanged(String v) {
    final seq = ++_seq;
    Future.delayed(const Duration(milliseconds: 480), () async {
      if (seq != _seq || !mounted) return;
      await _runSearch();
    });
  }

  Future<void> _runSearch() async {
    final q = _q.text.trim();
    if (q.isEmpty) {
      setState(() { _items = const []; _error = null; });
      return;
    }
    final seq = ++_seq;
    setState(() => _searching = true);
    try {
      final dio = await ref.read(dioProvider.future);
      final (items, error) = await searchOnlineMusic(dio, q);
      if (seq != _seq || !mounted) return;
      setState(() { _items = items; _error = error; _searching = false; });
    } catch (e) {
      if (seq != _seq || !mounted) return;
      setState(() { _error = errorDetail(e); _searching = false; });
    }
  }

  Future<void> _send(MusicSearchResult it) async {
    if (it.preview.isEmpty && it.id.isEmpty) return;
    _previewPlayer?.dispose();
    _previewPlayer = null;
    final title = it.title.isEmpty ? '未命名' : it.title.substring(0, it.title.length.clamp(0, 120));
    final artist = it.artist.isEmpty ? '' : it.artist.substring(0, it.artist.length.clamp(0, 200));
    final chatCtrl = ref.read(chatControllerProvider.notifier);
    final dioFuture = ref.read(dioProvider.future);
    final toast = ref.read(chatToastProvider.notifier);
    Navigator.of(context).pop();
    toast.show('正在下载并加入音乐库…', tone: ChatToastTone.info);
    try {
      final dio = await dioFuture;
      final imported = await importOnlineMusicToLibrary(dio, it, addToPlaylist: true);
      final mid = (imported?['mid'] ?? '').toString();
      if (mid.isNotEmpty) {
        await chatCtrl.sendPlaylistSong(title: title, artist: artist, mid: mid, art: it.art, provider: it.provider, songId: it.id);
        final dedup = imported?['deduplicated'] == true;
        toast.show(dedup ? '已发送（音乐库已有缓存）' : '已发送并自动下载到音乐库',
            tone: ChatToastTone.success);
        return;
      }
    } catch (_) {}
    await chatCtrl.sendOnlineSong(
          provider: it.provider, songId: it.id,
          title: title,
          artist: artist,
          src: it.preview,
          art: it.art,
          dur: it.dur,
        );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final height = MediaQuery.of(context).size.height * 0.66;
    return AppleSheetContainer(
      padding: const EdgeInsets.fromLTRB(0, 0, 0, 8),
      child: SizedBox(
        height: height,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
            child: Row(children: [
              Expanded(
                child: SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'online', label: Text('在线搜歌')),
                    ButtonSegment(value: 'playlist', label: Text('音乐')),
                  ],
                  selected: {_tab},
                  onSelectionChanged: (s) {
                    setState(() => _tab = s.first);
                    if (s.first == 'playlist') _loadPlaylist();
                  },
                ),
              ),
              const SizedBox(width: 8),
              AppleSheetCloseButton(
                onPressed: () => Navigator.of(context).pop(),
              ),
            ]),
          ),
        if (_tab == 'online') ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TextField(
              controller: _q,
              onChanged: _onQueryChanged,
              onSubmitted: (_) => _runSearch(),
              textInputAction: TextInputAction.search,
              decoration: const InputDecoration(
                hintText: '搜歌名或歌手，例如：晚安',
                prefixIcon: Icon(Icons.search_rounded),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(AppRadius.card))),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text('已对接网易云/开源曲库，点选使用后会自动下载保存到音乐库。',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.outline)),
          ),
        ] else
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text('点一首直接发出去，右边的小按钮只在本机试听。',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.outline)),
          ),
        Divider(height: 12, color: theme.colorScheme.outlineVariant),
        Expanded(
            child: _tab == 'online' ? _results(theme) : _playlistList(theme)),
      ]),
      ),
    );
  }

  Widget _results(ThemeData theme) {
    if (_searching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _items.isEmpty) {
      return Center(child: Text(_error!, style: theme.textTheme.bodyMedium));
    }
    if (_q.text.trim().isEmpty) {
      return Center(child: Text('输入歌名或歌手，开始搜。',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.outline)));
    }
    if (_items.isEmpty) {
      return Center(child: Text('没搜到，换个关键词试试。',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.outline)));
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      itemCount: _items.length,
      itemBuilder: (context, i) {
        final it = _items[i];
        final sub = [it.artist, it.album].where((s) => s.isNotEmpty).join(' · ');
        return ListTile(
          leading: _cover(it, theme),
          title: Text(it.title.isEmpty ? '未命名' : it.title,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
              '${sub.isEmpty ? '在线曲目' : sub} · ${it.downloadBadge}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
          onTap: () => _send(it),
          trailing: IconButton(
            tooltip: '试听',
            onPressed:
                it.preview.isEmpty ? null : () => _togglePreview(i, it),
            icon: Icon(_previewingIdx == i
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded),
          ),
        );
      },
    );
  }

  Widget _playlistList(ThemeData theme) {
    if (_playlistLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_playlist.isEmpty) {
      return Center(
        child: Text('音乐库还空着。去「我们 → 音乐」添加歌曲，或用上面的「在线搜歌」直接发一首。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: theme.colorScheme.outline)),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      itemCount: _playlist.length,
      itemBuilder: (context, i) {
        final r = _playlist[i];
        final item = _libraryItem(r);
        final title = item.title;
        final sub = item.artist;
        return ListTile(
          leading: _noteIcon(theme),
          title: Text(title.isEmpty ? '未命名' : title,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
              sub.isEmpty
                  ? (item.playable ? '你们放进来的音频' : '没配音频文件')
                  : sub,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          onTap: !item.playable ? null : () => _sendPlaylistSong(r),
          trailing: IconButton(
            tooltip: '试听',
            onPressed: !item.playable ? null : () => _togglePlaylistPreview(i, r),
            icon: Icon(_previewingIdx == i
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded),
          ),
        );
      },
    );
  }

  Widget _cover(MusicSearchResult it, ThemeData theme) {
    final base = ref.watch(chatBaseProvider).value;
    if (base == null || it.art.isEmpty) return _noteIcon(theme);
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: CachedNetworkImage(
        imageUrl: musicStreamUrl(base, it.art),
        httpHeaders: headers,
        width: 46, height: 46, fit: BoxFit.cover,
        placeholder: (_, _) => _noteIcon(theme),
        errorWidget: (_, _, _) => _noteIcon(theme),
      ),
    );
  }

  Widget _noteIcon(ThemeData theme) => Container(
        width: 46, height: 46,
        decoration: BoxDecoration(
            color: theme.colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(8)),
        child: Icon(Icons.music_note_rounded, color: theme.colorScheme.onPrimaryContainer),
      );
}
