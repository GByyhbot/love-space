/// 2.4.12 / 2.9.9：发布器「音乐」入口选择单。
/// 底部弹层 + 页签分段器（音乐库 | 在线音乐 | 本地上传），与 2.4.1 showFormSheet 家族同语言。
/// · 音乐库 = kind='music' 记录（togetherControllerProvider 同源 provider）；
/// · 在线音乐 = 复用 chat/song_picker_sheet.dart 的 searchOnlineMusic（GET /api/music/search）；
/// · 本地上传（2.9.9）= file_picker 选音频（FileType.audio，支持多选）→ validateUploadFile +
///   uploadChatMedia → togetherController.add('music', {'title': ..., 'content': ..., 'media': [mid]})
///   落库成 kind='music'，自动进库并切回「音乐库」立即可选。
/// 返回 song Map {title,artist,mid,src,art,dur}；在线歌先落库再引用。
library;

import 'dart:convert' show latin1, utf8;
import 'dart:io' show File;
import 'dart:math' as math;

import 'package:dio/dio.dart' show Dio;
import 'package:file_picker/file_picker.dart' show FilePicker, FileType;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_media.dart'
    show MediaValidationError, uploadChatMedia, validateUploadFile;
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../chat/song_picker_sheet.dart'
    show MusicSearchResult, importOnlineMusicToLibrary, searchOnlineMusic;
import '../together/music_settings_sheet.dart' show musicSources;
import '../together/together_controller.dart' show togetherControllerProvider;

/// 待上传的本地音频文件描述符（便于生产 picker 与单测注入共用同一处理管线）。
class PickedLocalAudio {
  const PickedLocalAudio({
    required this.filename,
    this.bytes,
    this.path,
  });

  final String filename;
  final List<int>? bytes;
  final String? path;
}

typedef LocalAudioPicker = Future<List<PickedLocalAudio>> Function();
typedef LocalAudioUploader = Future<String> Function(
  Dio dio,
  String filename,
  List<int> bytes, {
  void Function(double progress)? onProgress,
});

/// 从音频文件名 + 字节头部/尾部提取歌曲标题与歌手：
/// · 默认标题为去除路径与最后扩展名后的文件名（为空兜底「未命名音频」），歌手默认空串；
/// · 若可读到 ID3v2（TIT2/TPE1 或 v2.2 TT2/TP1）或 ID3v1（末尾 TAG）标签则优先采用；
/// · 任意异常或不可读编码静默回退默认文件名口径，绝不抛错卡住上传。
({String title, String artist}) extractLocalAudioMeta(
  String filename,
  List<int> bytes,
) {
  final fallbackTitle = _stripFilenameExt(filename);
  var tagTitle = '';
  var tagArtist = '';

  try {
    if (bytes.length >= 10 &&
        bytes[0] == 0x49 &&
        bytes[1] == 0x44 &&
        bytes[2] == 0x33) {
      // ID3v2 header
      final verMajor = bytes[3];
      final flags = bytes[5];
      final tagSize = _decodeSynchsafe(bytes, 6);
      final tagEnd = math.min(10 + tagSize, bytes.length);
      var pos = 10;

      // 跳过扩展头（ID3v2.3 / 2.4）
      if ((flags & 0x40) != 0 && verMajor >= 3 && pos + 4 <= tagEnd) {
        final extSize = verMajor == 4
            ? _decodeSynchsafe(bytes, pos)
            : _decodeUint32BE(bytes, pos) + 4;
        if (extSize >= 4) pos += extSize;
      }

      if (verMajor == 2) {
        while (pos + 6 <= tagEnd) {
          if (bytes[pos] == 0) break;
          final frameId = latin1.decode(bytes.sublist(pos, pos + 3));
          final frameSize =
              (bytes[pos + 3] << 16) | (bytes[pos + 4] << 8) | bytes[pos + 5];
          pos += 6;
          if (frameSize <= 0 || pos + frameSize > tagEnd) break;
          if (frameId == 'TT2' || frameId == 'TP1') {
            final decoded = _decodeId3TextPayload(
                bytes.sublist(pos, pos + frameSize));
            if (frameId == 'TT2' && decoded.isNotEmpty && tagTitle.isEmpty) {
              tagTitle = decoded;
            } else if (frameId == 'TP1' &&
                decoded.isNotEmpty &&
                tagArtist.isEmpty) {
              tagArtist = decoded;
            }
          }
          pos += frameSize;
        }
      } else if (verMajor >= 3) {
        while (pos + 10 <= tagEnd) {
          if (bytes[pos] == 0) break;
          final frameId = latin1.decode(bytes.sublist(pos, pos + 4));
          final frameSize = verMajor == 4
              ? _decodeSynchsafe(bytes, pos + 4)
              : _decodeUint32BE(bytes, pos + 4);
          pos += 10;
          if (frameSize <= 0 || pos + frameSize > tagEnd) break;
          if (frameId == 'TIT2' || frameId == 'TPE1') {
            final decoded = _decodeId3TextPayload(
                bytes.sublist(pos, pos + frameSize));
            if (frameId == 'TIT2' && decoded.isNotEmpty && tagTitle.isEmpty) {
              tagTitle = decoded;
            } else if (frameId == 'TPE1' &&
                decoded.isNotEmpty &&
                tagArtist.isEmpty) {
              tagArtist = decoded;
            }
          }
          pos += frameSize;
        }
      }
    }

    // 仅当 ID3v2 没拿到有效信息时再看尾部 ID3v1 (128 bytes 'TAG...')
    if ((tagTitle.isEmpty || tagArtist.isEmpty) && bytes.length >= 128) {
      final start = bytes.length - 128;
      if (bytes[start] == 0x54 &&
          bytes[start + 1] == 0x41 &&
          bytes[start + 2] == 0x47) {
        if (tagTitle.isEmpty) {
          tagTitle = _decodeId3v1Field(bytes.sublist(start + 3, start + 33));
        }
        if (tagArtist.isEmpty) {
          tagArtist = _decodeId3v1Field(bytes.sublist(start + 33, start + 63));
        }
      }
    }
  } catch (_) {
    // 元数据损坏或非常规编码直接回退文件名口径
    tagTitle = '';
    tagArtist = '';
  }

  return (
    title: tagTitle.isNotEmpty ? tagTitle : fallbackTitle,
    artist: tagArtist,
  );
}

