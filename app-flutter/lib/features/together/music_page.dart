/// 音乐库与播放入口。私聊、时光、音乐页和系统通知共用歌曲引擎。
library;

import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import 'dart:async';

import 'package:dio/dio.dart' show Dio, Options;
import 'package:shared_preferences/shared_preferences.dart';
import '../auth/auth_state.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/audio/music_lyrics.dart';
import '../../core/audio/song_playback.dart' show SongItem, songPlaybackProvider;
import 'music_player.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_media.dart'
    show
        MediaValidationError,
        clearSongCache,
        uploadChatMedia,
        validateUploadFile;
import '../../core/together/together_data.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/empty_view.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/progress.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart'
    show OwnedDisposables, filledFieldDecoration, showFormSheet;
import 'music_settings_sheet.dart';
import 'together_controller.dart';
import 'tool_pages.dart' show ToolTile, toolFab;

part 'music_repair.dart';

/// 音乐上传允许的扩展名（对齐 Web musicForm：建议 mp3，≤20MB——Web 口径）
const _musicUploadExts = ['mp3', 'm4a', 'wav', 'aac', 'ogg', 'flac'];
const _musicUploadMaxBytes = 20 * 1024 * 1024;

SongItem librarySong(TogetherRecord record) {
  final body = record.body;
  final raw = body['song'];
  final song = raw is Map ? raw : const {};
  String value(Object? raw) => raw?.toString().trim() ?? '';
  final title = value(body['title']).isNotEmpty ? value(body['title']) : value(song['title']);
  final artist = value(song['artist']);
  return SongItem(
    recordId: record.id,
    lyrics: value(body['lyrics']),
    title: title.isEmpty ? '未命名' : title,
    artist: artist.isEmpty ? value(body['content']) : artist,
    mid: record.audioMid.isNotEmpty ? record.audioMid : value(song['mid']),
    src: value(song['src']),
    art: value(song['art']),
    provider: value(song['provider']),
    songId: value(song['song_id'] ?? song['id']),
  );
}

