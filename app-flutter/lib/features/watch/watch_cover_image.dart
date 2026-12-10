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
  });

  final WatchMediaItem item;
  final String base;
  final Map<String, String> cookieHeaders;
  final BoxFit fit;

  @override
  ConsumerState<WatchCoverImage> createState() => _WatchCoverImageState();
}

class _WatchCoverImageState extends ConsumerState<WatchCoverImage> {
  Future<Uint8List>? _bytesFuture;

  @override
  void initState() {
    super.initState();
    _initIfNeeded();
  }

  @override
  void didUpdateWidget(covariant WatchCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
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
    final rawCover = widget.item.cover;
    if (rawCover.isEmpty) {
      return const Center(child: Icon(Icons.movie_outlined));
    }
    if (rawCover.startsWith('/')) {
      if (widget.base.isEmpty) {
        return const Center(child: Icon(Icons.movie_outlined));
      }
      return CachedNetworkImage(
        imageUrl: '${widget.base}$rawCover',
        httpHeaders: widget.cookieHeaders,
        fit: widget.fit,
        errorWidget: (_, _, _) => const Center(child: Icon(Icons.movie_outlined)),
      );
    }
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
    return CachedNetworkImage(
      imageUrl: rawCover,
      httpHeaders: widget.item.coverHeaders.isEmpty ? null : widget.item.coverHeaders,
      fit: widget.fit,
      errorWidget: (_, _, _) => const Center(child: Icon(Icons.movie_outlined)),
    );
  }
}
