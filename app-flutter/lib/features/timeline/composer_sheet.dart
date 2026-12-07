/// Composer 完整态（条目 4 · 段二 · A 段）：
/// 发布（标题/内容/日期/媒体，client_id 幂等）+ 保存草稿（kind:'draft'，成功
/// 明确 toast）+ 表单本地暂存（字段+media+client_id 持久化，关弹层不丢、杀进程
/// 重开恢复，未传完媒体提示重选）+ 录音 tile（record 插件）+ 相册分类 chips
/// （kind:'album'，「暂不分类」=空 album 字段）。
/// 媒体上传复用聊天链路（白名单/250MB 预检/顺序上传/限流策略）。
/// 发布成功清空暂存；保存草稿成功保留工作态（草稿已落服务端，内容不丢）。
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' show Dio;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../core/ui/direct_date_picker.dart';

import '../../core/ui/photo_upload_feedback.dart';
import 'composer_song_sheet.dart' show showComposerSongSheet;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../core/api/api_client.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/local_video_poster.dart'
    show extractAndCacheLocalVideoPoster;
import '../../core/media/photo_loc_permission.dart';
import 'photo_loc_gate.dart';
import '../../core/chat/chat_models.dart' show ChatLocalFile, ChatMedia;
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../chat/media_bubble_widgets.dart' show MediaImageView, VideoCardView;
import '../chat/voice_playback.dart' show voicePlaybackProvider;
import '../chat/video_player_page.dart' show VideoPlayerPage;
import 'image_viewer.dart' show ImageViewerPage, openLocalImageViewer;
import '../chat/voice_recorder.dart';
import 'composer_store.dart';
import 'timeline_controller.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/selection_sheet.dart';
import '../settings/settings_widgets.dart'
    show GlassActionBar, filledFieldDecoration;

/// 打开 composer 弹层（页头「记录此刻」/ FAB / 聊天「记入时光」/ 编辑共用）。
/// · [editRecord] 非空 = 编辑态（C2）：预填原记录，PUT 全量 body（原始 body
///   为底只覆盖改动字段），不走暂存、不显示存草稿。
/// · [initialContent] / [initialMediaIds] = 聊天「记入时光」预填（C4）：
///   post 态，与时光页发布共用暂存/client_id 幂等一套逻辑。
/// · [initialAlbum] = 相册页上传预填（段 C）：非空时预填该相册分类并跳过
///   本地暂存恢复（干净起点，避免把上一次草稿混进当前相册）。
/// · [editKind] = 编辑态强制 PUT 的 kind（条目 7 草稿箱「继续编辑」传
///   'draft'：timelineController.editRecord 默认按时光列表里的卡取 kind，
///   草稿不在该列表会被误判成 post；这里显式覆盖，不另造编辑器）。
Future<void> showComposerSheet(
  BuildContext context, {
  Record? editRecord,
  String? editKind,
  String? initialContent,
  List<String>? initialMediaIds,
  String? initialAlbum,

  /// 2.3.6（发布抽屉「传照片」）：打开弹层后自动触发图片原图选择一次；null/false 零变化。
  bool autoPickMedia = false,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.xl))),
    builder: (_) => ComposerSheet(
      editRecord: editRecord,
      editKind: editKind,
      initialContent: initialContent,
      initialMediaIds: initialMediaIds,
      initialAlbum: initialAlbum,
      autoPickMedia: autoPickMedia,
    ),
  );
}

/// 一条待发媒体：先选本机文件 → 顺序上传拿 id → 发布进 body.media
class ComposerMedia {
  ComposerMedia({required this.localFile, this.mime = ''});
  final ChatLocalFile localFile;

  /// 2.8.4：媒体 MIME。编辑态从 `record.media` 元数据带入，决定预览形态
  /// （图片缩略图 / 视频封面 / 音频试听）；新建时为空，由扩展名兜底。
  final String mime;
  String? uploadedId;
  double progress = 0; // 0..1（上传中展示进度）
  bool uploadAnimating = false;
  bool uploadVisualComplete = false;
  bool uploadFailed = false;
}

/// 2.9.2/2.9.4 原图入口：
/// `file_picker 9.2.3` 对 `FileType.image` 实际走 Android `ACTION_PICK`（非 SAF），
/// 这里显式关压缩（`allowCompression: false, compressionQuality: 0`），并保留
/// `PlatformFile.identifier` 经 `PhotoLocPermissionGate.resolveGps` 从 MediaStore
/// 按原图条目查出 WGS-84 坐标随上传并发（文件 EXIF 优先，无 EXIF 时兜底）。
Future<List<ChatLocalFile>> pickOriginalImageFiles() async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.image,
    allowMultiple: true,
    withData: false,
    allowCompression: false,
    compressionQuality: 0,
  );
  if (result == null) return const <ChatLocalFile>[];
  final out = <ChatLocalFile>[];
  for (final f in result.files) {
    final path = f.path ?? '';
    if (path.isEmpty) continue;
    final gps = await PhotoLocPermissionGate.resolveGps(
      uri: f.identifier,
      path: path,
      name: f.name,
      size: f.size,
    );
    out.add(ChatLocalFile(
      path: path,
      name: f.name,
      gpsLat: gps?.lat,
      gpsLng: gps?.lng,
    ));
  }
  return out;
}

/// 选视频共用入口（2.9.5 图片/视频分开：只选视频，不走原图定位链）。
Future<XFile?> pickVideoFile() =>
    ImagePicker().pickVideo(source: ImageSource.gallery);

