/// 一起看 API 客户端：
/// · Android 本地运行 HPP，iOS 使用服务端已启用的插件；
/// · 房间进度同步、Happy Capy 聚合源、相册视频与邀请卡走服务端 API。
library;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_client.dart';
import 'hpp_client_engine.dart';
import 'watch_models.dart';

class CapyCheckUnavailable implements Exception {}

class WatchApiException implements Exception {
  const WatchApiException(this.message);
  final String message;

  @override
  String toString() => message;
}

final serverHppProvider = Provider<bool>((ref) => defaultTargetPlatform == TargetPlatform.iOS);

class WatchApi {
  WatchApi(this._ref);
  final Ref _ref;

  Future<Dio> get _dio => _ref.read(dioProvider.future);
  bool get serverHpp => _ref.read(serverHppProvider);
  HppClientEngine get _hpp => _ref.read(hppClientEngineProvider);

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
    final local = !serverHpp && patch['source_type'] == 'hpp' && patch['plugin_id'] != null && patch['item_id'] != null;
    final r = await dio.put('/api/watch', data: local ? {...patch, 'local_plugin': true} : patch);
    return WatchState.fromJson(_asMap(r));
  }

  Future<WatchSourceCatalog> getSources({bool refresh = false}) async {
    var plugins = const <HppPlugin>[];
    var subscriptions = const <HppSubscription>[];
    if (serverHpp) {
      try {
        final data = await _serverGet('catalog');
        plugins = _rows(data, 'plugins', HppPlugin.fromJson);
      } on Exception {
        // Optional service. Album and Capy can still be used independently.
      }
    } else {
      final local = await _hpp.getCatalog();
      subscriptions = local.subscriptions;
      plugins = local.plugins;
    }
    var capyServers = const <CapyServer>[];
    try {
      final dio = await _dio;
      final r = await dio.get('/api/drama-sources', queryParameters: {
        if (refresh) 'refresh': true,
      });
      final map = _asMap(r);
      capyServers = ((map['services'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => CapyServer.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      // NAS Happy Capy 离线或未配置时，仍正常展示手机本地 HGhub 插件与相册片源
    }
    return WatchSourceCatalog(
      subscriptions: subscriptions,
      plugins: plugins,
      capyServers: capyServers,
    );
  }

  // ── 手机本地 HGhub HPP 1.0 APIs ─────────────────────────────────────────
  Future<Map<String, dynamic>> syncHpp({String subId = ''}) =>
      _hpp.syncSubscriptions(subId: subId);

  Future<void> addHppSubscription(String url, {String name = ''}) =>
      _hpp.addSubscription(url, name: name);

  Future<void> removeHppSubscription(String subId) =>
      _hpp.removeSubscription(subId);

  Future<void> patchHppPlugin(String pluginId, {bool? enabled}) async {
    if (enabled != null) {
      await _hpp.setPluginEnabled(pluginId, enabled);
    }
  }

  Future<Map<String, dynamic>> _serverGet(String path, [Map<String, String>? query]) async {
    final dio = await _dio;
    return _asMap(await dio.get('/api/watch/hpp/$path', queryParameters: query));
  }

  List<T> _rows<T>(Map data, String key, T Function(Map<String, dynamic>) decode) =>
      ((data[key] as List?) ?? const []).whereType<Map>().map((v) => decode(v.cast<String, dynamic>())).toList();

  Future<Map<String, dynamic>> _serverPlugin(String id, String action, [Map<String, String>? query]) {
    if (!RegExp(r'^[a-zA-Z0-9._-]{1,64}$').hasMatch(id) || id == '.' || id.contains('..')) {
      throw const WatchApiException('插件编号无效');
    }
    return _serverGet('$id/$action', query);
  }

  Future<List<WatchHomeSection>> hppHome(String pluginId) async {
    if (!serverHpp) return _hpp.home(pluginId);
    return _rows(await _serverPlugin(pluginId, 'home'), 'sections', WatchHomeSection.fromJson);
  }

  Future<List<WatchCategory>> hppCategories(String pluginId) async {
    if (!serverHpp) return _hpp.categories(pluginId);
    return _rows(await _serverPlugin(pluginId, 'categories'), 'categories', WatchCategory.fromJson);
  }

  Future<({List<WatchMediaItem> items, String? next})> _page(String id, String action, Map<String, String> query) async {
    final data = await _serverPlugin(id, action, query);
    final next = data['next']?.toString();
    return (items: _rows(data, 'items', WatchMediaItem.fromJson), next: next == '' ? null : next);
  }

  Future<({List<WatchMediaItem> items, String? next})> hppList(
    String pluginId, {String category = '', String section = '', String cursor = ''}
  ) => serverHpp
      ? _page(pluginId, 'list', {'category': category, 'section': section, 'cursor': cursor})
      : _hpp.list(pluginId, category: category, section: section, cursor: cursor);

  Future<({List<WatchMediaItem> items, String? next})> hppSearch(
    String pluginId, String query, {String cursor = ''}
  ) => serverHpp
      ? _page(pluginId, 'search', {'q': query, 'cursor': cursor})
      : _hpp.search(pluginId, query, cursor: cursor);

  Future<WatchMediaDetail> hppDetail(String pluginId, String itemId) async {
    if (!serverHpp) return _hpp.detail(pluginId, itemId);
    return WatchMediaDetail.fromJson(await _serverPlugin(pluginId, 'detail', {'id': itemId}));
  }

  Future<WatchPlaybackInfo> hppPlayback(
    String pluginId, String mediaId, {
    String playlistId = '', String episodeId = '', String serverId = '', String reason = '',
  }) async {
    if (!serverHpp) {
      return _hpp.playback(pluginId, mediaId, playlistId: playlistId, episodeId: episodeId,
          serverId: serverId, reason: reason);
    }
    return WatchPlaybackInfo.fromJson(await _serverPlugin(pluginId, 'playback', {
      'media_id': mediaId, 'playlist_id': playlistId, 'episode_id': episodeId, 'server_id': serverId, 'reason': reason,
    }));
  }

  Future<List<AggregateSearchGroup>> _serverSearch(String q, String source) async {
    final catalog = await getSources();
    final plugins = catalog.enabledPlugins.where((p) =>
        p.supportsSearch && (source.isEmpty || source == p.id || source == 'hpp:${p.id}')).take(6);
    final groups = await Future.wait(plugins.map((plugin) async {
      try {
        final page = await hppSearch(plugin.id, q).timeout(const Duration(seconds: 10));
        if (page.items.isNotEmpty) {
          return AggregateSearchGroup(sourceType: 'hpp', key: plugin.id, pluginId: plugin.id,
              name: plugin.name, items: page.items.take(12).toList());
        }
      } on Exception {
        // A single unavailable source must not suppress other results.
      }
      return null;
    }));
    return groups.whereType<AggregateSearchGroup>().toList();
  }

  Future<List<AggregateSearchGroup>> aggregateSearch(String query, {String source = ''}) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final groups = <AggregateSearchGroup>[];
    if (serverHpp && !source.startsWith('capy:')) {
      groups.addAll(await _serverSearch(q, source));
    } else if (!source.startsWith('capy:')) {
      final hppGroups = await _hpp.aggregateSearch(q);
      if (source.isEmpty) {
        groups.addAll(hppGroups);
      } else {
        groups.addAll(hppGroups.where((g) => g.pluginId == source || g.key == source));
      }
    }
    if (source.isEmpty || source.startsWith('capy:')) {
      try {
        final cat = await getSources();
        final providers = cat.enabledCapyProviders
            .where((p) => source.isEmpty || p.key == source)
            .take(6)
            .toList();
        await Future.wait(providers.map((p) async {
          try {
            final res = await capyList(p.sid, p.id, page: 1, q: q)
                .timeout(const Duration(seconds: 8));
            if (res.items.isNotEmpty) {
              groups.add(AggregateSearchGroup(
                sourceType: 'capy',
                key: p.key,
                name: p.name,
                dramaSrc: p.sid,
                dramaProvider: p.id,
                items: res.items.take(12).toList(),
              ));
            }
          } catch (_) {}
        }));
      } catch (_) {}
    }
    return groups;
  }

  // ── Happy Capy APIs（NAS 容器代理）─────────────────────────────────────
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
      hasMore: capyHasMore(map, page),
    );
  }

  Future<bool> capyIsHls(String sid, String provider, String id, int episode, {bool fresh = false}) async {
    final dio = await _dio;
    try {
      final response = await dio.get(
        '/api/dramas/$sid/$provider/${Uri.encodeComponent(id)}/playback/$episode',
        queryParameters: {if (fresh) 'fresh': true},
        options: Options(receiveTimeout: const Duration(seconds: 35)),
      );
      if (response.statusCode == 404) return false; // Older server, keep the original stream endpoint.
      return _asMap(response)['format'] == 'hls';
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return false;
      rethrow;
    }
  }

  Future<Map<String, String>> checkCapy(CapyProvider provider) async {
    final dio = await _dio;
    final Response<dynamic> response;
    try {
      response = await dio.get(
        '/api/drama-check/${provider.sid}/${provider.id}',
        options: Options(receiveTimeout: const Duration(seconds: 30)),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) throw CapyCheckUnavailable();
      rethrow;
    }
    if (response.statusCode == 404) throw CapyCheckUnavailable();
    final stages = _asMap(response)['stages'] as Map;
    return stages.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  Future<WatchMediaDetail> capyDetail(String sid, String provider, String itemId, {bool fresh = false}) async {
    final dio = await _dio;
    final r = await dio.get('/api/dramas/$sid/$provider/${Uri.encodeComponent(itemId)}', queryParameters: {if (fresh) 'fresh': true});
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
