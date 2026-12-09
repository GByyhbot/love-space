/// 共同歌单（条目 6 · 段 D，kind=music，定案：只试听）：
/// 列表（在线歌 body.song / 本地音频 media 附件两种形态都渲染）+ 搜索入单
/// + 本地音频上传（与 Web musicForm 同构管线，返修 2.1.4 补齐）。
/// 🔴 试听走**下载优先**（语音同款）：downloadAudioToCache 全量 GET（无 Range）
/// → 本地缓存文件 → setFilePath 播本地——中转线（iepose）对原生播放器 Range
/// 请求有已知缺陷（语音栽过），绝不 setUrl 拉远程流。
/// 🔴 play() 的 Future 在整段音频播完才完成（just_audio 契约）——绝不当
/// 「开始播放」的完成信号 await；播放态以 playerStateStream 为准
/// （2.1.3 真机假失败根因：8s 守卫误杀 30 秒试听）。
/// 播放呈现：底部控制条（歌名/播放暂停/停止/进度），播完或离页自动收起。
library;

import 'dart:async';

import 'package:dio/dio.dart' show Dio;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import '../../core/audio/song_playback.dart' show SongItem, songPlaybackProvider;
import '../../core/chat/chat_models.dart' show ChatSong;

import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_media.dart'
    show
        MediaValidationError,
        chatBaseProvider,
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
import '../auth/auth_state.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart'
    show filledFieldDecoration, showFormSheet;
import 'music_settings_sheet.dart';
import 'together_controller.dart';
import 'tool_pages.dart' show ToolTile, toolFab;

/// 音乐上传允许的扩展名（对齐 Web musicForm：建议 mp3，≤20MB——Web 口径）
const _musicUploadExts = ['mp3', 'm4a', 'wav', 'aac', 'ogg'];
const _musicUploadMaxBytes = 20 * 1024 * 1024;

/// 底部播放条元数据
class _PreviewMeta {
  const _PreviewMeta({required this.key, required this.title, required this.artist});
  final String key;
  final String title;
  final String artist;
}