/// 相册分类抓取共用入口（2.4.1 第 16 项抽共用：请求与解析逐行等价
/// composer 原实现——GET /api/records?kind=album&limit=200，失败静默空表）。
Future<List<AlbumChoice>> fetchAlbumList(Future<Dio> Function() getDio) async {
  try {
    final dio = await getDio();
    final r = await dio.get('/api/records',
        queryParameters: {'kind': 'album', 'limit': 200});
    final list = <AlbumChoice>[];
    if (r.data is List) {
      for (final e in r.data) {
        if (e is Map) {
          final body = (e['body'] ?? {}) as Map;
          final id = (e['id'] ?? '').toString();
          final title = (body['title'] ?? '').toString();
          if (id.isNotEmpty) list.add(AlbumChoice(id: id, title: title));
        }
      }
    }
    return list;
  } catch (_) {
    return const <AlbumChoice>[];
  }
}

/// 相册分类项（kind:'album' 记录）
class AlbumChoice {
  const AlbumChoice({required this.id, required this.title});
  final String id;
  final String title;
}

class ComposerSheet extends ConsumerStatefulWidget {
  const ComposerSheet({
    super.key,
    this.editRecord,
    this.editKind,
    this.initialContent,
    this.initialMediaIds,
    this.initialAlbum,
    this.autoPickMedia = false,
  });
  final Record? editRecord;

  /// 2.3.6（发布抽屉「传照片」）：首帧后自动触发一次图/视频选择。
  final bool autoPickMedia;

  /// 编辑态强制 PUT kind（草稿箱继续编辑 = 'draft'）
  final String? editKind;
  final String? initialContent;
  final List<String>? initialMediaIds;
  final String? initialAlbum;

  bool get isEdit => editRecord != null;
  bool get hasPrefill =>
      (initialContent != null && initialContent!.isNotEmpty) ||
      (initialMediaIds != null && initialMediaIds!.isNotEmpty);

  @override
  ConsumerState<ComposerSheet> createState() => _ComposerSheetState();
}

class _ComposerSheetState extends ConsumerState<ComposerSheet> {
  final _title = TextEditingController();
  final _content = TextEditingController();
  DateTime _date = DateTime.now();
  final _media = <ComposerMedia>[];
  /// 2.4.12：一条动态最多一首歌（body.song 形态），null=未选。
  Map<String, dynamic>? _song;
  bool _submitting = false;
  bool _draftSaving = false;
  String? _error;

  // C2 编辑回填铁律：服务器拉到的原始 body，只作为 put 的底逐键复制。
  // _editInitial 是预填时的字段快照，用于判定「用户实际改动了哪些字段」。
  Map<String, dynamic> _originalBody = const {};
  Map<String, dynamic> _editInitial = const {};

  // 相册分类
  String? _album; // 选中相册 id；null=暂不分类
  List<AlbumChoice> _albums = const [];
  bool _albumsLoading = false;

  // 本地暂存
  String? _postClientId;
  String? _draftClientId;
  bool _pendingMediaNotice = false; // 恢复出未传完媒体

  // 录音三键状态机（四态互斥：idle / recording / paused → 完成=进列表、
  // 取消=丢弃；录制中或暂停中关弹层一律自动取消）
  static const _recIdle = 0, _recRecording = 1, _recPaused = 2;
  final VoiceRecorder _rec = VoiceRecorder();
  int _recState = _recIdle;
  Duration _recElapsed = Duration.zero;
  int _recTicks = 0; // 累计录制秒数（暂停冻结，继续续走）
  Timer? _recTimer;

