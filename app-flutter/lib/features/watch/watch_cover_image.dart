/// 一起看片源封面组件：支持服务端签名图、手机直连外图（自动走手机 VPN/系统代理）与本地 AES 解密图。
library;

import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/watch/hpp_client_engine.dart';
import '../../core/watch/watch_models.dart';

class WatchCoverImage extends ConsumerStatefulWidget {
  const WatchCoverImage({
    super.key,
    required this.item,
    required this.base,
    required this.cookieHeaders,
    this.fit = BoxFit.cover,
    this.refreshCover,
  });

  final WatchMediaItem item;
  final String base;
  final Map<String, String> cookieHeaders;
  final BoxFit fit;
  final Future<String> Function()? refreshCover;

  @override
  ConsumerState<WatchCoverImage> createState() => _WatchCoverImageState();
}

class _WatchCoverImageState extends ConsumerState<WatchCoverImage> {
  Future<Uint8List>? _bytesFuture;
  String? _fresh;

  @override
  void initState() {
    super.initState();
    _initIfNeeded();
  }

  @override
  void didUpdateWidget(covariant WatchCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.item, widget.item)) _fresh = null;
    if (oldWidget.item.cover != widget.item.cover ||
        oldWidget.item.coverTransform != widget.item.coverTransform) {
      _initIfNeeded();
    }
  }

  void _initIfNeeded() {
    if (widget.item.cover.isNotEmpty && widget.item.coverTransform != null) {
      _bytesFuture = ref.read(hppClientEngineProvider).fetchCoverBytes(
            widget.item.cover,
            headers: widget.item.coverHeaders,
            transform: widget.item.coverTransform,
          );
    } else {
      _bytesFuture = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.item.coverTransform != null && _bytesFuture != null) {
      return FutureBuilder<Uint8List>(
        future: _bytesFuture,
        builder: (context, snap) {
          if (snap.hasData && snap.data!.isNotEmpty) {
            return Image.memory(snap.data!, fit: widget.fit);
          }
          if (snap.hasError) {
            return const Center(child: Icon(Icons.movie_outlined));
          }
          return const Center(
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        },
      );
    }
    return _fresh == null ? _image(widget.item.cover, 0) : _image(_fresh!, 2);
  }

  Widget _image(String url, int attempt) {
    const missing = Center(child: Icon(Icons.movie_outlined));
    Widget failed() {
      final other = widget.item.coverFallback;
      if (attempt == 0 && other.isNotEmpty && other != url) return _image(other, 1);
      if (attempt >= 2 || widget.refreshCover == null) return missing;
      // Explicit retry avoids requesting a detail page for every broken grid image.
      return Center(
        child: IconButton(
          tooltip: '刷新封面',
          icon: const Icon(Icons.refresh),
          onPressed: () async {
            final item = widget.item;
            try {
              final fresh = await widget.refreshCover!();
              if (mounted && identical(widget.item, item)) setState(() => _fresh = fresh);
            } catch (_) {
              if (mounted && identical(widget.item, item)) setState(() => _fresh = '');
            }
          },
        ),
      );
    }

    if (url.isEmpty) return failed();
    final local = url.startsWith('/') && !url.startsWith('//');
    if (local && widget.base.isEmpty) return failed();
    if (!local && !RegExp(r'^https?://', caseSensitive: false).hasMatch(url)) return failed();
    return CachedNetworkImage(
      key: ValueKey((url, attempt)),
      imageUrl: local ? '${widget.base}$url' : url,
      httpHeaders: local ? widget.cookieHeaders : widget.item.coverHeaders,
      fit: widget.fit,
      errorWidget: (_, _, _) => failed(),
    );
  }
}