String _stripFilenameExt(String filename) {
  var base = filename.trim();
  final slash = math.max(base.lastIndexOf('/'), base.lastIndexOf('\\'));
  if (slash >= 0) base = base.substring(slash + 1);
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot);
  final clean = base.trim();
  return clean.isNotEmpty ? clean : '未命名音频';
}

int _decodeSynchsafe(List<int> b, int offset) =>
    ((b[offset] & 0x7f) << 21) |
    ((b[offset + 1] & 0x7f) << 14) |
    ((b[offset + 2] & 0x7f) << 7) |
    (b[offset + 3] & 0x7f);

int _decodeUint32BE(List<int> b, int offset) =>
    ((b[offset] & 0xff) << 24) |
    ((b[offset + 1] & 0xff) << 16) |
    ((b[offset + 2] & 0xff) << 8) |
    (b[offset + 3] & 0xff);

String _decodeId3TextPayload(List<int> payload) {
  if (payload.isEmpty) return '';
  final enc = payload[0];
  final raw = payload.sublist(1);
  if (raw.isEmpty) return '';
  switch (enc) {
    case 0: // ISO-8859-1 / Latin-1
      return _cleanTagText(latin1.decode(raw, allowInvalid: true));
    case 1: // UTF-16 with BOM
      return _cleanTagText(_decodeUtf16(raw, bigEndianByDefault: false));
    case 2: // UTF-16BE without BOM
      return _cleanTagText(_decodeUtf16(raw, bigEndianByDefault: true));
    case 3: // UTF-8
      return _cleanTagText(utf8.decode(raw, allowMalformed: true));
    default:
      return _cleanTagText(utf8.decode(raw, allowMalformed: true));
  }
}

String _decodeUtf16(List<int> bytes, {required bool bigEndianByDefault}) {
  var start = 0;
  var bigEndian = bigEndianByDefault;
  if (bytes.length >= 2) {
    if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
      bigEndian = true;
      start = 2;
    } else if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
      bigEndian = false;
      start = 2;
    }
  }
  final units = <int>[];
  for (var i = start; i + 1 < bytes.length; i += 2) {
    final unit = bigEndian
        ? ((bytes[i] << 8) | bytes[i + 1])
        : (bytes[i] | (bytes[i + 1] << 8));
    if (unit == 0) break;
    units.add(unit);
  }
  return String.fromCharCodes(units);
}