class MusicPage extends ConsumerStatefulWidget {
  const MusicPage({super.key});
  @override
  ConsumerState<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends ConsumerState<MusicPage> {
  String _filter = '';
  bool _favoritesOnly = false;
  bool _preparing = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(togetherControllerProvider.notifier).bootstrap());
  }

  Future<void> _play(List<SongItem> items, {required int index, bool open = false}) async {
    final engine = ref.read(songPlaybackProvider.notifier);
    final current = ref.read(songPlaybackProvider);
    if (current.queueMode && current.current?.recordId == items[index].recordId &&
        current.items.length == items.length &&
        current.items.indexed.every((e) => e.$2.recordId == items[e.$1].recordId && e.$2.sameAs(items[e.$1]))) {
      if (!open || !current.playing) await engine.toggle();
      if (open && mounted) unawaited(openMusicPlayer(context));
      return;
    }
    final pending = engine.playQueue(items, index);
    if (open && ref.read(songPlaybackProvider).current?.recordId == items[index].recordId) {
      unawaited(openMusicPlayer(context));
    }
    final err = await pending;
    if (err != null && mounted) {
      ref.read(chatToastProvider.notifier).show(err, tone: ChatToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(togetherControllerProvider);
    final playback = ref.watch(songPlaybackProvider);
    final favorites = ref.watch(musicFavoritesProvider(musicUser(ref))).value ?? const <String>{};
    final songs = ref.read(togetherControllerProvider.notifier).recordsOf('music');
    final visible = [
      for (final r in songs) (r, librarySong(r)),
    ].where((pair) {
      final item = pair.$2;
      return (!_favoritesOnly || favorites.contains(item.identity)) &&
          [item.title, item.artist].any((value) => value.toLowerCase().contains(_filter));
    }).toList();
    final items = [for (final pair in visible) if (pair.$2.playable) pair.$2];
    final indices = {for (final (i,item) in items.indexed) item.recordId: i};

    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '音乐',
        actions: [
          WebTopIconButton(
            key: const Key('music-settings-btn'),
            tooltip: '音乐设置',
            onPressed: () => showMusicSettingsSheet(context),
            icon: Icons.tune_rounded,
          ),
          const SizedBox(width: ChromeMetrics.topBtnGap),
          // 上传本地歌曲（Web musicForm 同构管线：POST /api/media → mid →
          // body.media；决策：与 Web 同构，本轮补齐——返修 2.1.4）
          WebTopIconButton(
            tooltip: '上传本地歌曲',
            onPressed: () => _pickAndUpload(),
            icon: Icons.upload_rounded,
          ),
        ],
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SafeArea(
            top: false,
            bottom: playback.current == null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
              child: SizedBox(
                width: double.infinity,
                child: toolFab(
                  context,
                  tooltip: '搜歌入单',
                  onPressed: () => _showSearch(context, ref),
                  icon: AppIcons.search,
                ),
              ),
            ),
          ),
          if (playback.current != null) const MiniPlayer(),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => ref.read(togetherControllerProvider.notifier).load(),
        edgeOffset: glassPageTopInset(context),
        child: ListView(
          padding: EdgeInsets.fromLTRB(
              16,
              glassPageTopInset(context) + 8,
              16,
              Spacing.pageBottom),
          children: [
            if (songs.isNotEmpty) ...[
              TextField(
                key: const Key('music-filter'),
                decoration: filledFieldDecoration(
                  hint: '在音乐库搜索歌名或歌手',
                ).copyWith(
                  prefixIcon: const Icon(AppIcons.search, size: 20),
                ),
                onChanged: (value) =>
                    setState(() => _filter = value.trim().toLowerCase()),
              ),
              const SizedBox(height: 10),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 6,
                children: [
                  TextButton.icon(
                    onPressed:
                        items.isEmpty ? null : () => _play(items, index: 0, open: true),
                    icon: const Icon(Icons.play_circle_fill_rounded),
                    label: Text('播放全部 · ${items.length}'),
                  ),
                  FilterChip(
                    avatar: Icon(
                      _favoritesOnly
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      size: 16,
                      color: _favoritesOnly
                          ? Theme.of(context).colorScheme.primary
                          : Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    label: const Text('我喜欢'),
                    selected: _favoritesOnly,
                    showCheckmark: false,
                    backgroundColor: Theme.of(context).brightness == Brightness.dark
                        ? Colors.white.withValues(alpha: 0.14)
                        : Colors.white.withValues(alpha: 0.56),
                    selectedColor: Theme.of(context)
                        .colorScheme
                        .primaryContainer
                        .withValues(alpha: 0.85),
                    side: BorderSide(
                      color: _favoritesOnly
                          ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.55)
                          : Colors.white.withValues(
                              alpha: Theme.of(context).brightness == Brightness.dark
                                  ? 0.28
                                  : 0.82,
                            ),
                    ),
                    onSelected: (value) =>
                        setState(() => _favoritesOnly = value),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (visible.isEmpty) Padding(padding:const EdgeInsets.all(24),child:Center(
                child:Text(_favoritesOnly && _filter.isEmpty?'点歌曲旁的爱心，收藏到这里':'没有匹配的歌曲'))),
            ],
            if (st.loading && songs.isEmpty)
              const AppProgress()
            else if (songs.isEmpty && st.error != null)
              Center(
                child: AppErrorView(
                  detail: st.error!,
                  onRetry: () =>
                      ref.read(togetherControllerProvider.notifier).load(),
                ),
              )
            else if (songs.isEmpty)
              AppEmptyView(
                icon: AppIcons.music,
                title: '还没有歌',
                hint: '去放一首属于你们的第一首。',
              )
            else
              for (final (record, item) in visible)
                ToolTile(
                  key: ValueKey(record.id),
                  record: record,
                  onEdit: () => _showEditMeta(context, ref, record),
                  extraActions: {
                    if (item.songId.isNotEmpty || item.src.isNotEmpty)
                      '重新下载': () => _repair(record, online: Map<String, dynamic>.from(record.body['song'])),
                    '更换音源': () => _showSearch(context, ref, replace: record),
                    '替换本地文件': () => _repair(record),
                    '歌曲文件信息': () => _fileInfo(record),
                  },
                  child: _songBody(item, items, indices[item.recordId]),
                ),
            if (st.error != null && songs.isNotEmpty) ...[
              const SizedBox(height: 10),
              // 已出列表后的局部刷新失败维持行内错误文本
              AppErrorText(st.error!),
            ],
          ],
        ),
      ),
      ),
    );
  }

  Widget _songBody(SongItem item, List<SongItem> items, int? index) {
    final theme = Theme.of(context);
    final playback = ref.read(songPlaybackProvider);
    final current = playback.current;
    final selected = current != null && (current.recordId.isNotEmpty ?
        current.recordId == item.recordId : current.sameAs(item));
    final loading = selected && playback.loading;
    final playing = selected && playback.playing;
    return Row(children:[
      Expanded(child: InkWell(
        onTap: index == null ? null : () => _play(items,index:index,open:true),
        child: Row(children:[
          MusicCover(item,size:48),
          const SizedBox(width:Spacing.sm),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(item.title,maxLines:2,overflow:TextOverflow.ellipsis,
              style:AppType.title(theme).copyWith(color:selected?theme.colorScheme.primary:null)),
            Text(index==null?'这首歌还没有音频文件。':
              [if(item.artist.isNotEmpty)item.artist, if(item.mid.isEmpty)'在线音源' else if(item.artist.isEmpty)'本地音乐'].join(' · '),
              maxLines:1,overflow:TextOverflow.ellipsis,style:AppType.caption(theme)),
          ])),
        ]),
      )),
      if(index!=null)...[
        MusicFavorite(item),
        IconButton(tooltip:loading?'准备中…':playing?'暂停':item.mid.isEmpty?'试听':'播放',
          onPressed:loading?null:()=>_play(items,index:index),
          icon:loading?const SizedBox.square(dimension:18,child:CircularProgressIndicator(strokeWidth:2)):
            Icon(playing?Icons.pause_circle_rounded:Icons.play_circle_rounded,size:30,color:theme.colorScheme.primary)),
      ],
    ]);
  }

  /// 选本地音频 → 上传 → 建记录（body.media=[mid]，Web musicForm 同构）。
  Future<void> _pickAndUpload() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: _musicUploadExts,
        withData: true,
      );
      final file = picked?.files.single;
      if (file == null) return; // 取消
      final bytes = file.bytes;
      if (bytes == null) {
        if (!mounted) return;
        ref.read(chatToastProvider.notifier).show('读取文件失败',
            tone: ChatToastTone.error);
        return;
      }
      if (!mounted) return;
      await _uploadAndCreate(file.name, bytes);
    } catch (e) {
      if (!mounted) return;
      ref.read(chatToastProvider.notifier).show('选择文件失败：$e',
          tone: ChatToastTone.error);
    }
  }

  /// 选定文件后的上传建单流程：本地预检 → 弹表单确认歌名 → [uploadMusicToPlaylist]。
  Future<void> _uploadAndCreate(String filename, List<int> bytes) async {
    final precheck = validateUploadFile(filename, bytes.length);
    if (precheck != null) {
      ref.read(chatToastProvider.notifier).show(precheck,
          tone: ChatToastTone.error);
      return;
    }
    if (bytes.length > _musicUploadMaxBytes) {
      ref.read(chatToastProvider.notifier).show('音频超过 20 MB，换个小一点的吧',
          tone: ChatToastTone.error);
      return;
    }
    if (!mounted) return;
    // 弹表单确认歌名/想说的话（歌名预填文件名去扩展）
    final defaultTitle = filename.replaceAll(RegExp(r'\.[^.]+$'), '');
    final titleCtrl = TextEditingController(text: defaultTitle);
    final contentCtrl = TextEditingController();
    final formKey = GlobalKey<FormState>();
    // 2.4.1 通则 A：底部表单 sheet。
    await showFormSheet(
      context,
      title: '上传本地歌曲',
      saveLabel: '上传到音乐库',
      cancelLabel: '取消',
      disposables: [titleCtrl, contentCtrl],
      builder: (_) => Form(
        key: formKey,
        child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('已选：$filename（${(bytes.length / 1024 / 1024).toStringAsFixed(1)} MB）',
              style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('歌名', style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: titleCtrl,
              maxLength: 120,
              decoration: filledFieldDecoration(counterText: ''),
              validator: (v) =>
                  (v ?? '').trim().isEmpty ? '歌名不能为空' : null,
            ),
          ]),
          const SizedBox(height: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('歌手，或者想说的话',
                style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: contentCtrl,
              maxLength: 200,
              decoration: filledFieldDecoration(counterText: ''),
            ),
          ]),
        ]),
      ),
      onSave: (closeOk, _) {},
      // 2.4.10：保存走三连变（上传中弹层保持打开）。
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        return await uploadMusicToPlaylist(ProviderScope.containerOf(context),
            filename: filename, bytes: bytes, title: titleCtrl.text.trim(),
            content: contentCtrl.text.trim());
      },
    );
  }

  /// 搜索入单：GET /api/music/search?q=&limit=20（服务端缓存 10 分钟，main.py:1780）。
  /// 返回 items: {title, artist, album, preview, art, dur}。
  /// 加入歌单 = POST /api/records kind=music，body 带 song 字段（clean_body
  /// permitted 含 song，main.py:949-973 会校验并归一化 src/art 白名单）。
  /// 2.4.1 通则 A：搜索选择器同套底部 sheet 外壳（抓手+标题+关闭圆钮；
  /// 无玻璃栏——结果即选即加入，加入成功自动关 sheet）。
  Future<void> _showSearch(BuildContext context, WidgetRef ref, {TogetherRecord? replace}) async {
    final queryCtrl = TextEditingController(text: replace == null ? '' : librarySong(replace).title);
    final results = <Map<String, String>>[];
    var searching = false;
    String? tip;

    var source = '';
    var sequence = 0;
    Future<void> search(BuildContext sheet, StateSetter update) async {
      final request = ++sequence;
      final q = queryCtrl.text.trim();
      final selected = source;
      update(() {
        searching = q.isNotEmpty;
        results.clear();
        tip = null;
      });
      if (!searching) return;
      try {
        final dio = await ref.read(api.dioProvider.future);
        final r = await dio.get('/api/music/search', queryParameters: {
          'q': q, 'limit': 20, if (selected.isNotEmpty) 'source': selected,
        });
        if (!sheet.mounted || request != sequence) return;
        final data = api.readPayload<Map>(r);
        final actual = data['provider']?.toString() ?? '';
        if (selected.isNotEmpty && actual != selected) {
          tip = '服务器未按所选曲库返回结果，请更新后端。';
        } else {
          for (final row in (data['items'] ?? []) as List) {
            if (row is! Map) continue;
            results.add({
              for (final k in ['id', 'provider', 'title', 'artist', 'album',
                  'preview', 'art', 'dur', 'vip', 'downloadable', 'in_library'])
                if (row[k] != null) k: row[k].toString(),
            });
          }
          if (results.isEmpty) {
            tip = data['error']?.toString() ?? '没搜到，换个关键词试试。';
          }
        }
      } catch (e) {
        if (request == sequence) tip = '搜索失败：${api.errorDetail(e)}';
      } finally {
        if (sheet.mounted && request == sequence) update(() => searching = false);
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => OwnedDisposables(
        disposables: [queryCtrl],
        child: StatefulBuilder(
        builder: (sheetCtx, setSheetState) => AppleSheetContainer(
          title: replace == null ? '搜歌入单' : '更换音源 · ${librarySong(replace).title}',
          onClose: () => Navigator.of(sheetCtx).pop(),
          maxHeightFactor: 0.85,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const SizedBox(height: 4),
            TextField(
              controller: queryCtrl,
              autofocus: true,
              decoration: filledFieldDecoration(hint: '歌名或歌手'),
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => search(sheetCtx, setSheetState),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                for (final entry in const {'': '默认', ...musicSources}.entries)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(entry.value),
                      showCheckmark: false,
                      selected: source == entry.key,
                      onSelected: (_) {
                        source = entry.key;
                        search(sheetCtx, setSheetState);
                      },
                    ),
                  ),
              ]),
            ),
            const SizedBox(height: Spacing.gap),
            Flexible(
              child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (searching)
                    const Padding(
                        padding: EdgeInsets.all(12),
                        child: CircularProgressIndicator()),
                  if (!searching && tip != null)
                    Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(tip!,
                            style:
                                Theme.of(sheetCtx).textTheme.bodySmall)),
                  if (!searching)
                    for (final it in results.take(20))
                      ListTile(
                        dense: true,
                        title: Text((it['title'] ?? '').toString(),
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            () {
                              final artist = (it['artist'] ?? '').toString();
                              final provider = it['provider'] ?? '';
                              final platform = provider.startsWith('lx:')
                                  ? '洛雪 · ${musicSources[provider.split(':').last] ?? provider}'
                                  : musicSources[provider] ?? provider;
                              if (replace != null) {
                                final seconds = int.tryParse(it['dur'] ?? '') ?? 0;
                                return [artist, it['album'] ?? '', platform,
                                  if (seconds > 0) musicTime(Duration(seconds: seconds))]
                                  .where((v) => v.isNotEmpty).join(' · ');
                              }
                              final inLib = it['in_library'] == 'true';
                              final dl = it['downloadable'] != 'false';
                              final vip = it['vip'] == 'true';
                              final tag = inLib
                                  ? '已在库'
                                  : (dl ? '可下载' : (vip ? 'VIP(需配置)' : '仅试听'));
                              return [artist, platform, if (inLib || (!provider.startsWith('lx:') && !{'kuwo', 'kugou'}.contains(provider))) tag]
                                  .where((v) => v.isNotEmpty).join(' · ');
                            }(),
                            maxLines: replace == null ? 1 : 2,
                            overflow: TextOverflow.ellipsis),
                        trailing: IconButton(
                          tooltip: replace == null ? '加入歌单' : '试听此版本',
                          icon: Icon(replace == null ? Icons.playlist_add_rounded : Icons.play_circle_outline),
                          onPressed: () async {
                            final title = (it['title'] ?? '').toString();
                            final artist = (it['artist'] ?? '').toString();
                            if (replace != null) {
                              Navigator.of(sheetCtx).pop();
                              await _repair(replace, online: {...it, 'src': it['preview'], 'song_id': it['id']});
                              return;
                            }
                            final toast = ref.read(chatToastProvider.notifier);
                            // 旧搜索接口只有试听链接，明确作为在线试听加入，不冒充完整下载。
                            if ((it['id'] ?? '').isEmpty && (it['provider'] ?? '').isEmpty &&
                                (it['preview'] ?? '').isNotEmpty) {
                              final err = await ref.read(togetherControllerProvider.notifier).add('music', {
                                'title': title,
                                'content': artist,
                                'song': {
                                  'title': title,
                                  'artist': artist,
                                  'src': it['preview'],
                                  'art': it['art'] ?? '',
                                  'dur': int.tryParse(it['dur'] ?? '') ?? 0,
                                },
                              });
                              if (!sheetCtx.mounted) return;
                              toast.show(err == null ? '已加入在线试听' : '添加失败：$err',
                                  tone: err == null ? ChatToastTone.success : ChatToastTone.error);
                              if (err == null) Navigator.of(sheetCtx).pop();
                              return;
                            }
                            toast.show('正在下载「$title」到音乐库…',
                                tone: ChatToastTone.info);
                            try {
                              final dio = await ref.read(api.dioProvider.future);
                              final r = await dio.post(
                                '/api/music/import',
                                options: Options(receiveTimeout: const Duration(seconds: 90)),
                                data: {
                                  'title': title,
                                  'artist': artist,
                                  'album': (it['album'] ?? '').toString(),
                                  'provider': (it['provider'] ?? 'netease').toString(),
                                  'song_id': (it['id'] ?? '').toString(),
                                  'src': (it['preview'] ?? '').toString(),
                                  'art': (it['art'] ?? '').toString(),
                                  'dur': int.tryParse(it['dur'] ?? '') ?? 0,
                                  'add_to_playlist': true,
                                },
                              );
                              final data = api.readPayload<Map>(r);
                              if ((data['mid'] ?? '').toString().isEmpty) {
                                throw const FormatException('未返回歌曲文件');
                              }
                              await ref.read(togetherControllerProvider.notifier).load();
                              if (!sheetCtx.mounted) return;
                              final dedup = data['deduplicated'] == true;
                              toast.show(dedup ? '音乐库已有这首歌' : '已自动下载到音乐库',
                                  tone: ChatToastTone.success);
                              Navigator.of(sheetCtx).pop();
                            } catch (e) {
                              if (!sheetCtx.mounted) return;
                              toast.show('未能下载：${api.errorDetail(e)}', tone: ChatToastTone.error);
                            }
                          },
                        ),
                      ),
                ]),
              ),
            ),
          ]),
        ),
        ),
      ),
    );
  }

  /// 保留来源 ID、音频和封面，编辑后的歌名与歌手同时写回分享信息。
  Future<void> _showEditMeta(
      BuildContext context, WidgetRef ref, TogetherRecord record) async {
    final b = record.body;
    final titleCtrl = TextEditingController(text: (b['title'] ?? '').toString());
    final contentCtrl = TextEditingController(text: librarySong(record).artist);
    final original = librarySong(record);
    var art = original.art;
    var lyrics = original.lyrics;
    final formKey = GlobalKey<FormState>();
    // 2.4.1 通则 A：底部表单 sheet。
    await showFormSheet(
      context,
      title: '编辑这首歌',
      saveLabel: '保存',
      cancelLabel: '取消',
      disposables: [titleCtrl, contentCtrl],
      builder: (_) => Form(
        key: formKey,
        child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('歌名', style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: titleCtrl,
              maxLength: 120,
              decoration: filledFieldDecoration(counterText: ''),
              validator: (v) => (v ?? '').trim().isEmpty ? '歌名不能为空' : null,
            ),
          ]),
          const SizedBox(height: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('歌手，或者想说的话',
                style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(height: 6),
            TextFormField(
              controller: contentCtrl,
              maxLength: 200,
              decoration: filledFieldDecoration(counterText: ''),
            ),
          ]),
          const SizedBox(height: 12),
          const Text('封面地址（音乐平台图片网址）'),
          TextFormField(initialValue: art, maxLength: 700, onChanged: (v) => art = v.trim(),
            decoration: filledFieldDecoration(counterText: '', hint: '留空移除封面')),
          const SizedBox(height: 12),
          const Text('共享歌词（本机导入的歌词优先）'),
          TextFormField(initialValue: lyrics, maxLength: 30000, minLines: 3, maxLines: 6,
            onChanged: (v) => lyrics = v.trim(),
            decoration: filledFieldDecoration(counterText: '', hint: '粘贴 LRC 或纯文本，留空自动匹配')),
        ]),
      ),
      onSave: (closeOk, _) {},
      // 2.4.10：保存走三连变。
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final err = await ref
            .read(togetherControllerProvider.notifier)
            .edit(record.id, 'music', record.body, {
          'title': titleCtrl.text.trim(),
          'content': contentCtrl.text.trim(),
          'lyrics': lyrics,
          if (b['song'] is Map || original.mid.isNotEmpty) 'song': {
            if (b['song'] is Map) ...b['song'] as Map,
            'mid': original.mid,
            'art': art,
            'title': titleCtrl.text.trim(),
            'artist': contentCtrl.text.trim(),
          },
        });
        if (!context.mounted) return false;
        if (err == null && ref.read(songPlaybackProvider).current?.sameAs(original) == true) {
          await ref.read(songPlaybackProvider.notifier).stop();
          if (!context.mounted) return false;
        }
        ref.read(chatToastProvider.notifier).show(
            err == null ? '已保存' : '保存失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
  }
}

