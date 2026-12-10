/// 一起看 API 客户端：状态同步、代理设置、HGhub HPP 1.0、Happy Capy、相册视频与邀请卡。
library;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_client.dart';
import 'watch_models.dart';

class WatchApiException implements Exception {
  const WatchApiException(this.message);
  final String message;

  @override
  String toString() => message;
}

class WatchApi {
  WatchApi(this._ref);
  final Ref _ref;

  Future<Dio> get _dio => _ref.read(dioProvider.future);

  Map<String, dynamic> _asMap(Response<dynamic> r) {
    final err = writeResponseError(r);
    if (err != null) throw WatchApiException(err);
    final d = r.data;
    if (d is Map) return d.cast<String, dynamic>();
    throw const WatchApiException(genericErrorText);
  }

  List<dynamic> _asList(Response<dynamic> r) {
    final err = writeResponseError(r);
    if (err != null) throw WatchApiException(err);
    final d = r.data;
    if (d is List) return d;
    throw const WatchApiException(genericErrorText);
  }

  Future<WatchState> getWatch() async {
    final dio = await _dio;
    final r = await dio.get('/api/watch');
    return WatchState.fromJson(_asMap(r));
  }

  Future<WatchState> putWatch(Map<String, dynamic> patch) async {
    final dio = await _dio;
    final r = await dio.put('/api/watch', data: patch);
    return WatchState.fromJson(_asMap(r));
  }

