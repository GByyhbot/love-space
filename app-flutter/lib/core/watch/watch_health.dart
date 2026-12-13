import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'hpp_client_engine.dart';
import 'watch_api.dart';
import 'watch_models.dart';

enum SourceSort { original, frequent, available, recent }

final watchHealthProvider = Provider((ref) => WatchHealth());

/// Session-local. Only record fixed summaries, never URLs, headers or exception text.
class WatchHealth {
  SourceSort sort = SourceSort.original;
  final _history = <String, Map<String, String>>{};
  final _success = <String, DateTime>{};
  final _plays = <String, int>{};
  final _ok = <String, bool>{};
  void record(
    String key,
    String stage,
    String result,
    int? ms, {
    bool? ok,
    bool played = false,
  }) {
    if (key.isEmpty || key == 'album') return;
    (_history[key] ??= {})[stage] = ms == null ? result : '$result · $ms ms';
    if (ok != null) _ok[key] = ok;
    if (played) _plays[key] = (_plays[key] ?? 0) + 1;
    if (ok == true && stage == '播放' && result == '已启动') {
      _success[key] = DateTime.now();
    }
  }

  Map<String, String> summary(String key) => {
    ...?_history[key],
    '最近播放成功':
        _success[key]?.toLocal().toString().split('.').first ?? '本次使用暂无记录',
  };
  int rank(String key) => switch (sort) {
    SourceSort.original => 0,
    SourceSort.frequent => _plays[key] ?? 0,
    SourceSort.available => switch (_ok[key]) {
      true => 2,
      null => 1,
      false => 0,
    },
    SourceSort.recent => _success[key]?.microsecondsSinceEpoch ?? 0,
  };
}

class SourceIssue implements Exception {
  const SourceIssue(this.message, {this.retry = false, this.refresh = false});
  final String message;
  final bool retry, refresh;
  @override
  String toString() => message;
}

SourceIssue sourceIssue(Object error) {
  if (error is SourceIssue) return error;
  final dio = error is DioException ? error : null;
  final code = error is HppEngineException ? error.code : '';
  final text = error.toString().toLowerCase();
  final status =
      dio?.response?.statusCode ??
      int.tryParse(
        RegExp(
              r'(?:http(?:/\d(?:\.\d)?)?|response code|status(?: code)?|statuscode)[\s:=]+([45]\d\d)\b',
            ).firstMatch(text)?.group(1) ??
            '',
      );
  if (status != null) {
    if (status == 401 || status == 403) {
      return SourceIssue('HTTP $status，访问被拒绝，请检查登录或线路', refresh: true);
    }
    if (status == 404 || status == 410) {
      return SourceIssue('HTTP $status，资源不可用', refresh: true);
    }
    if (status == 429) return const SourceIssue('请求过于频繁，请稍后重试');
    return SourceIssue(
      'HTTP $status，服务暂不可用',
      retry: const [408, 500, 502, 503, 504].contains(status),
    );
  }
  if (error is WatchApiException) {
    final m = error.message.trim();
    final unsafe = m.isEmpty ||
        m.length > 60 ||
        RegExp(r'://|token|secret|cookie|key=|sign', caseSensitive: false)
            .hasMatch(m);
    if (!unsafe) return SourceIssue(m);
  }
  if (code == 'TIMEOUT' ||
      error is TimeoutException ||
      text.contains('timed out') ||
      text.contains('timeout') ||
      text.contains('超时') ||
      const [
        DioExceptionType.connectionTimeout,
        DioExceptionType.receiveTimeout,
        DioExceptionType.sendTimeout,
      ].contains(dio?.type)) {
    return const SourceIssue('请求超时，请检查网络', retry: true);
  }
  if (text.contains('cleartext') || text.contains('需要 https')) {
    return const SourceIssue('请改用 HTTPS 线路');
  }
  if (error is HandshakeException ||
      text.contains('certificate') ||
      text.contains('sslhandshake')) {
    return const SourceIssue('安全连接失败，请检查证书');
  }
  if (code == 'RENDERER_GONE') return const SourceIssue('插件进程已退出', retry: true);
  if (code == 'NOT_FOUND' || code == 'CONFLICT') {
    return const SourceIssue('请检查插件配置并同步订阅');
  }
  if (code == 'FORBIDDEN') return const SourceIssue('请检查插件启用状态');
  if (text.contains('decoder') ||
      text.contains('mediacodec') ||
      text.contains('unsupported format')) {
    return const SourceIssue('设备无法解码此格式，请换线');
  }
  if (text.contains('manifest') ||
      text.contains('m3u8') ||
      text.contains('playlistparser')) {
    return const SourceIssue('播放清单无效，请刷新或换线', refresh: true);
  }
  if (error is SocketException ||
      dio?.type == DioExceptionType.connectionError ||
      text.contains('unknownhost') ||
      text.contains('connection reset') ||
      text.contains('network_error')) {
    return const SourceIssue('网络连接失败，请检查线路', retry: true);
  }
  if (error is FormatException || error is TypeError) {
    return const SourceIssue('返回格式不兼容，请检查片源更新');
  }
  return const SourceIssue('未能完成，请重试或换线', refresh: true);
}

Future<T> retryRead<T>(
  Future<T> Function() read,
  bool Function() active,
) async {
  try {
    return await read();
  } catch (e) {
    if (!sourceIssue(e).retry || !active()) rethrow;
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!active()) rethrow;
    return read();
  }
}

typedef HppFeed = ({
  List<WatchHomeSection> sections,
  List<WatchCategory> categories,
  List<WatchMediaItem> items,
  String? next,
  String category,
  String? warning,
});

Future<HppFeed> loadHppFeed(
  WatchApi api,
  HppPlugin plugin,
  bool Function() active,
) async {
  List<WatchHomeSection> sections = const [];
  List<WatchCategory> categories = const [];
  List<WatchMediaItem> items = const [];
  String? next, warning;
  var category = '';
  if (plugin.supportsHome) {
    try {
      sections = (await retryRead(
        () => api.hppHome(plugin.id),
        active,
      )).where((s) => s.items.isNotEmpty).toList();
    } catch (e) {
      warning = '首页：${sourceIssue(e).message}';
    }
  }
  if (active() && plugin.supportsCategories) {
    try {
      categories = await retryRead(() => api.hppCategories(plugin.id), active);
    } catch (e) {
      warning ??= '分类：${sourceIssue(e).message}';
    }
  }
  if (active() &&
      sections.isEmpty &&
      (categories.isNotEmpty || plugin.caps.contains('catalog'))) {
    category = categories.firstOrNull?.id ?? '';
    try {
      final page = await retryRead(
        () => api.hppList(plugin.id, category: category),
        active,
      );
      items = page.items;
      next = page.next;
    } catch (e) {
      warning = '片单：${sourceIssue(e).message}';
    }
  }
  if (!plugin.supportsHome &&
      !plugin.supportsCategories &&
      !plugin.caps.contains('catalog') &&
      plugin.supportsSearch) {
    warning = '此插件仅支持搜索，请在上方输入片名';
  }
  return (
    sections: sections,
    categories: categories,
    items: items,
    next: next,
    category: category,
    warning: warning,
  );
}

String watchKey(WatchState s) {
  if (s.pluginId.isNotEmpty) return 'hpp:${s.pluginId}';
  if (s.dramaId.isNotEmpty) return 'capy:${s.dramaSrc}:${s.dramaProvider}';
  return '';
}