class MusicPage extends ConsumerStatefulWidget {
  const MusicPage({super.key});
  @override
  ConsumerState<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends ConsumerState<MusicPage> {
  /// 当前试听（key + 展示信息）——底部播放条据此渲染；null=无播放
  _PreviewMeta? _previewMeta;
  String? _playingKey;
  String? _playingRecordId;
  String? _loadingKey;
  bool _paused = false; // 播放/暂停按钮态（playerStateStream 驱动）

  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(togetherControllerProvider.notifier).bootstrap());
  }

  @override
  void dispose() {
    super.dispose();
  }

  /// 2.4.12 条目五：试听入口收敛到全局歌曲引擎。
  /// 从歌单列表点播 → 队列 = recordsOf('music') 顺序，next/prev/自动下一首可用。
  Future<void> _preview({
    required String key,
    required String urlPath,
    required Map<String, String> query,
    required String title,
    required String artist,
    required int index,
    required String recordId,
  }) async {
    final engine = ref.read(songPlaybackProvider.notifier);
    final st = ref.read(songPlaybackProvider);
    // 同一首 → 播放/暂停切换（页面级用记录 id 对照，不再用 key 字符串反推）
    if (_playingRecordId == recordId && st.current != null) {
      await engine.toggle();
      if (mounted) setState(() => _paused = !st.playing);
      return;
    }
    // 构造队列（歌单列表顺序）；index 由 _songBody 的列表下标直接透传
    final records = ref.read(togetherControllerProvider.notifier).recordsOf('music');
    final items = <SongItem>[];
    for (final r in records) {
      final song = (r.body['song'] ?? {}) as Map;
      final localMid = r.audioMid.isNotEmpty
          ? r.audioMid
          : (song['mid'] ?? '').toString();
      final online = localMid.isEmpty && (song['src'] ?? '').toString().isNotEmpty;
      final rmid = localMid;
      final rsrc = online ? (song['src'] ?? '').toString() : '';
      final rart = (song['art'] ?? '').toString();
      final artistOf = (song['artist'] ?? '').toString().isNotEmpty
          ? (song['artist'] ?? '').toString()
          : (r.body['content'] ?? '').toString();
      items.add(SongItem(title: (r.body['title'] ?? '未命名').toString(),
          artist: artistOf, mid: rmid, src: rsrc, art: rart));
    }
    setState(() => _loadingKey = key);
    final err = items.isEmpty
        ? await engine.playSong(ChatSong(title: title, artist: artist,
            mid: urlPath.startsWith('/media/') ? urlPath.substring(7) : '',
            src: (query['u'] ?? ''), art: ''))
        : await engine.playQueue(items, index);
    if (mounted) {
      setState(() {
        _loadingKey = null;
        _previewMeta = err == null
            ? _PreviewMeta(key: key, title: title, artist: artist) : null;
        _playingKey = err == null ? key : null;
        _playingRecordId = err == null ? recordId : null;
        _paused = false;
      });
    }
    if (err != null && mounted) {
      ref.read(chatToastProvider.notifier).show(err, tone: ChatToastTone.error);
    }
  }

  Future<void> _stopPlayer() async {
    await ref.read(songPlaybackProvider.notifier).stop();
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(togetherControllerProvider);
    final base = ref.watch(chatBaseProvider).value ?? '';
    final me = ref.watch(authProvider.notifier).me;
    final songs = ref.read(togetherControllerProvider.notifier).recordsOf('music');
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return ApplePageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
        title: const Text('共同歌单'),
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
      // 底部播放条（App 内播放器）：试听开始出现，播完/停止/离页自动收起
      bottomNavigationBar:
          (_previewMeta != null && ref.watch(songPlaybackProvider).current != null)
              ? _PreviewBar(
                  player: ref.read(songPlaybackProvider.notifier).handlerPlayer!,
                  meta: _previewMeta!,
                  paused: !ref.watch(songPlaybackProvider).playing,
                  onTogglePlay: () async {
                    await ref.read(songPlaybackProvider.notifier).toggle();
                  },
                  onStop: () async {
                    await _stopPlayer();
                    if (mounted) {
                      setState(() {
                        _playingKey = null;
                        _previewMeta = null;
                        _paused = false;
                      });
                    }
                  },
                )
              : null,
      body: RefreshIndicator(
        onRefresh: () => ref.read(togetherControllerProvider.notifier).load(),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, Spacing.pageBottom),
          children: [
            Text('把属于我们的歌，放在一起。已对接网易云/开源曲库，搜索使用后自动下载到音乐库。',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.outline)),
            const SizedBox(height: Spacing.gap),
            // 三态优先级（段 C）：首拉 loading 防闪空态 → 空态且加载失败 →
            // 可重试错误态 → 空态 → 列表。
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
              for (final (i, r) in songs.indexed)
                ToolTile(
                  record: r,
                  onEdit: () => _showEditMeta(context, ref, r),
                  child: _songBody(context, r, base, me, i),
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

  Widget _songBody(
      BuildContext context, TogetherRecord r, String base, MeData? me,
      [int index = 0]) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final song = (r.body['song'] ?? {}) as Map;
    final mid = r.audioMid.isNotEmpty
        ? r.audioMid
        : (song['mid'] ?? '').toString();
    final online = mid.isEmpty && (song['src'] ?? '').toString().isNotEmpty;
    final key = online ? 'song:${r.id}' : 'mid:${r.id}:$mid';
    final artist = (song['artist'] ?? '').toString().isNotEmpty
        ? (song['artist'] ?? '').toString()
        : (r.body['content'] ?? '').toString();
    final loading = _loadingKey == key;
    final playing = _playingKey == key;
    final canPlay = online || mid.isNotEmpty;
    // 歌曲音符底座（2.4.7 乙组）：46 浅底圆角方形，与心情底座同语言，
    // tint 按记录索引轮转（primary/secondary/tertiary 14%）。
    final tints = [cs.primary, cs.secondary, cs.tertiary];
    final tint = tints[index % tints.length];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(
              color: tint.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(
                  AppRadius.concentric(AppRadius.large, Spacing.sm))),
          alignment: Alignment.center,
          child: Icon(online ? Icons.queue_music_rounded : AppIcons.music,
              size: 24, color: tint),
        ),
        const SizedBox(width: Spacing.md),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text((r.body['title'] ?? '未命名').toString(),
                style: AppType.title(theme)),
            if (artist.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(artist, style: AppType.caption(theme)),
              ),
          ]),
        ),
        if (canPlay)
          IconButton(
            constraints: const BoxConstraints(
              minWidth: AppTouch.minTarget,
              minHeight: AppTouch.minTarget,
            ),
            tooltip: loading
                ? '准备中…'
                : (playing ? (_paused ? '继续试听' : '暂停试听') : '试听'),
            onPressed: loading
                ? null
                : () => online
                    ? _preview(
                        key: key,
                        urlPath: '/api/music/stream',
                        query: {'u': (song['src'] ?? '').toString()},
                        title: (r.body['title'] ?? '未命名').toString(),
                        artist: artist,
                        index: index,
                        recordId: r.id,
                      )
                    : _preview(
                        key: key,
                        urlPath: '/media/$mid',
                        query: const {'preview': 'true'},
                        title: (r.body['title'] ?? '未命名').toString(),
                        artist: artist,
                        index: index,
                        recordId: r.id,
                      ),
            icon: loading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(playing && !_paused
                    ? Icons.pause_circle_rounded
                    : Icons.play_circle_rounded,
                    size: 30, color: cs.primary),
          ),
      ]),
      if (online && (song['dur'] ?? 0) > 0)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('在线试听片段 · ${song['dur']} 秒',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.outline)),
        ),
      if (!online && mid.isEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('这首歌还没有音频文件。',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.outline)),
        ),
      if (me == null) const SizedBox.shrink(),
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
      saveLabel: '上传并放入歌单',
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
                setSheetState(() => searching = false);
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
                                toast.show(dedup ? '音乐库已有这首歌' : '已自动下载并放入歌单',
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
                                err == null ? '已放入歌单（后台下载中）' : '添加失败：$err',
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

  /// 编辑歌名/歌手（本地音频上传 Flutter 未做，编辑不提供媒体入口——与提问
  /// 禁附件同口径；Web musicForm 的换文件能力归后续段）。
  Future<void> _showEditMeta(
      BuildContext context, WidgetRef ref, TogetherRecord record) async {
    final b = record.body;
    final titleCtrl = TextEditingController(text: (b['title'] ?? '').toString());
    final contentCtrl = TextEditingController(text: (b['content'] ?? '').toString());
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
        err == null ? '已经放进歌单了' : '添加失败：$err',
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

String _fmtDur(Duration d) {
  final m = d.inMinutes, s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// 底部播放条（App 内播放器，本包底线实现）：歌名/歌手 + 进度 + 播放暂停 +
/// 停止。数据全部来自播放器状态流（position/playerState），不自算。
/// 通知栏媒体显示（audio_service 等重型件）未引入——方案与代价另报等主人定。
class _PreviewBar extends StatelessWidget {
  const _PreviewBar({
    required this.player,
    required this.meta,
    required this.paused,
    required this.onTogglePlay,
    required this.onStop,
  });
  final AudioPlayer player;
  final _PreviewMeta meta;
  final bool paused;
  final VoidCallback onTogglePlay;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dur = player.duration ?? Duration.zero;
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        border: Border(top: BorderSide(color: cs.outlineVariant)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: SafeArea(
        top: false,
        child: StreamBuilder<Duration>(
          stream: player.positionStream,
          builder: (context, snap) {
            final pos = snap.data ?? Duration.zero;
            final ratio = dur > Duration.zero
                ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0)
                : 0.0;
            return Column(mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(meta.title,
                            maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall),
                        if (meta.artist.isNotEmpty)
                          Text(meta.artist,
                              maxLines: 1, overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall
                                  ?.copyWith(color: cs.outline)),
                      ]),
                ),
                Text('${_fmtDur(pos)} / ${_fmtDur(dur)}',
                    style: AppType.numeric(
                      theme,
                      base: theme.textTheme.labelSmall,
                      color: cs.outline,
                    )),
              ]),
              const SizedBox(height: Spacing.gap),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(value: ratio, minHeight: 5),
              ),
              const SizedBox(height: 4),
              Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                IconButton(
                  tooltip: paused ? '继续播放' : '暂停',
                  onPressed: onTogglePlay,
                  icon: Icon(paused
                      ? Icons.play_arrow_rounded
                      : Icons.pause_rounded),
                ),
                IconButton(
                  tooltip: '停止',
                  onPressed: onStop,
                  icon: const Icon(Icons.stop_rounded),
                ),
              ]),
            ]);
          },
        ),
      ),
    );
  }
}