  @override
  void initState() {
    super.initState();
    if (widget.isEdit) {
      _initFromEditRecord(widget.editRecord!);
    } else if (widget.hasPrefill) {
      // 聊天「记入时光」预填：跳过暂存恢复（避免把上一次草稿混进来），
      // 但之后仍走同一套自动暂存 + client_id 幂等发布逻辑
      _content.text = widget.initialContent ?? '';
      for (final id in widget.initialMediaIds ?? const <String>[]) {
        _media.add(ComposerMedia(
            localFile: ChatLocalFile(path: '', name: '附件'))
          ..uploadedId = id);
      }
    } else if (widget.initialAlbum != null && widget.initialAlbum!.isNotEmpty) {
      // 相册页上传预填（段 C）：预填相册分类，跳过暂存恢复（干净起点，
      // 避免把上一次草稿混进当前相册），之后仍走自动暂存 + 幂等发布。
      _album = widget.initialAlbum;
    } else {
      _loadStore();
    }
    Future.microtask(_fetchAlbums);
    // 监听字段变化，自动暂存（编辑态不写暂存，避免污染草稿文件）
    _title.addListener(_onFieldChanged);
    _content.addListener(_onFieldChanged);
    // 2.3.6 / 2.9.5：首帧稳定后自动触发图片原图选择。
    if (widget.autoPickMedia) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _pickOriginal();
      });
    }
  }

  /// C2 编辑预填：从服务器拉到的原始 body 逐键回填（保留未知字段作为提交底），
  /// 媒体 id 直接作为已上传项，album 原样回填，「暂不分类」=空。
  void _initFromEditRecord(Record r) {
    _originalBody = Map<String, dynamic>.from(r.body);
    _title.text = (r.body['title'] ?? '').toString();
    _content.text = (r.body['content'] ?? '').toString();
    final dateStr = (r.body['date'] ?? '').toString();
    _date = DateTime.tryParse(dateStr) ?? DateTime.now();
    _album = (r.body['album'] ?? '').toString().isEmpty
        ? null
        : r.body['album'].toString();
    final rawSong = r.body['song'];
    if (rawSong is Map) _song = Map<String, dynamic>.from(rawSong);
    final mids = (r.body['media'] as List?) ?? const [];
    // 2.8.4 缺陷一：body.media 只有 id，原来把 id 塞进 name 当「文件名」显示，
    // 于是编辑态只能看到 `media:fa719…` 这种 token 芯片、也点不开预览。
    // 记录 JSON 的 `media` 字段本来就带 {id,mime,name}（serialize_many 组装），
    // 拿它还原成与新建态同形态的附件项即可，不需要额外请求、后端零改。
    final meta = <String, Map<String, dynamic>>{
      for (final m in r.media)
        if ((m['id'] ?? '').toString().isNotEmpty)
          (m['id'] ?? '').toString(): m,
    };
    for (final mid in mids) {
      final id = mid.toString();
      if (id.isEmpty) continue;
      final m = meta[id];
      final nm = (m?['name'] ?? '').toString();
      _media.add(ComposerMedia(
          localFile: ChatLocalFile(path: '', name: nm.isEmpty ? '附件' : nm),
          mime: (m?['mime'] ?? '').toString())
        ..uploadedId = id);
    }
    // 预填快照：只记录客户端建模的五个字段，作为「是否改动」的基准；
    // 原始 body 里的其它键（未知字段）一律不进快照、提交时也不碰。
    _editInitial = {
      'title': _title.text,
      'content': _content.text,
      'date': _fmtDate(_date),
      'media': (r.body['media'] as List?)
              ?.map((e) => e.toString())
              .toList() ??
          <String>[],
      'album': _album ?? '',
    };
  }

  @override
  void dispose() {
    _title.removeListener(_onFieldChanged);
    _content.removeListener(_onFieldChanged);
    _title.dispose();
    _content.dispose();
    _recTimer?.cancel();
    _recTimer = null;
    // 录制中或暂停中关掉弹层：一律自动取消录音，不留脏文件（已验收行为）
    if (_recState != _recIdle) {
      _rec.cancel().catchError((_) {});
    }
    _rec.dispose();
    super.dispose();
  }

  void _onFieldChanged() => _persistStore();

  /// 结果类提示统一走顶部通知（复用聊天撤回提示同一套组件/位置/样式，
  /// 2200ms 自动收起；禁用底部 SnackBar——真机被底部栏遮盖）。
  void _toast(String msg, {ChatToastTone tone = ChatToastTone.info}) {
    ref.read(chatToastProvider.notifier).show(msg, tone: tone);
  }

  // ── 本地暂存 ───────────────────────────────────────────────

  Future<void> _loadStore() async {
    final store = await readComposerStore();
    if (store == null || store.isEmpty) return;
    if (!mounted) return;
    setState(() {
      _title.text = store.title;
      _content.text = store.content;
      if (store.date.isNotEmpty) {
        _date = DateTime.tryParse(store.date) ?? DateTime.now();
      }
      _album = store.album;
      _postClientId = store.postClientId;
      _draftClientId = store.draftClientId;
      for (final m in store.media) {
        _media.add(ComposerMedia(
            localFile: ChatLocalFile(path: m.path, name: m.name))
          ..uploadedId = m.uploadedId);
      }
      // 未传完媒体（无 uploadedId）：提示重选
      _pendingMediaNotice = store.media.any((m) => m.uploadedId == null);
    });
  }

  void _persistStore() {
    if (widget.isEdit) return; // C2 编辑不走暂存（草稿文件属新建/记入时光）
    final store = ComposerStore(
      title: _title.text,
      content: _content.text,
      date: _fmtDate(_date),
      album: _album,
      postClientId: _postClientId,
      draftClientId: _draftClientId,
      media: _media
          .map((m) => StoredMedia(
              path: m.localFile.path,
              name: m.localFile.name,
              uploadedId: m.uploadedId))
          .toList(),
    );
    writeComposerStore(store);
  }

  // ── 相册分类 ───────────────────────────────────────────────

  Future<void> _fetchAlbums() async {
    try {
      final list = await fetchAlbumList(() => ref.read(dioProvider.future));
      if (!mounted) return;
      setState(() { _albums = list; _albumsLoading = false; });
    } catch (_) {
      if (mounted) setState(() { _albumsLoading = false; });
    }
  }

  void _selectAlbum(String? id) {
    setState(() => _album = id);
    _persistStore();
  }

  // ── 日期 ───────────────────────────────────────────────────

  Future<void> _pickDate() async {
    final d = await showDirectDatePicker(
        context: context,
        initialDate: _date,
        firstDate: DateTime(2000),
        lastDate: DateTime.now().add(const Duration(days: 365)));
    if (d != null) {
      setState(() => _date = d);
      _persistStore();
    }
  }

  // ── 媒体选择 ───────────────────────────────────────────────

  /// 2.9.5 视频入口：只选视频，不走原图定位链。
  Future<void> _pickVideo() async {
    final v = await pickVideoFile();
    if (v == null || !mounted) return;
    await _addMedia([v]);
  }

  /// 2.9.2/2.9.4/2.9.5 图片默认原图入口：权限网关 → 系统选图 + MediaStore 补查原图定位。
  /// 拒绝权限也照常打开选图，不阻断、不反复弹。
  Future<void> _pickOriginal() async {
    await ensurePhotoLocationPermission(ref, context);
    if (!mounted) return;
    final picked = await pickOriginalImageFiles();
    if (picked.isEmpty) return;
    await _addLocalFiles(picked);
  }

  /// 2.4.12：选歌（库音乐/在线/本地上传），选中写草稿态 _song。
  Future<void> _pickSong() async {
    final picked = await showComposerSongSheet(context);
    if (picked != null && mounted) setState(() => _song = picked);
  }

  Future<void> _addMedia(List<XFile> files) async => _addLocalFiles([
        for (final x in files) ChatLocalFile(path: x.path, name: x.name),
      ]);

  Future<void> _addLocalFiles(List<ChatLocalFile> files) async {
    for (final f in files) {
      final bytes = await File(f.path).length();
      final err = validateUploadFile(f.name, bytes);
      if (err != null) {
        _toast('${f.name}：$err', tone: ChatToastTone.warning);
        continue;
      }
      setState(() => _media.add(ComposerMedia(localFile: f)));
    }
    if (_media.length > maxMediaPerRecord) {
      _toast('一条记录最多 $maxMediaPerRecord 个附件，多出的已忽略',
          tone: ChatToastTone.warning);
      setState(() {
        while (_media.length > maxMediaPerRecord) {
          _media.removeLast();
        }
      });
    }
    _persistStore();
  }

  void _remove(int i) {
    setState(() => _media.removeAt(i));
    _persistStore();
  }

  // ── 录音 tile ───────────────────────────────────────────────

  // ── 录音三键（状态机四态互斥：idle / recording / paused →
  //    完成=停止进列表，取消=丢弃）──────────────────────────────

  void _startTick() {
    _recTimer?.cancel();
    _recTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      _recTicks += 1;
      setState(() => _recElapsed = Duration(seconds: _recTicks));
    });
  }

  /// 冻结计时（暂停时调用；继续后 _startTick 续走，_recTicks 不清零）
  void _stopTick() {
    _recTimer?.cancel();
    _recTimer = null;
  }

  Future<void> _startRecord() async {
    // B2 统一走 VoiceRecorder.ensurePermission()（会话级缓存，拒签不毒化）。
    if (!await _rec.ensurePermission()) {
      _toast('没有录音权限，请到系统设置里给 App 开启麦克风权限',
          tone: ChatToastTone.warning);
      return;
    }
    try {
      // 2.7.0 第①项①-5：启动 3 秒超时兜底（授权后重建由 VoiceRecorder.start
      // 内部自动处理，与本文件无关）；超时走既有 catch 收尾。
      await _rec.start().timeout(const Duration(seconds: 3));
      _recTicks = 0;
      if (mounted) {
        setState(() { _recState = _recRecording; _recElapsed = Duration.zero; });
      }
      _startTick();
    } catch (e) {
      _stopTick();
      _toast(errorDetail(e), tone: ChatToastTone.error);
    }
  }

  /// 暂停 / 继续（record 插件自带 pause/resume，不自造）：
  /// 暂停时计时冻结、界面明示「已暂停」；继续后接着录、计时续走。
  Future<void> _togglePause() async {
    if (_recState == _recRecording) {
      await _rec.pause();
      _stopTick();
      if (mounted) setState(() => _recState = _recPaused);
    } else if (_recState == _recPaused) {
      await _rec.resume();
      if (mounted) setState(() => _recState = _recRecording);
      _startTick();
    }
  }

  /// 完成：停止录音并把这条录音加入媒体列表（等同已验收的「停止进列表」）
  Future<void> _finishRecord() async {
    _stopTick();
    final f = await _rec.stop();
    _recTicks = 0;
    if (mounted) {
      setState(() { _recState = _recIdle; _recElapsed = Duration.zero; });
    }
    await _rec.recycle();
    if (f != null) {
      if (!mounted) return;
      setState(() => _media.add(ComposerMedia(
          localFile: ChatLocalFile(path: f.path, name: f.name))));
      _persistStore();
      _toast('录音已添加', tone: ChatToastTone.success);
    }
  }

  /// 取消：丢弃录音、不留脏文件（现有行为不变）
  Future<void> _cancelRecord() async {
    _stopTick();
    await _rec.cancel();
    await _rec.recycle();
    _recTicks = 0;
    if (mounted) {
      setState(() { _recState = _recIdle; _recElapsed = Duration.zero; });
    }
  }

  // ── 上传本机文件 → ids ─────────────────────────────────────

  Future<List<String>> _uploadLocals() async {
    final dio = await ref.read(dioProvider.future);
    final motion = mounted && context.motionOn;
    final ids = List<String?>.filled(_media.length, null);
    final pendingIndices = <int>[];
    for (var i = 0; i < _media.length; i++) {
      final m = _media[i];
      if (m.uploadedId != null) {
        ids[i] = m.uploadedId;
        continue;
      }
      pendingIndices.add(i);
    }
    // 并发上限 2 + 流式上传（MultipartFile.fromFile），防多图/大视频堆内存 OOM。
    const maxConcurrent = 2;
    var cursor = 0;
    Object? firstError;
    StackTrace? firstStack;
    Future<void> worker() async {
      while (cursor < pendingIndices.length) {
        final idx = pendingIndices[cursor++];
        final m = _media[idx];
        final mime = m.mime.isNotEmpty ? m.mime : _mimeFromName(m.localFile.name);
        final animate = motion && !mime.startsWith('audio/');
        if (mounted) {
          setState(() {
            m.uploadAnimating = true;
            m.uploadVisualComplete = false;
            m.uploadFailed = false;
            m.progress = 0;
          });
        }
        try {
          final id = await runUploadWithMinAnimation<String>(
            motionOn: animate,
            upload: (onRealProgress) => uploadChatMediaFile(
              dio,
              m.localFile.path,
              m.localFile.name,
              gpsLat: m.localFile.gpsLat,
              gpsLng: m.localFile.gpsLng,
              onProgress: onRealProgress,
            ),
            onVisualUpdate: (displayProgress, complete) {
              if (!mounted) return;
              setState(() {
                m.progress = displayProgress;
                m.uploadVisualComplete = complete;
              });
            },
          );
          m.uploadedId = id;
          m.uploadFailed = false;
          ids[idx] = id;
          if (mime.startsWith('video/')) {
            unawaited(extractAndCacheLocalVideoPoster(
              mid: id,
              localPath: m.localFile.path,
            ));
          }
          if (mounted) {
            setState(() {
              m.uploadAnimating = false;
              m.uploadVisualComplete = true;
            });
          }
        } catch (e, st) {
          firstError ??= e;
          firstStack ??= st;
          if (mounted) {
            setState(() {
              m.uploadAnimating = false;
              m.uploadVisualComplete = false;
              m.uploadFailed = true;
              m.progress = 0;
            });
          }
        }
      }
    }
    final workers = List.generate(
      pendingIndices.length < maxConcurrent
          ? pendingIndices.length
          : maxConcurrent,
      (_) => worker(),
    );
    await Future.wait(workers);
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
    return ids.whereType<String>().toList(growable: false);
  }

  // ── 发布（2.4.10：改返 Future<bool> 供三连变真实请求驱动；
  // 成功/失败 toast 与关弹层由本函数内部承担，morph 只看返回值）──

  Future<bool> _submit() async {
    if (_submitting || _draftSaving) return false;
    final content = _content.text.trim();
    final title = _title.text.trim();
    if (content.isEmpty && _media.isEmpty) {
      setState(() => _error = '写点什么，或加一张照片吧');
      return false;
    }
    setState(() { _submitting = true; _error = null; });
    try {
      final ids = await _uploadLocals();
      if (widget.isEdit) {
        return await _submitEdit(title, content, ids);
      }
      final err = await ref.read(timelineControllerProvider.notifier).publish(
            content: content,
            date: _fmtDate(_date),
            mediaIds: ids,
            title: title.isEmpty ? null : title,
            album: _album,
            clientId: _postClientId,
            song: _song,
          );
      if (err != null) {
        if (!mounted) return false;
        setState(() { _error = err; _submitting = false; });
        _toast(err, tone: ChatToastTone.error);
        return false;
      }
      await clearComposerStore();
      await ref.read(timelineControllerProvider.notifier).resetAfterPublish();
      // 发布成功走顶部通知（弹层由 onMorphSuccess 在对勾驻留后关，
      // toast host 接棒链路不变）
      if (mounted) _toast('这一刻，已经好好收藏', tone: ChatToastTone.success);
      return true;
    } catch (e) {
      if (!mounted) return false;
      final msg = e is MediaValidationError ? e.message : errorDetail(e);
      setState(() {
        _error = msg;
        _submitting = false;
      });
      _toast(msg, tone: ChatToastTone.error);
      return false;
    }
  }

  /// C2 编辑提交：只把「用户实际改动」的字段放进 changes，交给控制器
  /// 以服务器原始 body 为底合并后 PUT；客户端不认识/不建模的字段（含
  /// permitted 集内未知字段）一律不碰，由原始 body 原样带回。
  Future<bool> _submitEdit(String title, String content, List<String> ids) async {
    final changes = <String, dynamic>{};
    // 只覆盖「用户实际改动」的字段：与预填快照逐一比对，未改动的不进
    // changes，由控制器用原始 body 逐键复制时原样带回（含未知字段）。
    if (_title.text.trim() != _editInitial['title']) {
      changes['title'] = title;
    }
    if (content != _editInitial['content']) changes['content'] = content;
    final dateStr = _fmtDate(_date);
    if (dateStr != _editInitial['date']) changes['date'] = dateStr;
    final initialMedia =
        (_editInitial['media'] as List?)?.cast<String>() ?? <String>[];
    if (!_sameList(initialMedia, ids)) changes['media'] = ids;
    final newAlbum = _album ?? '';
    if (newAlbum != _editInitial['album']) changes['album'] = newAlbum;
    // 2.4.12 回填铁律 song 维度：不编辑音乐时 song 不进 changes，
    // 由 originalBody 原样带回；换歌/移除才写 changes['song']（null=移除需显式空 Map 标记）
    final initialSong = _originalBody['song'];
    final songChanged = _song != null
        ? _song.toString() != (initialSong?.toString() ?? '')
        : initialSong != null;
    if (songChanged) changes['song'] = _song;

    final err = await ref.read(timelineControllerProvider.notifier).editRecord(
        widget.editRecord!.id, changes,
        originalBody: _originalBody, kindOverride: widget.editKind);
    if (err != null) {
      setState(() { _error = err; _submitting = false; });
      _toast(err, tone: ChatToastTone.error);
      return false;
    }
    _toast('已保存修改', tone: ChatToastTone.success);
    return true;
  }

  bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  // ── 保存草稿 ───────────────────────────────────────────────

  Future<void> _saveDraft() async {
    if (_draftSaving || _submitting) return;
    // 草稿允许空内容（仅存结构），但至少给一个可辨识的占位，避免空草稿
    final content = _content.text.trim();
    setState(() { _draftSaving = true; _error = null; });
    try {
      final ids = await _uploadLocals();
      final err = await ref.read(timelineControllerProvider.notifier).saveDraft(
            content: content.isEmpty ? '（草稿）' : content,
            date: _fmtDate(_date),
            mediaIds: ids,
            title: _title.text.trim().isEmpty ? null : _title.text.trim(),
            album: _album,
            clientId: _draftClientId,
          );
      if (!mounted) return;
      if (err != null) {
        setState(() { _error = err; _draftSaving = false; });
        _toast(err, tone: ChatToastTone.error);
        return;
      }
      // 成功：顶部通知明确提示，绝不让用户以为按钮没反应
      setState(() { _draftSaving = false; });
      _toast('草稿已保存', tone: ChatToastTone.success);
    } catch (e) {
      if (!mounted) return;
      final msg = e is MediaValidationError ? e.message : errorDetail(e);
      setState(() {
        _error = msg;
        _draftSaving = false;
      });
      _toast(msg, tone: ChatToastTone.error);
    }
  }

  String _fmtDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(
          left: 16, right: 16, top: 12,
          bottom: MediaQuery.of(context).viewInsets.bottom + 12),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // 顶部通知由 App 根部全局 ChatToastHost 承载（覆盖弹层）
          // 2.4.1 第 12 项①外壳：顶部小抓手（Dock 抽屉同款 38×4.5）+
          // 关闭钮收进圆钮（半透圆底）。
          Column(children: [
            Center(
              child: Container(
                width: 38,
                height: 4.5,
                margin: const EdgeInsets.only(bottom: 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.outlineVariant.withValues(alpha: 0.8),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
            Row(children: [
              Expanded(child: Text(
                  widget.isEdit ? '编辑这一刻' : '记录此刻',
                  style: theme.textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700))),
              AppleSheetCloseButton(
                onPressed: () => Navigator.of(context).pop(),
              ),
            ]),
          ]),
          if (_pendingMediaNotice)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: theme.colorScheme.tertiaryContainer.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Text('有未上传完成的媒体，请重新选择或移除',
                    style: theme.textTheme.bodySmall),
              ),
            ),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('标题（可选）', style: theme.textTheme.labelSmall),
            const SizedBox(height: 6),
            TextField(
              controller: _title,
              maxLength: 200,
              decoration: filledFieldDecoration(counterText: ''),
            ),
          ]),
          const SizedBox(height: Spacing.gap),
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('这一刻想说的话', style: theme.textTheme.labelSmall),
            const SizedBox(height: 6),
            TextField(
              controller: _content,
              maxLines: 6,
              minLines: 4,
              maxLength: 20000,
              style: const TextStyle(height: 1.5),
              decoration: filledFieldDecoration(alignLabelWithHint: true),
            ),
          ]),
          const SizedBox(height: Spacing.gap),
          // 日期 + 媒体入口。2.3.4（推广段一重做，QA 备案缺陷②）：
          // 原单行 Row（图标+文字+日期钮+Spacer+图/视频+音频）在 393 宽右溢出
          // 约 90px、320 更甚——改 Wrap：日期组 mainAxisSize.min 固定一行，
          // 媒体入口空间不足自动换行；发布字段/回调链零变化。
          // 2.4.1 第 12 项③：发生日期改整行选择框（标签 + 值 + 右箭头）。
          InkWell(
            key: const Key('composer-date-field'),
            borderRadius: BorderRadius.circular(12),
            onTap: _pickDate,
            child: Container(
              padding: const EdgeInsets.symmetric(
                  horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest
                    .withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(children: [
                Text('发生日期', style: theme.textTheme.labelSmall),
                const Spacer(),
                Text(_fmtDate(_date), style: theme.textTheme.bodyMedium),
                const SizedBox(width: 6),
                Icon(Icons.chevron_right_rounded,
                    size: 18, color: theme.colorScheme.outline),
              ]),
            ),
          ),
          const SizedBox(height: 8),
          // 2.9.9 媒体入口（4 项等分一排：图片/视频/录音/音乐；「音频」误开图库已下线）。
          LayoutBuilder(
            builder: (context, constraints) {
              const spacing = 8.0;
              final tileW = (constraints.maxWidth - spacing * 3) / 4;
              return Wrap(spacing: spacing, runSpacing: spacing, children: [
                SizedBox(
                  width: tileW,
                  child: _mediaTile(theme, Icons.image_rounded, '图片',
                      key: const Key('composer-add-image'),
                      onTap: _pickOriginal),
                ),
                SizedBox(
                  width: tileW,
                  child: _mediaTile(theme, Icons.videocam_rounded, '视频',
                      key: const Key('composer-add-video'),
                      onTap: _pickVideo),
                ),
                SizedBox(
                  width: tileW,
                  child: _mediaTile(theme, Icons.mic_rounded, '录音',
                      onTap: _recState == _recIdle ? _startRecord : null),
                ),
                SizedBox(
                  width: tileW,
                  child: _mediaTile(theme, Icons.music_note_rounded,
                      _song == null ? '音乐' : '已选歌',
                      onTap: _pickSong),
                ),
              ]);
            },
          ),
          if (_song != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(children: [
                Icon(Icons.music_note_rounded, size: 16,
                    color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                Expanded(child: Text(
                    '${_song!['title'] ?? ''} · ${_song!['artist'] ?? ''}',
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall)),
                IconButton(
                    tooltip: '移除歌曲', iconSize: 18,
                    onPressed: () => setState(() => _song = null),
                    icon: const Icon(Icons.close_rounded)),
              ]),
            ),
          // 录音状态行（录制中=暂停/完成/取消，暂停中=继续/完成/取消；
          // 入口已由上方「录音」tile 承担——2.4.1 第 12 项④只换容器）。
          if (_recState != _recIdle)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(children: [
              Icon(Icons.mic_rounded, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Text('录音', style: theme.textTheme.bodyMedium),
              const Spacer(),
              if (_recState == _recRecording) ...[
                Text(_fmtDuration(_recElapsed),
                    style: theme.textTheme.bodyMedium),
                const SizedBox(width: 4),
                TextButton.icon(
                  onPressed: _togglePause,
                  icon: const Icon(Icons.pause_rounded, size: 18),
                  label: const Text('暂停'),
                ),
              ],
              if (_recState == _recPaused) ...[
                Text('已暂停 ${_fmtDuration(_recElapsed)}',
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: theme.colorScheme.primary)),
                const SizedBox(width: 4),
                TextButton.icon(
                  onPressed: _togglePause,
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('继续'),
                ),
              ],
              if (_recState != _recIdle) ...[
                TextButton.icon(
                  onPressed: _finishRecord,
                  icon: const Icon(Icons.check_rounded, size: 18),
                  label: const Text('完成'),
                ),
                IconButton(
                  tooltip: '取消',
                  visualDensity: VisualDensity.compact,
                  onPressed: _cancelRecord,
                  icon: const Icon(Icons.cancel_rounded, size: 18),
                ),
              ],
            ]),
          ),
          // 2.4.1 第 12 项⑤：相册分类改选择框 + 底部选择单（每行相册
          // 选中打勾，第一行「暂不分类」）。
          if (_albums.isNotEmpty || _albumsLoading)
            Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 4),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                InkWell(
                  key: const Key('composer-album-field'),
                  borderRadius: BorderRadius.circular(12),
                  onTap: _albumsLoading
                      ? null
                      : () async {
                          final picked = await showSelectionSheet<String>(
                            context: context,
                            title: '相册分类',
                            selected: _album ?? '',
                            options: [
                              const SelectionOption(
                                  value: '', label: '暂不分类'),
                              for (final a in _albums)
                                SelectionOption(
                                    value: a.id, label: a.title),
                            ],
                          );
                          if (picked != null) _selectAlbum(picked);
                        },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest
                          .withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(children: [
                      Text('相册', style: theme.textTheme.labelSmall),
                      const Spacer(),
                      Flexible(
                        child: Text(_albumLabel(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium),
                      ),
                      const SizedBox(width: 6),
                      Icon(AppIcons.chevronRight,
                          size: 18, color: theme.colorScheme.outline),
                    ]),
                  ),
                ),
                if (_albumsLoading)
                  Padding(
                    padding: const EdgeInsets.only(top: Spacing.xs),
                    child: Text('加载相册中…',
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(color: theme.colorScheme.outline)),
                  ),
              ]),
            ),
          if (_media.isNotEmpty)
            ..._buildMediaList(theme),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_error!,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.error)),
            ),
          const SizedBox(height: 10),
          // 2.4.1 第 12 项⑥：底部动作移入玻璃操作栏（存草稿 1/3 描边、
          // 发布/保存修改 2/3 实心；编辑态整行）；键盘电梯沿用外层
          // Padding(viewInsets) 电梯，只换皮不换骨。
          GlassActionBar(
            safeAreaBottom: false,
            cancelLabel: widget.isEdit ? null : '存草稿',
            onCancel: _draftSaving ? null : _saveDraft,
            saveLabel: widget.isEdit ? '保存修改' : '发布',
            // 2.4.10：发布/保存走三连变（对勾驻留 1s 后由
            // onMorphSuccess 关弹层）；busy 只服务存草稿。
            onSave: () {},
            morphOnSave: _submit,
            onMorphSuccess: () => Navigator.of(context).pop(),
            busy: _draftSaving,
          ),
        ]),
      ),
    );
  }

  String _albumLabel() {
    if (_albumsLoading) return '加载中…';
    if (_album == null) return '暂不分类';
    for (final a in _albums) {
      if (a.id == _album) return a.title;
    }
    return '暂不分类';
  }

  /// 媒体入口 tile（图标上文字下、淡紫底 + 紫描边）。
  Widget _mediaTile(ThemeData theme, IconData icon, String label,
      {Key? key, required VoidCallback? onTap}) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        height: 56,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
              color: theme.colorScheme.primary.withValues(alpha: 0.45)),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 20, color: theme.colorScheme.primary),
            const SizedBox(height: 4),
            Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: theme.colorScheme.primary)),
          ],
        ),
      ),
    );
  }

  String _fmtDuration(Duration d) =>
    '${d.inMinutes.toString().padLeft(2, '0')}:${d.inSeconds.remainder(60).toString().padLeft(2, '0')}';

  List<Widget> _buildMediaList(ThemeData theme) {
    final visualIndices = <int>[];
    final audioIndices = <int>[];
    for (var i = 0; i < _media.length; i++) {
      final m = _media[i];
      final mime = m.mime.isNotEmpty ? m.mime : _mimeFromName(m.localFile.name);
      if (mime.startsWith('audio/')) {
        audioIndices.add(i);
      } else {
        visualIndices.add(i);
      }
    }
    return [
      if (visualIndices.isNotEmpty) ...[
        const SizedBox(height: Spacing.gap),
        GridView.count(
          key: const Key('composer-media-grid'),
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          crossAxisCount: 4,
          childAspectRatio: 1,
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
          padding: EdgeInsets.zero,
          children: [
            for (final i in visualIndices) _buildVisualMediaTile(theme, i),
          ],
        ),
      ],
      if (audioIndices.isNotEmpty) ...[
        const SizedBox(height: Spacing.gap),
        for (final i in audioIndices)
          Container(
            key: ValueKey('composer-media-$i'),
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest
                  .withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            child: Row(children: [
              _audioThumb(_media[i], theme),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _media[i].localFile.name.isEmpty
                      ? '语音附件'
                      : _media[i].localFile.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ),
              IconButton(
                tooltip: '移除',
                visualDensity: VisualDensity.compact,
                onPressed: (_submitting || _draftSaving) ? null : () => _remove(i),
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: theme.colorScheme.error,
                ),
              ),
            ]),
          ),
      ],
    ];
  }

  Widget _audioThumb(ComposerMedia m, ThemeData theme) {
    const size = 44.0;
    final id = (m.uploadedId ?? '').trim();
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: SizedBox(
        width: size,
        height: size,
        child: id.isNotEmpty
            ? _ComposerAudioTile(mid: id)
            : _thumbPlaceholder(theme, Icons.graphic_eq_rounded),
      ),
    );
  }

  Widget _buildVisualMediaTile(ThemeData theme, int i) {
    final m = _media[i];
    final id = (m.uploadedId ?? '').trim();
    final mime = m.mime.isNotEmpty ? m.mime : _mimeFromName(m.localFile.name);
    final isVideo = mime.startsWith('video/');
    final uploadingActive = _submitting || _draftSaving;
    final showFeedback =
        m.uploadAnimating || m.uploadVisualComplete || (uploadingActive && id.isEmpty);

    Widget previewChild;
    if (id.isNotEmpty) {
      if (isVideo) {
        previewChild = Stack(
          fit: StackFit.expand,
          children: [
            VideoCardView(mid: id, size: 96),
            IgnorePointer(child: _videoPlayBadge()),
          ],
        );
      } else {
        previewChild = GestureDetector(
          key: ValueKey('composer-media-open-$id'),
          onTap: () => _openVisualPreview(i),
          child: MediaImageView(mid: id, size: 96),
        );
      }
    } else if (isVideo) {
      previewChild = GestureDetector(
        key: ValueKey('composer-media-open-$i'),
        onTap: () => _openVisualPreview(i),
        child: Container(
          color: theme.colorScheme.surfaceContainerHighest,
          alignment: Alignment.center,
          child: _videoPlayBadge(),
        ),
      );
    } else if (m.localFile.path.isNotEmpty) {
      previewChild = GestureDetector(
        key: ValueKey('composer-media-open-$i'),
        onTap: () => _openVisualPreview(i),
        child: Image.file(
          File(m.localFile.path),
          fit: BoxFit.cover,
          cacheWidth: 300,
          errorBuilder: (_, _, _) =>
              _thumbPlaceholder(theme, Icons.image_outlined),
        ),
      );
    } else {
      previewChild = _thumbPlaceholder(theme, Icons.image_outlined);
    }

    return Stack(
      key: ValueKey('composer-media-$i'),
      children: [
        Positioned.fill(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Stack(
              fit: StackFit.expand,
              children: [
                previewChild,
                if (showFeedback)
                  PhotoUploadFeedback(
                    key: ValueKey('composer-upload-fb-$i'),
                    progress: m.progress,
                    complete: m.uploadVisualComplete,
                  ),
              ],
            ),
          ),
        ),
        // 右上角小删除徽标：视觉 20×20，命中热区 40×40dp
        Positioned(
          right: 0,
          top: 0,
          child: GestureDetector(
            key: ValueKey('composer-media-remove-$i'),
            behavior: HitTestBehavior.opaque,
            onTap: uploadingActive ? null : () => _remove(i),
            child: SizedBox(
              width: 40,
              height: 40,
              child: Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 3, right: 3),
                  child: Container(
                    width: 20,
                    height: 20,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.black.withValues(alpha: 0.62),
                    ),
                    child: const Icon(
                      Icons.close_rounded,
                      size: 12,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _videoPlayBadge() => Center(
        child: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.black.withValues(alpha: 0.58),
          ),
          child: const Icon(
            Icons.play_arrow_rounded,
            size: 22,
            color: Colors.white,
          ),
        ),
      );

  void _openVisualPreview(int index) {
    final m = _media[index];
    final id = (m.uploadedId ?? '').trim();
    final mime = m.mime.isNotEmpty ? m.mime : _mimeFromName(m.localFile.name);
    if (mime.startsWith('video/')) {
      if (id.isNotEmpty) {
        Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => VideoPlayerPage(mid: id),
        ));
      } else if (m.localFile.path.isNotEmpty) {
        Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => VideoPlayerPage(localPath: m.localFile.path),
        ));
      }
      return;
    }
    if (id.isNotEmpty) {
      Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ImageViewerPage(
          images: <ChatMedia>[
            ChatMedia(id: id, name: m.localFile.name, mime: mime),
          ],
        ),
      ));
      return;
    }
    final localImagePaths = <String>[];
    var target = 0;
    for (var j = 0; j < _media.length; j++) {
      final item = _media[j];
      final itemMime =
          item.mime.isNotEmpty ? item.mime : _mimeFromName(item.localFile.name);
      if ((item.uploadedId ?? '').trim().isEmpty &&
          !itemMime.startsWith('video/') &&
          !itemMime.startsWith('audio/') &&
          item.localFile.path.isNotEmpty) {
        if (j == index) target = localImagePaths.length;
        localImagePaths.add(item.localFile.path);
      }
    }
    openLocalImageViewer(context, localImagePaths, initialIndex: target);
  }

  Widget _thumbPlaceholder(ThemeData theme, IconData icon) => Container(
        color: theme.colorScheme.surfaceContainerHighest,
        alignment: Alignment.center,
        child: Icon(icon, size: 20, color: theme.colorScheme.outline),
      );

  /// 只有本地文件名可用时按扩展名猜 MIME（新建态场景兜底）。
  String _mimeFromName(String name) {
    final n = name.toLowerCase();
    if (n.endsWith('.jpg') || n.endsWith('.jpeg') || n.endsWith('.png') ||
        n.endsWith('.gif') || n.endsWith('.webp') || n.endsWith('.heic')) {
      return 'image/*';
    }
    if (n.endsWith('.mp4') || n.endsWith('.mov') || n.endsWith('.m4v') ||
        n.endsWith('.webm')) {
      return 'video/*';
    }
    if (n.endsWith('.m4a') || n.endsWith('.mp3') || n.endsWith('.aac') ||
        n.endsWith('.wav') || n.endsWith('.ogg')) {
      return 'audio/*';
    }
    return '';
  }
}

/// 编辑态音频附件的试听块：点击走全局语音播放器（与聊天气泡同一套控制器，
/// 互斥播放由控制器保证）。
class _ComposerAudioTile extends ConsumerWidget {
  const _ComposerAudioTile({required this.mid});
  final String mid;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(voicePlaybackProvider);
    final playing = st.playing && st.playingMid == mid;
    return InkWell(
      key: ValueKey('composer-media-audio-$mid'),
      onTap: () => ref.read(voicePlaybackProvider.notifier).toggle(mid),
      child: Container(
        color: Theme.of(context).colorScheme.primaryContainer,
        alignment: Alignment.center,
        child: Icon(
          playing ? Icons.pause_circle_filled : Icons.play_circle_fill,
          size: 26,
          color: Theme.of(context).colorScheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
