library;

import 'dart:async';
import 'dart:convert';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:crypto/crypto.dart';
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
import '../together/music_settings_sheet.dart' show musicSources;
import 'chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../../core/api/json_number.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/liquid_glass.dart';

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
        dur: jsonNumber(j['dur'])?.toDouble() ?? 0,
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
    final r = await dio.post(
      '/api/music/import',
      options: Options(receiveTimeout: const Duration(seconds: 90)),
      data: {
        'title': it.title.isEmpty ? '未命名' : it.title.substring(0, it.title.length.clamp(0, 120)),
        'artist': it.artist.isEmpty ? '' : it.artist.substring(0, it.artist.length.clamp(0, 200)),
        'album': it.album.isEmpty ? '' : it.album.substring(0, it.album.length.clamp(0, 200)),
        'provider': it.provider,
        'song_id': it.id,
        'src': it.preview,
        'art': it.art,
        'dur': it.dur.round(),
        'add_to_playlist': addToPlaylist,
      },
    );
    if (r.statusCode != null && r.statusCode! >= 200 && r.statusCode! < 300 && r.data is Map) {
      return Map<String, dynamic>.from((r.data as Map).cast<String, dynamic>());
    }
  } catch (_) {}
  return null;
}

/// 在线搜歌（GET /api/music/search?q=&limit=20[&source=]；返回 items 与 error 文案）
Future<(List<MusicSearchResult>, String?)> searchOnlineMusic(
    Dio dio, String q, {String source = ''}) async {
  final r = await dio.get('/api/music/search', queryParameters: {
    'q': q,
    'limit': 20,
    if (source.isNotEmpty) 'source': source,
  });
  final data = readPayload<Map>(r);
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
  Timer? _debounce;
  int _previewSeq = 0;
  String? _playlistError;
  AudioPlayer? _previewPlayer;
  int? _previewingIdx;
  bool _previewPlaying = false;
  StreamSubscription<PlayerState>? _previewSub; // 播完归位订阅
  // 音乐 tab（定版反转补齐：只做选择+发送，歌单管理归条目 6）
  String _tab = 'online';
  String _source = '';
  List<ChatRecord> _playlist = const [];
  bool _playlistLoading = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _q.dispose();
    _releasePreview();
    super.dispose();
  }

  /// 音乐：GET /api/records?kind=music（对齐 Web renderSongPane 歌单 tab）
  Future<void> _loadPlaylist() async {
    if (_playlistLoading) return;
    setState(() {
      _playlistLoading = true;
      _playlistError = null;
    });
    try {
      final dio = await ref.read(dioProvider.future);
      final r = await allRecordPages(dio,
          queryParameters: {'kind': 'music', 'limit': 100});
      final list = readPayload<List>(r)
          .whereType<Map>()
          .map((e) => ChatRecord.fromJson(e.cast<String, dynamic>()))
          .toList()
        ..sort((a, b) => b.created.compareTo(a.created));
      if (mounted) setState(() { _playlist = list; _playlistLoading = false; });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _playlistLoading = false;
        _playlistError = errorDetail(e);
      });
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
    _releasePreview();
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

  void _releasePreview() {
    _previewSeq++;
    _previewingIdx = null;
    _previewPlaying = false;
    _previewSub?.cancel();
    _previewSub = null;
    unawaited(_previewPlayer?.dispose());
    _previewPlayer = null;
  }

  Future<void> _togglePlaylistPreview(int i, ChatRecord r) async {
    final item = _libraryItem(r);
    if (!item.playable) return;
    final key = sha256.convert(utf8.encode(jsonEncode([
      item.provider, item.songId, item.title, item.artist, item.src,
    ])));
    await _preview(i, item.identity, item.title, item.artist,
      (dio) => item.mid.isNotEmpty
          ? downloadAudioToCache(dio, cacheKey: 'mid_${item.mid}', urlPath: '/media/${item.mid}',
              query: const {'preview': 'true'}, revalidateInBackground: true)
          : downloadAudioToCache(dio, cacheKey: 'src3_$key', urlPath: '/api/music/stream',
              query: {
                'u': item.src,
                if (item.songId.isNotEmpty) 'id': item.songId,
                if (item.provider.isNotEmpty) 'provider': item.provider,
                if (item.title.isNotEmpty) 'title': item.title,
                if (item.artist.isNotEmpty) 'artist': item.artist,
              }));
  }

  Future<void> _togglePreview(int i, MusicSearchResult it) {
    final key = sha256.convert(utf8.encode(jsonEncode([
      it.provider, it.id, it.title, it.artist, it.preview,
    ])));
    return _preview(i, 'src:$key', it.title, it.artist,
        (dio) => downloadAudioToCache(dio,
          cacheKey: 'src3_$key',
          urlPath: '/api/music/stream',
          query: {
            'u': it.preview,
            if (it.id.isNotEmpty) ...{'id': it.id, 'provider': it.provider},
            if (it.title.isNotEmpty) 'title': it.title,
            if (it.artist.isNotEmpty) 'artist': it.artist,
          }));
  }

  // 下载、切换音频焦点和解码都可能晚于下一次点选。
  Future<void> _preview(int i, String id, String title, String artist,
      Future<String> Function(Dio) download) async {
    final previous = _previewPlayer;
    if (_previewingIdx == i && previous != null) {
      if (previous.playing) {
        await previous.pause();
      } else {
        unawaited(_play(previous, _previewSeq));
      }
      return;
    }
    setState(_releasePreview);
    final request = _previewSeq;
    bool current() => mounted && request == _previewSeq;
    try {
      final dio = await ref.read(dioProvider.future);
      if (!current()) return;
      final file = await download(dio);
      if (!current()) return;
      await ref.read(songPlaybackProvider.notifier).stop();
      if (!current()) return;
      final player = AudioPlayer();
      _previewPlayer = player;
      await player.setAudioSource(taggedFileSource(file, MediaItem(
          id: id, title: title, artist: artist)))
          .timeout(const Duration(seconds: 15));
      if (!current()) return;
      _previewSub = player.playerStateStream.listen((st) {
        if (!current()) return;
        if (st.processingState == ProcessingState.completed) {
          setState(_releasePreview);
        } else if (_previewingIdx == i && st.playing != _previewPlaying) {
          setState(() => _previewPlaying = st.playing);
        }
      });
      setState(() {
        _previewingIdx = i;
        _previewPlaying = true;
      });
      unawaited(_play(player, request));
    } catch (e) {
      if (!current()) return;
      setState(_releasePreview);
      ref.read(chatToastProvider.notifier).show('试听失败：$e',
          tone: ChatToastTone.error);
    }
  }

  // play() 的 Future 到播放结束才完成，单独处理异步失败。
  Future<void> _play(AudioPlayer player, int request) async {
    try {
      await player.play();
    } catch (e) {
      if (!mounted || request != _previewSeq) return;
      setState(_releasePreview);
      ref.read(chatToastProvider.notifier).show('试听失败：$e',
          tone: ChatToastTone.error);
    }
  }

  void _onQueryChanged(String v) {
    _debounce?.cancel();
    ++_seq;
    setState(() {
      _releasePreview();
      _items = const [];
      _error = null;
      _searching = v.trim().isNotEmpty;
    });
    if (_searching) {
      _debounce = Timer(const Duration(milliseconds: 480), _runSearch);
    }
  }

  Future<void> _runSearch() async {
    _debounce?.cancel();
    final q = _q.text.trim();
    if (q.isEmpty) {
      _onQueryChanged('');
      return;
    }
    final seq = ++_seq;
    setState(() {
      if (_tab == 'online') _releasePreview();
      _searching = true;
    });
    try {
      final dio = await ref.read(dioProvider.future);
      if (seq != _seq || !mounted) return;
      final (items, error) = await searchOnlineMusic(dio, q, source: _source);
      if (seq != _seq || !mounted) return;
      setState(() { _items = items; _error = error; _searching = false; });
    } catch (e) {
      if (seq != _seq || !mounted) return;
      setState(() { _items = const []; _error = errorDetail(e); _searching = false; });
    }
  }

  Future<void> _send(MusicSearchResult it) async {
    if (it.preview.isEmpty && it.id.isEmpty) return;
    _releasePreview();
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
    final compact = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom < 285;
    return AppleSheetContainer(
      showHandle: !compact,
      padding: const EdgeInsets.fromLTRB(0, 0, 0, 8),
      child: SizedBox(
        height: height,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
            child: Row(children: [
              Expanded(
                child: LiquidPillSegmented<String>(
                  expand: true,
                  segments: const [
                    LiquidPillSegment(value: 'online', label: '在线搜歌'),
                    LiquidPillSegment(value: 'playlist', label: '音乐'),
                  ],
                  selected: _tab,
                  onChanged: (tab) {
                    if (tab == _tab) return;
                    FocusScope.of(context).unfocus();
                    _releasePreview();
                    setState(() => _tab = tab);
                    if (tab == 'playlist') _loadPlaylist();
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
              ),
            ),
          ),
          if (!compact) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final entry in const {'': '默认', ...musicSources}.entries)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        label: Text(entry.value),
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        selected: _source == entry.key,
                        onSelected: (_) {
                          if (_source == entry.key) return;
                          setState(() => _source = entry.key);
                          if (_q.text.trim().isNotEmpty) _runSearch();
                        },
                      ),
                    ),
                ]),
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text('已对接网易云/酷我/酷狗曲库，点选使用后会自动下载保存到音乐库。',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            ),
          ],
        ] else if (!compact)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text('点一首直接发出去，右边的小按钮只在本机试听。',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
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
      return SingleChildScrollView(child: RefreshErrorRow(detail: _error!, onRetry: _runSearch));
    }
    if (_q.text.trim().isEmpty) {
      return Center(child: Text('输入歌名或歌手，开始搜。',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)));
    }
    if (_items.isEmpty) {
      return Center(child: Text('没搜到，换个关键词试试。',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)));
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
                it.preview.isEmpty && it.id.isEmpty ? null : () => _togglePreview(i, it),
            icon: Icon(_previewPlaying && _previewingIdx == i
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
    if (_playlistError != null) {
      return SingleChildScrollView(child: RefreshErrorRow(detail: _playlistError!, onRetry: _loadPlaylist));
    }
    if (_playlist.isEmpty) {
      return Center(
        child: Text('音乐库还空着。去「我们 → 音乐」添加歌曲，或用上面的「在线搜歌」直接发一首。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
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
            icon: Icon(_previewPlaying && _previewingIdx == i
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
        memCacheWidth: (46 * MediaQuery.devicePixelRatioOf(context)).ceil(),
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