String _decodeId3v1Field(List<int> slice) {
  final end = slice.indexOf(0);
  final trimmed = end >= 0 ? slice.sublist(0, end) : slice;
  if (trimmed.isEmpty) return '';
  try {
    return _cleanTagText(utf8.decode(trimmed, allowMalformed: false));
  } catch (_) {
    return _cleanTagText(latin1.decode(trimmed, allowInvalid: true));
  }
}

String _cleanTagText(String raw) {
  final nul = raw.indexOf('\x00');
  final cut = nul >= 0 ? raw.substring(0, nul) : raw;
  return cut.replaceAll('\x00', '').trim();
}

Future<List<PickedLocalAudio>> _defaultPickAudioFiles() async {
  final res = await FilePicker.platform.pickFiles(
    type: FileType.audio,
    allowMultiple: true,
    withData: true,
  );
  if (res == null || res.files.isEmpty) return const [];
  return [
    for (final f in res.files)
      PickedLocalAudio(filename: f.name, bytes: f.bytes, path: f.path),
  ];
}

Future<String> _defaultUploadMedia(
  Dio dio,
  String filename,
  List<int> bytes, {
  void Function(double progress)? onProgress,
}) =>
    uploadChatMedia(dio, filename, bytes, onProgress: onProgress);

/// 打开选择单，返回选中的 song Map（null=取消/移除由调用方处理）。
Future<Map<String, dynamic>?> showComposerSongSheet(BuildContext context) {
  return showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    backgroundColor: Colors.transparent,
    builder: (_) => const ComposerSongSheet(),
  );
}

class ComposerSongSheet extends ConsumerStatefulWidget {
  const ComposerSongSheet({
    super.key,
    this.pickAudioFiles,
    this.uploadMedia,
  });

  final LocalAudioPicker? pickAudioFiles;
  final LocalAudioUploader? uploadMedia;

  @override
  ConsumerState<ComposerSongSheet> createState() => _ComposerSongSheetState();
}

