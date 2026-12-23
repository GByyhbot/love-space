/// 传照片专属 sheet（2.4.1 第 16 项 / 2.9.5 图片/视频分开）：
/// 媒体区 = 虚线描边「图片」「视频」双格 + 已选缩略网格（视频播放徽标 +
/// 可移除）；图片默认走原图含定位链（pickOriginalImageFiles + ensurePhotoLocationPermission），
/// 视频走 pickVideoFile + validateUploadFile + uploadChatMedia（不带坐标）；
/// 相册选择框同第 12 项第 5 点（showSelectionSheet，首行「暂不分类」）。
/// 玻璃栏「上传 N 项」未选禁用；上传中「上传中…」双钮禁用；失败顶部
/// toast 原文；成功关 sheet + toast「已上传到相册」。
/// 提交：POST /api/records kind=post，body 只含 media+album（正文空），
/// client_id 幂等（失败重试复用同一 id）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show Dio;
import 'package:flutter/material.dart';

import '../../core/ui/glass_dialog.dart';

import '../../core/ui/photo_upload_feedback.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/local_video_poster.dart'
    show extractAndCacheLocalVideoPoster;
import '../../core/chat/chat_models.dart' show ChatLocalFile;
import 'photo_loc_gate.dart';
import '../../core/chat/chat_repository.dart' show newChatClientId;
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../chat/video_player_page.dart' show VideoPlayerPage;
import 'image_viewer.dart' show openLocalImageViewer;
import '../../core/ui/apple_ui.dart';
import '../../core/ui/selection_sheet.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_widgets.dart' show GlassActionBar;
import 'composer_sheet.dart' show AlbumChoice, ComposerMedia, fetchAlbumList,
    pickOriginalImageFiles, pickVideoFile;

Future<String> _photoHash(String path) => Isolate.run(() async {
  return (await sha256.bind(File(path).openRead()).first).toString();
});

/// 打开传照片 sheet（发布抽屉「传照片」与相册页上传入口共用）。
/// [initialAlbum] 非空时预选对应相册分类；上传成功返回 true。
Future<bool?> showPhotoUploadSheet(
  BuildContext context, {
  String? initialAlbum,
}) {
  return showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    builder: (_) => PhotoUploadSheet(initialAlbum: initialAlbum),
  );
}

/// 同一弹窗内，相册与有序附件共同确定一次提交。改动后再改回来也能复用原编号。
class AlbumSubmissions {
  final _ids = <String, String>{};

  String idFor(String? album, List<String> media) =>
      _ids.putIfAbsent(jsonEncode([album ?? '', media]), newChatClientId);

  bool accepts(Object? response, String? album, List<String> media) {
    if (response is! Map || response['kind'] != 'post' ||
        response['id'] is! String || (response['id'] as String).trim().isEmpty ||
        response['client_id'] != idFor(album, media)) {
      return false;
    }
    final body = response['body'];
    if (body is! Map || body['album_only'] != true ||
        (body['album'] ?? '') != (album ?? '')) {
      return false;
    }
    final saved = body['media'];
    return saved is List && jsonEncode(saved) == jsonEncode(media.toSet().toList());
  }
}

class PhotoUploadSheet extends ConsumerStatefulWidget {
  const PhotoUploadSheet({super.key, this.initialAlbum});

  /// 非空时预选对应相册分类（如相册页当前相册 / 空相册「上传到本相册」）。
  final String? initialAlbum;

  @override
  ConsumerState<PhotoUploadSheet> createState() => _PhotoUploadSheetState();
}

class _PhotoUploadSheetState extends ConsumerState<PhotoUploadSheet> {
  final _media = <ComposerMedia>[];
  String? _album; // 选中相册 id；null=暂不分类
  List<AlbumChoice> _albums = const [];
  bool _albumsLoading = true;
  bool _uploading = false;
  String? _error;

  final _submissions = AlbumSubmissions();