/// 选定文件后的上传建单（公开以便单测；_pickAndUpload 的表单确认后调这里）：
/// POST /api/media（multipart，App 与 Web 同构管线）→ mid →
/// POST /api/records kind=music body.media=[mid]。
/// 🔴 单测注意：Dio multipart POST 在 FakeAsync 测试环境会挂起（套件从未
/// 测过该路径），测试须以 [upload] 桩替换真实管线；真实管线=uploadChatMedia
/// （与聊天上传同构、真机已验证）。
Future<bool> uploadMusicToPlaylist(
    ProviderContainer container,
    {required String filename,
    required List<int> bytes,
    required String title,
    required String content,
    Future<String> Function(Dio dio, String filename, List<int> bytes)? upload}) async {
  container.read(chatToastProvider.notifier).show('正在上传…',
      tone: ChatToastTone.info);
  final dio = await container.read(api.dioProvider.future);
  try {
    final mid = await (upload ?? uploadChatMedia)(dio, filename, bytes);
    final err = await container
        .read(togetherControllerProvider.notifier)
        .add('music', {
      'title': title,
      'content': content,
      'media': [mid],
    });
    container.read(chatToastProvider.notifier).show(
        err == null ? '已加入音乐库' : '添加失败：$err',
        tone: err == null ? ChatToastTone.success : ChatToastTone.error);
    return err == null;
  } catch (e) {
    // 段 A：上传 4xx（detail 原文）以 MediaValidationError 抛出，直通呈现；
    // 其余（5xx / 网络层）走 errorDetail 兜底，不裸 `$e` 打印异常对象
    final msg = e is MediaValidationError ? e.message : api.errorDetail(e);
    container.read(chatToastProvider.notifier).show('上传失败：$msg',
        tone: ChatToastTone.error);
    return false;
  }
}