class _ComposerSongSheetState extends ConsumerState<ComposerSongSheet> {
  int _tab = 0; // 0=音乐库 1=在线音乐 2=本地上传
  String _source = '';
  final _query = TextEditingController();
  List<MusicSearchResult> _online = const [];
  bool _searching = false;
  bool _uploadingLocal = false;
  String? _uploadStatus;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ref.read(togetherControllerProvider).records.isEmpty) {
        ref.read(togetherControllerProvider.notifier).bootstrap();
      }
    });
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _toast(String msg, {ChatToastTone tone = ChatToastTone.info}) {
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(msg, tone: tone);
  }

  Future<void> _search() async {
    final q = _query.text.trim();
    if (q.isEmpty) return;
    setState(() => _searching = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final (items, err) = await searchOnlineMusic(dio, q, source: _source);
      if (mounted) {
        setState(() {
          _online = items;
          _error = err;
          _searching = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = '搜索失败，稍后再试';
          _searching = false;
        });
      }
    }
  }

  Future<void> _uploadLocalSongs() async {
    if (_uploadingLocal) return;
    setState(() {
      _uploadingLocal = true;
      _error = null;
      _uploadStatus = '正在选择音频…';
    });

    var uploadedCount = 0;
    String? lastError;

    try {
      final picker = widget.pickAudioFiles ?? _defaultPickAudioFiles;
      final picked = await picker();
      if (!mounted) return;
      if (picked.isEmpty) {
        setState(() {
          _uploadingLocal = false;
          _uploadStatus = null;
        });
        return;
      }

      final dio = await ref.read(api.dioProvider.future);
      final uploader = widget.uploadMedia ?? _defaultUploadMedia;

      for (var i = 0; i < picked.length; i++) {
        final item = picked[i];
        List<int> bytes = item.bytes ?? const [];
        if (bytes.isEmpty && item.path != null && item.path!.isNotEmpty) {
          bytes = await File(item.path!).readAsBytes();
        }
        if (bytes.isEmpty) {
          lastError = '「${item.filename}」读取失败或为空文件';
          _toast(lastError, tone: ChatToastTone.error);
          continue;
        }

        final checkErr = validateUploadFile(item.filename, bytes.length);
        if (checkErr != null) {
          lastError = '${item.filename}：$checkErr';
          _toast(lastError, tone: ChatToastTone.error);
          continue;
        }

        if (mounted) {
          setState(() {
            _uploadStatus =
                '正在上传 (${i + 1}/${picked.length})：${item.filename}';
          });
        }

        try {
          final mid = await uploader(
            dio,
            item.filename,
            bytes,
            onProgress: (p) {
              if (!mounted) return;
              final pct = (p * 100).clamp(0, 100).round();
              setState(() {
                _uploadStatus =
                    '正在上传 (${i + 1}/${picked.length})：${item.filename} $pct%';
              });
            },
          );

          final meta = extractLocalAudioMeta(item.filename, bytes);
          // 复用 kind='music' 落库机制：未挂上前该媒体不会进库，失败时 media 保留
          // attached=0（后台 worker 跳过转码并在 24h 后自动清理）。
          final addErr =
              await ref.read(togetherControllerProvider.notifier).add('music', {
            'title': meta.title,
            'content': meta.artist,
            'media': [mid],
          });
          if (addErr != null) {
            lastError = '写入歌单失败：$addErr';
            _toast(lastError, tone: ChatToastTone.error);
            continue;
          }
          uploadedCount++;
        } catch (e) {
          final msg = e is MediaValidationError ? e.message : api.errorDetail(e);
          lastError = '上传失败：$msg';
          _toast(lastError, tone: ChatToastTone.error);
        }
      }
    } catch (e) {
      final msg = e is MediaValidationError ? e.message : api.errorDetail(e);
      lastError = '上传失败：$msg';
      _toast(lastError, tone: ChatToastTone.error);
    }

    if (!mounted) return;
    if (uploadedCount > 0) {
      _toast(
        uploadedCount == 1
            ? '已上传并放入音乐库'
            : '已上传 $uploadedCount 首并放入音乐库',
        tone: ChatToastTone.success,
      );
      setState(() {
        _uploadingLocal = false;
        _uploadStatus = null;
        _error = lastError;
        _tab = 0; // 自动切回音乐库立即可选
      });
    } else {
      setState(() {
        _uploadingLocal = false;
        _uploadStatus = null;
        if (lastError != null) _error = lastError;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final songs = ref
        .watch(togetherControllerProvider)
        .records
        .where((r) => r.kind == 'music')
        .toList();
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      maxChildSize: 0.92,
      minChildSize: 0.4,
      builder: (context, scrollCtrl) => AppleSheetContainer(
        title: '选一首歌',
        onClose: () => Navigator.of(context).pop(),
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Column(children: [
          // 页签分段器（音乐库 | 在线音乐 | 本地上传）
          Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(AppRadius.sm)),
            child: Row(children: [
              Expanded(
                child: _tabButton(0, '音乐库', key: const Key('song-tab-library')),
              ),
              Expanded(
                child: _tabButton(1, '在线音乐', key: const Key('song-tab-online')),
              ),
              Expanded(
                child: _tabButton(2, '本地上传', key: const Key('song-tab-local')),
              ),
            ]),
          ),
          const SizedBox(height: 10),
          if (_tab == 1) ...[
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _query,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    hintText: '搜歌名或歌手，例如：晚安',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _searching ? null : _search,
                child: Text(_searching ? '搜索中' : '搜索'),
              ),
            ]),
            const SizedBox(height: 6),
            SingleChildScrollView(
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
                        if (_query.text.trim().isNotEmpty) _search();
                      },
                    ),
                  ),
              ]),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: TextStyle(color: cs.error)),
            ),
          const SizedBox(height: 8),
          Expanded(
            child: switch (_tab) {
              0 => _libraryList(songs, scrollCtrl),
              1 => _onlineList(scrollCtrl),
              _ => _localUploadPane(context),
            },
          ),
        ]),
      ),
    );
  }

  Widget _tabButton(int idx, String label, {Key? key}) => ChoiceChip(
        key: key,
        showCheckmark: false,
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        label: Center(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        selected: _tab == idx,
        onSelected: _uploadingLocal ? null : (_) => setState(() => _tab = idx),
      );

  Widget _libraryList(List records, ScrollController ctrl) {
    if (records.isEmpty) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('音乐库还是空的，先去上传或搜一首吧。'),
          const SizedBox(height: 12),
          FilledButton.tonalIcon(
            onPressed: () => setState(() => _tab = 2),
            icon: const Icon(Icons.upload_file_rounded),
            label: const Text('从本地上传音频'),
          ),
        ]),
      );
    }
    return ListView.builder(
      controller: ctrl,
      itemCount: records.length,
      itemBuilder: (_, i) {
        final r = records[i];
        final rawSong = r.body['song'];
        final song = rawSong is Map ? rawSong : const {};
        final online = (song['src'] ?? '').toString().isNotEmpty;
        final artist = online
            ? (song['artist'] ?? '').toString()
            : (r.body['content'] ?? '').toString();
        final result = Map<String, dynamic>.from(song);
        result['title'] ??= (r.body['title'] ?? '').toString();
        result['artist'] ??= artist;
        if (r.audioMid.isNotEmpty) result['mid'] = r.audioMid;
        result.putIfAbsent('src', () => '');
        result.putIfAbsent('art', () => '');
        result.putIfAbsent('dur', () => 0);
        return ListTile(
          title: Text(result['title'].toString(), maxLines: 1),
          subtitle: artist.isEmpty ? null : Text(artist, maxLines: 1),
          onTap: () => Navigator.of(context).pop(result),
        );
      },
    );
  }

  Widget _onlineList(ScrollController ctrl) {
    if (_online.isEmpty) {
      return const Center(child: Text('搜一首歌，点选即挂到动态上。'));
    }
    return ListView.builder(
      controller: ctrl,
      itemCount: _online.length,
      itemBuilder: (_, i) {
        final it = _online[i];
        return ListTile(
          title: Text(it.title, maxLines: 1),
          subtitle: Text(it.artist, maxLines: 1),
          onTap: () async {
            _toast('正在下载「${it.title}」到音乐库…');
            try {
              final dio = await ref.read(api.dioProvider.future);
              final imported =
                  await importOnlineMusicToLibrary(dio, it, addToPlaylist: true);
              final mid = (imported?['mid'] ?? '').toString();
              if (mid.isNotEmpty) {
                await ref.read(togetherControllerProvider.notifier).load();
                final dedup = imported?['deduplicated'] == true;
                _toast(dedup ? '已选用音乐库歌曲' : '已自动下载到音乐库并选用',
                    tone: ChatToastTone.success);
                if (mounted) {
                  Navigator.of(context).pop({
                    'title': it.title,
                    'artist': it.artist,
                    'mid': mid,
                    'provider': it.provider,
                    'song_id': it.id,
                    'src': it.preview,
                    'art': it.art,
                    'dur': (imported?['dur'] as num?)?.round() ?? it.dur.round(),
                  });
                }
                return;
              }
            } catch (_) {}
            // 回退：先落库并由服务端后台自动下载
            final err =
                await ref.read(togetherControllerProvider.notifier).add('music', {
              'title': it.title,
              'content': it.artist,
              'song': {
                'title': it.title,
                'artist': it.artist,
                'provider': it.provider,
                'song_id': it.id,
                'src': it.preview,
                'art': it.art,
                'dur': it.dur.round(),
              },
            });
            if (err != null && mounted) {
              setState(() => _error = err);
              return;
            }
            if (mounted) {
              Navigator.of(context).pop({
                'title': it.title,
                'artist': it.artist,
                'mid': '',
                'provider': it.provider,
                'song_id': it.id,
                'src': it.preview,
                'art': it.art,
                'dur': it.dur.round(),
              });
            }
          },
        );
      },
    );
  }

  Widget _localUploadPane(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.audio_file_rounded, size: 42, color: cs.primary),
          const SizedBox(height: 10),
          Text(
            '从手机选择音频上传',
            style: theme.textTheme.titleSmall
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            '支持 mp3 / m4a / wav / aac / ogg 等格式，传完自动放进音乐库。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            key: const Key('song-local-upload-btn'),
            onPressed: _uploadingLocal ? null : _uploadLocalSongs,
            icon: _uploadingLocal
                ? SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: cs.onPrimary),
                  )
                : const Icon(Icons.upload_rounded),
            label: Text(_uploadingLocal ? '正在上传…' : '选择本地音频'),
          ),
          if (_uploadStatus != null) ...[
            const SizedBox(height: 10),
            Text(
              _uploadStatus!,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ]),
      ),
    );
  }
}