  @override
  void initState() {
    super.initState();
    final init = widget.initialAlbum?.trim();
    if (init != null && init.isNotEmpty) {
      _album = init;
    }
    Future.microtask(_fetchAlbums);
  }

  void _toast(String msg, {ChatToastTone tone = ChatToastTone.info}) {
    ref.read(chatToastProvider.notifier).show(msg, tone: tone);
  }

  Future<void> _fetchAlbums() async {
    try {
      final list = await fetchAlbumList(() => ref.read(dioProvider.future));
      if (!mounted) return;
      setState(() {
        _albums = list;
        _albumsLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _albumsLoading = false);
    }
  }

  /// 2.9.2/2.9.4/2.9.5 图片默认原图入口：权限网关 → 系统选图 + MediaStore 补查原图定位。
  Future<void> _pickOriginal() async {
    // 拒绝也照常打开选图（只是这次可能没定位），不阻断、不反复弹。
    await ensurePhotoLocationPermission(ref, context);
    if (!mounted) return;
    final picked = await pickOriginalImageFiles();
    if (picked.isEmpty || !mounted || _uploading) return;
    for (final f in picked) {
      final bytes = await File(f.path).length();
      if (!mounted || _uploading) return;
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
  }

  /// 2.9.5 视频入口：只选视频，不走原图定位链（视频不带坐标）。
  Future<void> _pickVideo() async {
    final v = await pickVideoFile();
    if (v == null || !mounted) return;
    final bytes = await File(v.path).length();
    if (!mounted || _uploading) return;
    final err = validateUploadFile(v.name, bytes);
    if (err != null) {
      _toast('${v.name}：$err', tone: ChatToastTone.warning);
      return;
    }
    setState(() => _media
        .add(ComposerMedia(localFile: ChatLocalFile(path: v.path, name: v.name))));
    if (_media.length > maxMediaPerRecord) {
      _toast('一条记录最多 $maxMediaPerRecord 个附件，多出的已忽略',
          tone: ChatToastTone.warning);
      setState(() {
        while (_media.length > maxMediaPerRecord) {
          _media.removeLast();
        }
      });
    }
  }

  void _remove(int i) => setState(() => _media.removeAt(i));

  bool _isVideo(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.mp4') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.avi') ||
        lower.endsWith('.webm') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.3gp');
  }

  String? _stage;

  Future<bool> _checkPhotos(Dio dio, Map<ComposerMedia, String> hashes) async {
    final files = <String, int>{};
    final redundant = <ComposerMedia>{};
    for (final m in _media) {
      if (m.uploadedId != null || _isVideo(m.localFile.name)) continue;
      final file = File(m.localFile.path);
      final digest = await _photoHash(file.path);
      if (!mounted) return false;
      hashes[m] = digest;
      if (files.containsKey(digest)) redundant.add(m);
      files[digest] = await file.length();
    }
    if (files.isEmpty) return true;
    var complete = false;
    final existing = <String>{};
    try {
      final response = await dio.post('/api/photos/duplicates', data: {
        'files': [
          for (final entry in files.entries)
            {'digest': entry.key, 'size': entry.value},
        ],
      });
      final data = readPayload<Map>(response);
      existing.addAll((data['duplicates'] as List).whereType<String>());
      complete = data['complete'] == true;
    } catch (_) {
      // 旧服务器或读取失败时提示检查范围，仍允许本人决定是否继续。
    }
    if (!mounted) return false;
    final matches = hashes.keys.where((m) => existing.contains(hashes[m])).toSet();
    final skip = {...redundant, ...matches};
    if (skip.isEmpty && complete) return true;
    final decision = await showGlassDialog<int>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: Text(skip.isEmpty ? '未完成相册查重' : '发现 ${skip.length} 张重复照片'),
        content: Text([
          if (redundant.isNotEmpty) '本次选择中有 ${redundant.length} 张内容重复，只保留第一份。',
          if (matches.isNotEmpty) '普通相册已有 ${existing.length} 张相同原图，可跳过或再上传一份。',
          if (!complete) '部分原图无法核对，继续上传可能产生重复。',
          ...skip.take(3).map((m) => m.localFile.name),
        ].join('\n')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('返回')),
          if (matches.isNotEmpty)
            TextButton(onPressed: () => Navigator.pop(ctx, 1), child: const Text('保留已有照片并上传')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 2),
            child: Text(skip.isEmpty ? '继续上传' : '跳过重复'),
          ),
        ],
      ),
    );
    if (!mounted || decision == null) return false;
    setState(() => _media.removeWhere((decision == 1 ? redundant : skip).contains));
    if (_media.isEmpty) {
      _toast('已跳过所有重复照片');
      return false;
    }
    return true;
  }

  Future<void> _submit() async {
    if (_uploading || _media.isEmpty) return;
    setState(() { _uploading = true; _error = null; });
    try {
      // 多张并行上传 + 最低可见时长动画：每张各自播放进度与完成勾，全部走完再发布关层。
      final dio = await ref.read(dioProvider.future);
      if (!mounted) return;
      final hashes = <ComposerMedia, String>{};
      setState(() => _stage = '正在核对照片内容…');
      if (!await _checkPhotos(dio, hashes) || !mounted) {
        if (mounted) setState(() { _uploading = false; _stage = null; });
        return;
      }
      setState(() => _stage = null);
      final motion = context.motionOn;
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
      // 并发上限 2 + 流式上传（MultipartFile.fromFile），避免多张原图/大视频同时读入堆内存 OOM。
      const maxConcurrent = 2;
      var cursor = 0;
      Object? firstError;
      StackTrace? firstStack;
      Future<void> worker() async {
        while (mounted && cursor < pendingIndices.length) {
          final idx = pendingIndices[cursor++];
          final m = _media[idx];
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
              motionOn: motion,
              upload: (onRealProgress) => uploadChatMediaFile(
                dio,
                m.localFile.path,
                m.localFile.name,
                gpsLat: m.localFile.gpsLat,
                gpsLng: m.localFile.gpsLng,
                albumUpload: true,
                contentDigest: hashes[m],
                onResume: (bytes) {
                  if (mounted) {
                    setState(() => _stage = '从已上传的 ${(bytes / 1048576).toStringAsFixed(1)} MB 继续');
                  }
                },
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
            if (_isVideo(m.localFile.name)) {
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
      if (!mounted) return;
      if (firstError != null) {
        Error.throwWithStackTrace(firstError!, firstStack!);
      }
      final uploadedIds = ids.whereType<String>().toList(growable: false);
      if (uploadedIds.length != _media.length || uploadedIds.isEmpty) {
        throw const MediaValidationError('附件尚未全部上传，请重试');
      }
      // 发布：kind=post，body 只含 media+album（正文空）+ album_only=true
      // （2.4.2 传照片专属标记：服务端按它把记录从一切动态列表里滤掉，
      // 只留相册；正常发动态绝不带此键——差异由 settings_242 护栏钉死）、
      // client_id 幂等。
      final r = await dio.post('/api/records', data: {
        'kind': 'post',
        'body': {
          'media': uploadedIds,
          if (_album != null && _album!.isNotEmpty) 'album': _album,
          'album_only': true,
        },
        'client_id': _submissions.idFor(_album, uploadedIds),
      });
      if ((r.statusCode ?? 500) >= 400) {
        final data = r.data;
        final msg = (data is Map && data['detail'] != null)
            ? data['detail'].toString()
            : '上传失败，请重试';
        if (!mounted) return;
        setState(() { _error = msg; _uploading = false; });
        _toast(msg, tone: ChatToastTone.error);
        return;
      }
      if (!mounted) return;
      if (writeResponseError(r) != null || !_submissions.accepts(r.data, _album, uploadedIds)) {
        throw const MediaValidationError('未能确认相册保存结果，请保持选择不变并重试');
      }
      _toast('已上传到相册', tone: ChatToastTone.success);
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      final msg = e is MediaValidationError ? e.message : errorDetail(e);
      setState(() { _error = msg; _uploading = false; });
      _toast(msg, tone: ChatToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppleSheetContainer(
      title: '传照片',
      onClose: _uploading ? () {} : () => Navigator.of(context).pop(),
      maxHeightFactor: 0.9,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // 媒体区：虚线「图片」「视频」双格 + 已选缩略网格（视频播放徽标 +
        // 可移除；上传中进度条）。🔴 限高容器：min Column 内 Flexible 包
        // shrinkWrap GridView 会取内容全高溢出（C 组门禁 widget 场景抓出），
        // 用 maxHeight 0.35 屏高夹住，内容少收缩、多滚动。
        ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.35),
          child: GridView.count(
            key: const Key('photo-upload-grid'),
            shrinkWrap: true,
            crossAxisCount: 4,
            childAspectRatio: 1,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            padding: EdgeInsets.zero,
            children: [
              // 虚线图片添加格（默认走原图含定位链）
              InkWell(
                key: const Key('photo-add-image'),
                borderRadius: BorderRadius.circular(12),
                onTap: _uploading ? null : _pickOriginal,
                child: CustomPaint(
                  painter: _DashedRectPainter(
                      color: theme.colorScheme.outline.withValues(alpha: 0.7)),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.image_rounded, size: 22,
                          color: theme.colorScheme.primary),
                      const SizedBox(height: 2),
                      Text('图片',
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.colorScheme.primary)),
                    ],
                  ),
                ),
              ),
              // 虚线视频添加格（走现有视频通道，不带坐标）
              InkWell(
                key: const Key('photo-add-video'),
                borderRadius: BorderRadius.circular(12),
                onTap: _uploading ? null : _pickVideo,
                child: CustomPaint(
                  painter: _DashedRectPainter(
                      color: theme.colorScheme.outline.withValues(alpha: 0.7)),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.videocam_rounded, size: 22,
                          color: theme.colorScheme.primary),
                      const SizedBox(height: 2),
                      Text('视频',
                          style: theme.textTheme.labelSmall
                              ?.copyWith(color: theme.colorScheme.primary)),
                    ],
                  ),
                ),
              ),
              for (var i = 0; i < _media.length; i++)
                _buildMediaTile(theme, i),
            ],
          ),
        ),
        // 相册分类选择框（同第 12 项第 5 点）。
        if (_albums.isNotEmpty || _albumsLoading)
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 4),
            child: InkWell(
              key: const Key('photo-album-field'),
              borderRadius: BorderRadius.circular(12),
              onTap: _albumsLoading || _uploading
                  ? null
                  : () async {
                      final picked = await showSelectionSheet<String>(
                        context: context,
                        title: '相册分类',
                        selected: _album ?? '',
                        options: [
                          const SelectionOption(value: '', label: '暂不分类'),
                          for (final a in _albums)
                            SelectionOption(value: a.id, label: a.title),
                        ],
                      );
                      if (mounted && picked != null && !_uploading) {
                        setState(() => _album = picked);
                      }
                    },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(children: [
                  Text('相册', style: theme.textTheme.labelSmall),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(_albumLabel(),
                        textAlign: TextAlign.end,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium),
                  ),
                  const SizedBox(width: 6),
                  Icon(Icons.chevron_right_rounded,
                      size: 18, color: theme.colorScheme.outline),
                ]),
              ),
            ),
          ),
        if (_uploading && _stage != null)
          Text(_stage!, style: theme.textTheme.bodySmall),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_error!,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.error)),
          ),
        const SizedBox(height: 10),
        // 玻璃栏：取消 1/3 + 「上传 N 项」2/3；未选禁用、上传中双钮禁用
        // （保存钮文案切「上传中…」，不用 busy spinner 以保文字提示）。
        GlassActionBar(
          safeAreaBottom: false,
          cancelLabel: '取消',
          onCancel: () {
            if (!_uploading) Navigator.of(context).pop();
          },
          saveLabel: _uploading
              ? '上传中…'
              : _media.any((m) => m.uploadFailed)
                  ? '重试失败（${_media.where((m) => m.uploadFailed).length} 项）'
                  : '上传 ${_media.length} 项',
          onSave: _submit,
          saveEnabled: !_uploading && _media.isNotEmpty,
        ),
      ]),
    );
  }

  Widget _buildMediaTile(ThemeData theme, int i) {
    final item = _media[i];
    final isVideo = _isVideo(item.localFile.name);
    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(
          key: ValueKey('photo-upload-preview-$i'),
          onTap: () => _previewAt(i),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Stack(fit: StackFit.expand, children: [
              if (!isVideo)
                Image.file(
                  File(item.localFile.path),
                  fit: BoxFit.cover,
                  cacheWidth: 300,
                  errorBuilder: (_, _, _) => Container(
                    color: theme.colorScheme.surfaceContainerHighest,
                    child: Icon(Icons.broken_image_rounded,
                        size: 22, color: theme.colorScheme.outline),
                  ),
                )
              else
                Container(
                  color: theme.colorScheme.surfaceContainerHighest,
                  alignment: Alignment.center,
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
                ),
              if (item.uploadAnimating ||
                  item.uploadVisualComplete ||
                  (_uploading && item.uploadedId == null && !item.uploadFailed))
                PhotoUploadFeedback(
                  key: ValueKey('${item.localFile.path}#$i'),
                  progress: item.progress,
                  complete: item.uploadVisualComplete,
                )
              else if (item.uploadFailed)
                Container(
                  color: Colors.black.withValues(alpha: 0.48),
                  alignment: Alignment.center,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.error,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      '失败·重试',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ),
      // 右上角小删除徽标：视觉 20×20，命中热区 40×40dp
      Positioned(
        right: 0,
        top: 0,
        child: GestureDetector(
          key: ValueKey('photo-upload-remove-$i'),
          behavior: HitTestBehavior.opaque,
          onTap: _uploading ? null : () => _remove(i),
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
    ]);
  }

  void _previewAt(int index) {
    final item = _media[index];
    if (_isVideo(item.localFile.name)) {
      if (item.localFile.path.isEmpty) return;
      Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => VideoPlayerPage(localPath: item.localFile.path),
      ));
      return;
    }
    final imagePaths = <String>[];
    var target = 0;
    for (var j = 0; j < _media.length; j++) {
      if (!_isVideo(_media[j].localFile.name) &&
          _media[j].localFile.path.isNotEmpty) {
        if (j == index) target = imagePaths.length;
        imagePaths.add(_media[j].localFile.path);
      }
    }
    openLocalImageViewer(context, imagePaths, initialIndex: target);
  }

  String _albumLabel() {
    if (_albumsLoading) return '加载中…';
    if (_album == null || _album!.isEmpty) return '暂不分类';
    for (final a in _albums) {
      if (a.id == _album) return a.title;
    }
    return '暂不分类';
  }
}

/// 虚线圆角描边（添加格用）：沿 RRect 路径等步长画短划。
class _DashedRectPainter extends CustomPainter {
  _DashedRectPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final rrect = RRect.fromRectAndRadius(
        Offset.zero & size, const Radius.circular(12));
    final path = Path()..addRRect(rrect);
    const dashW = 6.0, gapW = 4.0;
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final end = (dist + dashW) > metric.length
            ? metric.length
            : dist + dashW;
        canvas.drawPath(metric.extractPath(dist, end), paint);
        dist += dashW + gapW;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedRectPainter oldDelegate) =>
      oldDelegate.color != color;
}
