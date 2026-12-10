/// 音乐库与播放入口。私聊、时光、音乐页和系统通知共用歌曲引擎。
library;

import 'dart:async';

import 'package:dio/dio.dart' show Dio;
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
    show filledFieldDecoration, showFormSheet;
import 'music_settings_sheet.dart';
import 'together_controller.dart';
import 'tool_pages.dart' show ToolTile, toolFab;

/// 音乐上传允许的扩展名（对齐 Web musicForm：建议 mp3，≤20MB——Web 口径）
const _musicUploadExts = ['mp3', 'm4a', 'wav', 'aac', 'ogg'];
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
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
        title: const Text('音乐'),
        actions: [
          IconButton(
            key: const Key('music-settings-btn'),
            tooltip: '音乐设置',
            onPressed: () => showMusicSettingsSheet(context),
            icon: const Icon(Icons.tune_rounded),
          ),
          // 上传本地歌曲（Web musicForm 同构管线：POST /api/media → mid →
          // body.media；决策：与 Web 同构，本轮补齐——返修 2.1.4）
          IconButton(
            tooltip: '上传本地歌曲',
            onPressed: () => _pickAndUpload(),
            icon: const Icon(Icons.upload_rounded),
          ),
        ],
      ),
      // 主题色实心胶囊悬浮钮（2.4.7 乙组，与甲组同源；搜索图标）。
      floatingActionButton: toolFab(
        context,
        tooltip: '搜歌入单',
        onPressed: () => _showSearch(context, ref),
        icon: AppIcons.search,
      ),
      bottomNavigationBar: playback.current == null ? null : const MiniPlayer(),
      body: RefreshIndicator(
        onRefresh: () => ref.read(togetherControllerProvider.notifier).load(),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, Spacing.pageBottom),
          children: [
            if (songs.isNotEmpty) ...[
              TextField(
                key: const Key('music-filter'),
                decoration: filledFieldDecoration(hint:'在音乐库搜索歌名或歌手'),
                onChanged:(value)=>setState(()=>_filter=value.trim().toLowerCase()),
              ),
              Wrap(alignment:WrapAlignment.spaceBetween, crossAxisAlignment:WrapCrossAlignment.center, children:[
                TextButton.icon(onPressed:items.isEmpty?null:()=>_play(items,index:0,open:true),
                  icon:const Icon(Icons.play_circle_fill_rounded),label:Text('播放全部 · ${items.length}')),
                FilterChip(label:const Text('我喜欢'),selected:_favoritesOnly,
                  onSelected:(value)=>setState(()=>_favoritesOnly=value)),
              ]),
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
          MusicCover(item,size:46),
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
  Future<void> _showSearch(BuildContext context, WidgetRef ref) async {
    final queryCtrl = TextEditingController();
    final results = <Map<String, String>>[];
    var searching = false;
    String? tip;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      shape: const RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(AppRadius.xl))),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: EdgeInsets.only(
              left: 16,
              right: 16,
              top: 12,
              bottom: MediaQuery.of(sheetCtx).viewInsets.bottom + 12),
          child: Column(mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Center(
              child: Container(
                width: 38,
                height: 4.5,
                margin: const EdgeInsets.only(bottom: 10),
                decoration: BoxDecoration(
                  color: Theme.of(sheetCtx)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.22),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
            Row(children: [
              Expanded(
                  child: Text('搜歌入单',
                      style: Theme.of(sheetCtx)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700))),
              AppleSheetCloseButton(
                onPressed: () => Navigator.of(sheetCtx).pop(),
              ),
            ]),
            const SizedBox(height: 10),
            TextField(
              controller: queryCtrl,
              autofocus: true,
              decoration: filledFieldDecoration(hint: '歌名或歌手'),
              onSubmitted: (_) async {
                final q = queryCtrl.text.trim();
                if (q.isEmpty || searching) return;
                setSheetState(() {
                  searching = true;
                  tip = null;
                });
                try {
                  final dio = await ref.read(api.dioProvider.future);
                  final r = await dio.get('/api/music/search',
                      queryParameters: {'q': q, 'limit': 20});
                  results
                    ..clear()
                    ..addAll([
                      for (final e in ((r.data as Map)['items'] ?? []) as List)
                        if (e is Map)
                          {
                            for (final k in ['id', 'provider', 'title', 'artist', 'album',
                                  'preview', 'art', 'dur', 'vip', 'downloadable', 'in_library'])
                              if (e[k] != null) k: e[k].toString(),
                          },
                    ]);
                  tip = results.isEmpty ? '没搜到，换个关键词试试。' : null;
                } catch (e) {
                  tip = '搜索失败：$e';
                }
                if (sheetCtx.mounted) setSheetState(() => searching = false);
              },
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
                              final inLib = it['in_library'] == 'true';
                              final dl = it['downloadable'] != 'false';
                              final vip = it['vip'] == 'true';
                              final tag = inLib
                                  ? '已在库'
                                  : (dl ? '可下载' : (vip ? 'VIP(需配置)' : '仅试听'));
                              return artist.isEmpty ? tag : '$artist · $tag';
                            }(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        trailing: IconButton(
                          tooltip: '加入歌单',
                          icon: const Icon(Icons.playlist_add_rounded),
                          onPressed: () async {
                            final title = (it['title'] ?? '').toString();
                            final artist = (it['artist'] ?? '').toString();
                            final toast = ref.read(chatToastProvider.notifier);
                            toast.show('正在下载「$title」到音乐库…',
                                tone: ChatToastTone.info);
                            try {
                              final dio = await ref.read(api.dioProvider.future);
                              final r = await dio.post('/api/music/import', data: {
                                'title': title,
                                'artist': artist,
                                'album': (it['album'] ?? '').toString(),
                                'provider': (it['provider'] ?? 'netease').toString(),
                                'song_id': (it['id'] ?? '').toString(),
                                'src': (it['preview'] ?? '').toString(),
                                'art': (it['art'] ?? '').toString(),
                                'dur': int.tryParse(it['dur'] ?? '') ?? 0,
                                'add_to_playlist': true,
                              });
                              if (r.statusCode != null &&
                                  r.statusCode! >= 200 &&
                                  r.statusCode! < 300 &&
                                  r.data is Map &&
                                  ((r.data as Map)['mid'] ?? '').toString().isNotEmpty) {
                                await ref.read(togetherControllerProvider.notifier).load();
                                if (!sheetCtx.mounted) return;
                                final dedup = (r.data as Map)['deduplicated'] == true;
                                toast.show(dedup ? '音乐库已有这首歌' : '已自动下载到音乐库',
                                    tone: ChatToastTone.success);
                                Navigator.of(sheetCtx).pop();
                                return;
                              }
                            } catch (_) {}
                            final err = await ref
                                .read(togetherControllerProvider.notifier)
                                .add('music', {
                              'title': title,
                              'content': artist,
                              'song': {
                                'title': title,
                                'artist': artist,
                                'provider': (it['provider'] ?? 'netease').toString(),
                                'song_id': (it['id'] ?? '').toString(),
                                'src': (it['preview'] ?? '').toString(),
                                'art': (it['art'] ?? '').toString(),
                                'dur': int.tryParse(it['dur'] ?? '') ?? 0,
                              },
                            });
                            if (!sheetCtx.mounted) return;
                            toast.show(
                                err == null ? '已加入音乐库（后台下载中）' : '添加失败：$err',
                                tone: err == null
                                    ? ChatToastTone.success
                                    : ChatToastTone.error);
                            if (err == null) Navigator.of(sheetCtx).pop();
                          },
                        ),
                      ),
                ]),
              ),
            ),
          ]),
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
    final formKey = GlobalKey<FormState>();
    // 2.4.1 通则 A：底部表单 sheet。
    await showFormSheet(
      context,
      title: '编辑这首歌',
      saveLabel: '保存',
      cancelLabel: '取消',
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
          if (b['song'] is Map) 'song': {
            ...b['song'] as Map,
            'title': titleCtrl.text.trim(),
            'artist': contentCtrl.text.trim(),
          },
        });
        if (!context.mounted) return false;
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