  Future<WatchSourceCatalog> getSources({bool refresh = false}) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/sources', queryParameters: {
      if (refresh) 'refresh': true,
    });
    return WatchSourceCatalog.fromJson(_asMap(r));
  }

  Future<WatchProxyConfig> saveProxy({
    String? proxyUrl,
    String? defaultMode,
    bool? manifestUseProxy,
    Map<String, String>? pluginProxy,
  }) async {
    final dio = await _dio;
    final r = await dio.put('/api/watch/proxy', data: {
      'proxy_url': ?proxyUrl,
      'default_mode': ?defaultMode,
      'manifest_use_proxy': ?manifestUseProxy,
      'plugin_proxy': ?pluginProxy,
    });
    return WatchProxyConfig.fromJson(_asMap(r));
  }

  Future<Map<String, dynamic>> testProxy(String proxyUrl) async {
    final dio = await _dio;
    final r = await dio.post('/api/watch/proxy/test', data: {'proxy_url': proxyUrl});
    return _asMap(r);
  }

  Future<Map<String, dynamic>> syncHpp({String subId = ''}) async {
    final dio = await _dio;
    final r = await dio.post('/api/watch/hpp/sync', queryParameters: {
      if (subId.isNotEmpty) 'sub_id': subId,
    });
    return _asMap(r);
  }

  Future<void> addHppSubscription(String url, {String name = ''}) async {
    final dio = await _dio;
    final r = await dio.post('/api/watch/hpp/subscriptions', data: {
      'url': url,
      if (name.isNotEmpty) 'name': name,
    });
    _asMap(r);
  }

  Future<void> removeHppSubscription(String subId) async {
    final dio = await _dio;
    final r = await dio.delete('/api/watch/hpp/subscriptions/$subId');
    _asMap(r);
  }

  Future<void> patchHppPlugin(String pluginId, {bool? enabled, String? proxyMode}) async {
    final dio = await _dio;
    final r = await dio.put('/api/watch/hpp/plugins/$pluginId', data: {
      'enabled': ?enabled,
      'proxy_mode': ?proxyMode,
    });
    _asMap(r);
  }

  Future<List<WatchHomeSection>> hppHome(String pluginId) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/hpp/$pluginId/home');
    final map = _asMap(r);
    return ((map['sections'] ?? const []) as List)
        .whereType<Map>()
        .map((e) => WatchHomeSection.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  Future<List<WatchCategory>> hppCategories(String pluginId) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/hpp/$pluginId/categories');
    final map = _asMap(r);
    return ((map['categories'] ?? const []) as List)
        .whereType<Map>()
        .map((e) => WatchCategory.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  Future<({List<WatchMediaItem> items, String? next})> hppList(
    String pluginId, {
    String category = '',
    String section = '',
    String cursor = '',
  }) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/hpp/$pluginId/list', queryParameters: {
      if (category.isNotEmpty) 'category': category,
      if (section.isNotEmpty) 'section': section,
      if (cursor.isNotEmpty) 'cursor': cursor,
    });
    final map = _asMap(r);
    return (
      items: ((map['items'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => WatchMediaItem.fromJson(e.cast<String, dynamic>()))
          .toList(),
      next: map['next']?.toString(),
    );
  }

  Future<({List<WatchMediaItem> items, String? next})> hppSearch(
    String pluginId,
    String query, {
    String cursor = '',
  }) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/hpp/$pluginId/search', queryParameters: {
      'q': query,
      if (cursor.isNotEmpty) 'cursor': cursor,
    });
    final map = _asMap(r);
    return (
      items: ((map['items'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => WatchMediaItem.fromJson(e.cast<String, dynamic>()))
          .toList(),
      next: map['next']?.toString(),
    );
  }

  Future<WatchMediaDetail> hppDetail(String pluginId, String itemId) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/hpp/$pluginId/detail', queryParameters: {'id': itemId});
    return WatchMediaDetail.fromJson(_asMap(r));
  }

  Future<WatchPlaybackInfo> hppPlayback(
    String pluginId,
    String mediaId, {
    String playlistId = '',
    String episodeId = '',
    String serverId = '',
    String reason = '',
  }) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/hpp/$pluginId/playback', queryParameters: {
      'media_id': mediaId,
      if (playlistId.isNotEmpty) 'playlist_id': playlistId,
      if (episodeId.isNotEmpty) 'episode_id': episodeId,
      if (serverId.isNotEmpty) 'server_id': serverId,
      if (reason.isNotEmpty) 'reason': reason,
    });
    return WatchPlaybackInfo.fromJson(_asMap(r));
  }

  Future<List<AggregateSearchGroup>> aggregateSearch(String query, {String source = ''}) async {
    final dio = await _dio;
    final r = await dio.get('/api/watch/search', queryParameters: {
      'q': query,
      if (source.isNotEmpty) 'source': source,
    });
    final map = _asMap(r);
    return ((map['groups'] ?? const []) as List)
        .whereType<Map>()
        .map((e) => AggregateSearchGroup.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  // ── Happy Capy APIs ─────────────────────────────────────────────────────
  Future<void> addCapyServer(String name, String base, {String token = ''}) async {
    final dio = await _dio;
    final r = await dio.post('/api/drama-sources', data: {
      'name': name,
      'base': base,
      'token': token,
    });
    _asMap(r);
  }

  Future<void> removeCapyServer(String sid) async {
    final dio = await _dio;
    final r = await dio.delete('/api/drama-sources/$sid');
    _asMap(r);
  }

  Future<void> setCapyEnabled(List<String> enabled) async {
    final dio = await _dio;
    final r = await dio.put('/api/drama-sources/enabled', data: {'enabled': enabled});
    _asMap(r);
  }

  Future<void> setCapyProxy(String key, String proxyMode) async {
    final dio = await _dio;
    final r = await dio.put('/api/drama-sources/proxy', data: {
      'key': key,
      'proxy_mode': proxyMode,
    });
    _asMap(r);
  }

  Future<({List<WatchMediaItem> items, bool hasMore})> capyList(
    String sid,
    String provider, {
    String category = '',
    int page = 1,
    String q = '',
  }) async {
    final dio = await _dio;
    final r = await dio.get('/api/dramas/$sid/$provider', queryParameters: {
      if (category.isNotEmpty) 'category': category,
      'page': page,
      if (q.isNotEmpty) 'q': q,
    });
    final map = _asMap(r);
    return (
      items: ((map['items'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => WatchMediaItem.fromJson(e.cast<String, dynamic>()))
          .toList(),
      hasMore: map['hasMore'] == true,
    );
  }

  Future<WatchMediaDetail> capyDetail(String sid, String provider, String itemId) async {
    final dio = await _dio;
    final r = await dio.get('/api/dramas/$sid/$provider/${Uri.encodeComponent(itemId)}');
    return WatchMediaDetail.fromCapyJson(_asMap(r));
  }

  // ── 相册视频 & 聊天邀请卡 ───────────────────────────────────────────────
  Future<List<AlbumVideoItem>> albumVideos() async {
    final dio = await _dio;
    final r = await dio.get('/api/media/videos');
    return _asList(r)
        .whereType<Map>()
        .map((e) => AlbumVideoItem.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  Future<void> sendWatchInvite({String title = '', String sourceLabel = ''}) async {
    final dio = await _dio;
    final r = await dio.post('/api/records', data: {
      'kind': 'chat',
      'body': {
        'watch_invite': {
          'v': 1,
          if (title.trim().isNotEmpty) 'title': title.trim(),
          if (sourceLabel.trim().isNotEmpty) 'source_label': sourceLabel.trim(),
        },
      },
      'client_id': newClientId(),
    });
    _asMap(r);
  }
}

final watchApiProvider = Provider<WatchApi>((ref) => WatchApi(ref));
