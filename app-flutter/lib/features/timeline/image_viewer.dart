/// 图片查看器基础版（条目 4 · 段一，决策 1）：
/// 全屏（PageView 同卡多图左右切换 + InteractiveViewer 双指缩放/拖动）+
/// 下载原文件（download 参数带 Cookie → 应用文档目录 downloads/）+ 关闭。
/// （替换上一行之前：先修 doc 角括号——download 参数说明改双下划线内联）共享元素转场等增强归条目 5。不加新依赖。
library;

import '../shell/web_chrome.dart';
import '../../core/ui/apple_ui.dart';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/api/api_client.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/chat_models.dart' show ChatMedia;
import 'package:dio/dio.dart' show Options, ResponseType;
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;

/// 下载扩展名推断（mime → 常见后缀；未知回退 .bin）。
/// 抽成顶层纯函数：下载链涉及 widget/fake-async/文件 IO，把「映射规则」单独
/// 拿出来做单测，避免整条 UI 链在 flutter test 里挂死。
String mediaFileExtension(String mime) {
  const map = {
    'image/jpeg': '.jpg',
    'image/png': '.png',
    'image/webp': '.webp',
    'image/gif': '.gif',
    'image/heic': '.heic',
    'video/mp4': '.mp4',
    'video/webm': '.webm',
    'video/mov': '.mov',
    'audio/mp4': '.m4a',
    'audio/mpeg': '.mp3',
    'audio/wav': '.wav',
    'audio/aac': '.aac',
    'audio/ogg': '.ogg',
  };
  return map[mime.toLowerCase()] ?? '.bin';
}

class ImageViewerPage extends ConsumerStatefulWidget {
  const ImageViewerPage({super.key, required this.images, this.initialIndex = 0});
  final List<ChatMedia> images;
  final int initialIndex;

  @override
  ConsumerState<ImageViewerPage> createState() => _ImageViewerPageState();
}

class _ImageViewerPageState extends ConsumerState<ImageViewerPage> {
  late int _index = widget.initialIndex.clamp(0, widget.images.length - 1);
  late final PageController _pageCtrl = PageController(initialPage: _index);
  bool _saving = false;

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  String get _base => ref.watch(chatBaseProvider).value ?? '';
  Map<String, String>? get _headers => ref.watch(mediaCookieHeadersProvider).value;

  ChatMedia get _current => widget.images[_index];

  /// 扩展名推断委托顶层纯函数（便于单测）
  String _extOf(String mime) => mediaFileExtension(mime);

  /// 下载原文件（download 参数带 Cookie → 应用文档目录
  /// downloads 目录，文件名为 mid 加扩展名；无系统相册插件（禁新依赖），落应用目录并提示路径
  Future<void> _download() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final dio = await ref.read(dioProvider.future);
      final mid = _current.id;
      final rsp = await dio.get<List<int>>('/media/$mid',
          queryParameters: {'download': 'true'},
          options: Options(responseType: ResponseType.bytes));
      final dir = await getApplicationDocumentsDirectory();
      final downloads = Directory('${dir.path}${Platform.pathSeparator}downloads');
      if (!await downloads.exists()) await downloads.create(recursive: true);
      final path =
          '${downloads.path}${Platform.pathSeparator}$mid${_extOf(_current.mime)}';
      final file = File(path);
      await file.writeAsBytes(rsp.data ?? const []);
      if (mounted) {
        ref.read(chatToastProvider.notifier).show(
            '已保存到本地：downloads/$mid${_extOf(_current.mime)}',
            tone: ChatToastTone.success);
      }
    } catch (e) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show('下载失败：${errorDetail(e)}',
            tone: ChatToastTone.error);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppleGlassAppBar(
        forceDark: true,
        scrimColor: Colors.black,
        collapsedTitle: '${_index + 1} / ${widget.images.length}',
        collapseProgress: 1.0,
        leading: const WebBackButton(forceDark: true),
        actions: [
          WebTopIconButton(
            tooltip: '下载原文件',
            onPressed: _saving ? null : _download,
            icon: Icons.download_rounded,
            forceDark: true,
          ),
        ],
      ),
      body: widget.images.isEmpty
          ? const SizedBox()
          : PageView.builder(
              itemCount: widget.images.length,
              controller: _pageCtrl,
              onPageChanged: (i) => setState(() => _index = i),
              itemBuilder: (context, i) {
                final m = widget.images[i];
                return InteractiveViewer(
                  maxScale: 5,
                  child: Center(
                    child: CachedNetworkImage(
                      imageUrl: mediaUrl(_base, m.id),
                      httpHeaders: _headers,
                      fit: BoxFit.contain,
                      // 全屏可缩放查看器上限 2560px，兼顾 2x 放大清晰度与防超大图 OOM
                      memCacheWidth: (MediaQuery.sizeOf(context).width *
                              MediaQuery.devicePixelRatioOf(context) *
                              2)
                          .round()
                          .clamp(1440, 2560),
                      placeholder: (_, _) => const Center(
                          child: CircularProgressIndicator(color: Colors.white70)),
                      errorWidget: (_, _, _) => const Center(
                          child: Text('[图片加载失败]',
                              style: TextStyle(color: Colors.white70))),
                    ),
                  ),
                );
              },
            ),
    );
  }
}

/// 打开查看器（卡片图片点击入口）
void openImageViewer(BuildContext context, List<ChatMedia> images,
    {int initialIndex = 0}) {
  if (images.isEmpty) return;
  Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) =>
          ImageViewerPage(images: images, initialIndex: initialIndex)));
}

/// 本地待上传图片全屏预览（支持双指缩放与左右切图）
class LocalImageViewerPage extends StatefulWidget {
  const LocalImageViewerPage({
    super.key,
    required this.paths,
    this.initialIndex = 0,
  });

  final List<String> paths;
  final int initialIndex;

  @override
  State<LocalImageViewerPage> createState() => _LocalImageViewerPageState();
}

class _LocalImageViewerPageState extends State<LocalImageViewerPage> {
  late int _index = widget.initialIndex.clamp(0, widget.paths.length - 1);
  late final PageController _pageCtrl = PageController(initialPage: _index);

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppleGlassAppBar(
        forceDark: true,
        scrimColor: Colors.black,
        collapsedTitle: '${_index + 1} / ${widget.paths.length}',
        collapseProgress: 1.0,
        leading: const WebBackButton(forceDark: true),
      ),
      body: widget.paths.isEmpty
          ? const SizedBox()
          : PageView.builder(
              itemCount: widget.paths.length,
              controller: _pageCtrl,
              onPageChanged: (i) => setState(() => _index = i),
              itemBuilder: (context, i) => InteractiveViewer(
                maxScale: 5,
                child: Center(
                  child: Image.file(
                    File(widget.paths[i]),
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const Text(
                      '[图片加载失败]',
                      style: TextStyle(color: Colors.white70),
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

/// 打开本地图片预览页（上传页缩略图点击入口）
void openLocalImageViewer(
  BuildContext context,
  List<String> paths, {
  int initialIndex = 0,
}) {
  if (paths.isEmpty) return;
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => LocalImageViewerPage(
      paths: paths,
      initialIndex: initialIndex,
    ),
  ));
}
