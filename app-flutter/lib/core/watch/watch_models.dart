/// 一起看领域模型：同步状态、代理配置、HGhub HPP 1.0 插件、Happy Capy 服务与媒体条目。
library;

class WatchState {
  const WatchState({
    this.sourceType = '',
    this.title = '',
    this.cover = '',
    this.media = '',
    this.pluginId = '',
    this.itemId = '',
    this.playlistId = '',
    this.episodeId = '',
    this.episodeLabel = '',
    this.episodeIndex = 0,
    this.dramaSrc = '',
    this.dramaProvider = '',
    this.dramaId = '',
    this.dramaEp = 0,
    this.position = 0,
    this.duration = 0,
    this.playing = false,
    this.rate = 1.0,
    this.by = '',
    this.updated = 0,
  });

  final String sourceType; // '' | 'media' | 'hpp' | 'capy' | 'local'
  final String title;
  final String cover;
  final String media;
  final String pluginId;
  final String itemId;
  final String playlistId;
  final String episodeId;
  final String episodeLabel;
  final int episodeIndex;
  final String dramaSrc;
  final String dramaProvider;
  final String dramaId;
  final int dramaEp;
  final double position;
  final double duration;
  final bool playing;
  final double rate;
  final String by;
  final double updated;

  bool get hasRemoteSource =>
      media.isNotEmpty ||
      (pluginId.isNotEmpty && itemId.isNotEmpty) ||
      (dramaSrc.isNotEmpty && dramaProvider.isNotEmpty && dramaId.isNotEmpty);

  String get sourceKey {
    if (media.isNotEmpty) return 'media:$media';
    if (pluginId.isNotEmpty && itemId.isNotEmpty) {
      return 'hpp:$pluginId:$itemId:$playlistId:$episodeId';
    }
    if (dramaId.isNotEmpty) {
      return 'capy:$dramaSrc:$dramaProvider:$dramaId:$dramaEp';
    }
    return '';
  }

  String get displayName {
    final base = title.trim().isEmpty ? '一段视频' : title.trim();
    if (episodeLabel.trim().isNotEmpty) return '$base · ${episodeLabel.trim()}';
    if (dramaId.isNotEmpty && dramaEp > 0) return '$base · 第$dramaEp集';
    return base;
  }

  factory WatchState.fromJson(Map<String, dynamic> j) => WatchState(
        sourceType: (j['source_type'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        cover: (j['cover'] ?? '').toString(),
        media: (j['media'] ?? '').toString(),
        pluginId: (j['plugin_id'] ?? '').toString(),
        itemId: (j['item_id'] ?? '').toString(),
        playlistId: (j['playlist_id'] ?? '').toString(),
        episodeId: (j['episode_id'] ?? '').toString(),
        episodeLabel: (j['episode_label'] ?? '').toString(),
        episodeIndex: watchMediaNumber(j['episode_index'])?.toInt() ?? 0,
        dramaSrc: (j['drama_src'] ?? '').toString(),
        dramaProvider: (j['drama_provider'] ?? '').toString(),
        dramaId: (j['drama_id'] ?? '').toString(),
        dramaEp: watchMediaNumber(j['drama_ep'])?.toInt() ?? 0,
        position: watchMediaNumber(j['position'])?.toDouble() ?? 0,
        duration: watchMediaNumber(j['duration'])?.toDouble() ?? 0,
        playing: j['playing'] == true,
        rate: watchMediaNumber(j['rate'])?.toDouble() ?? 1.0,
        by: (j['by'] ?? '').toString(),
        updated: watchMediaNumber(j['updated'])?.toDouble() ?? 0,
      );
}

class WatchProxyConfig {
  const WatchProxyConfig({
    this.proxyUrl = '',
    this.envProxy = '',
    this.effectiveProxyUrl = '',
    this.defaultMode = 'direct',
    this.manifestUseProxy = true,
    this.pluginProxy = const {},
  });

  final String proxyUrl;
  final String envProxy;
  final String effectiveProxyUrl;
  final String defaultMode; // 'direct' | 'proxy'
  final bool manifestUseProxy;
  final Map<String, String> pluginProxy;

  factory WatchProxyConfig.fromJson(Map<String, dynamic> j) {
    final rawMap = j['plugin_proxy'];
    final pp = <String, String>{};
    if (rawMap is Map) {
      for (final e in rawMap.entries) {
        pp[e.key.toString()] = e.value.toString();
      }
    }
    return WatchProxyConfig(
      proxyUrl: (j['proxy_url'] ?? '').toString(),
      envProxy: (j['env_proxy'] ?? '').toString(),
      effectiveProxyUrl: (j['effective_proxy_url'] ?? '').toString(),
      defaultMode: (j['default_mode'] ?? 'direct').toString(),
      manifestUseProxy: j['manifest_use_proxy'] != false,
      pluginProxy: pp,
    );
  }
}

class HppSubscription {
  const HppSubscription({
    required this.id,
    required this.name,
    required this.url,
    this.updatedAt = 0,
    this.error = '',
  });

  final String id;
  final String name;
  final String url;
  final int updatedAt;
  final String error;

  factory HppSubscription.fromJson(Map<String, dynamic> j) => HppSubscription(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        url: (j['url'] ?? '').toString(),
        updatedAt: watchMediaNumber(j['updated_at'])?.toInt() ?? 0,
        error: (j['error'] ?? '').toString(),
      );
}

class WatchSourceHealth {
  const WatchSourceHealth({
    this.ok = true,
    this.error = '',
    this.at = 0,
    this.ms = 0,
  });

  final bool ok;
  final String error;
  final int at;
  final int ms;

  factory WatchSourceHealth.fromJson(Map<String, dynamic>? j) {
    if (j == null || j.isEmpty) return const WatchSourceHealth();
    return WatchSourceHealth(
      ok: j['ok'] != false,
      error: (j['error'] ?? '').toString(),
      at: watchMediaNumber(j['at'])?.toInt() ?? 0,
      ms: watchMediaNumber(j['ms'])?.toInt() ?? 0,
    );
  }
}

class HppPlugin {
  const HppPlugin({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.subId = '',
    this.enabled = true,
    this.mature = false,
    this.configurable = false,
    this.caps = const [],
    this.proxyMode = 'inherit',
    this.resolvedProxy = false,
    this.vpnRecommended = false,
    this.health = const WatchSourceHealth(),
    this.updatedAt = 0,
  });

  final String id;
  final String name;
  final String version;
  final String description;
  final String subId;
  final bool enabled;
  final bool mature;
  final bool configurable;
  final List<String> caps;
  final String proxyMode; // 'inherit' | 'proxy' | 'direct'
  final bool resolvedProxy;
  final bool vpnRecommended;
  final WatchSourceHealth health;
  final int updatedAt;

  bool get supportsSearch => caps.contains('search');
  bool get supportsHome => caps.contains('home');
  bool get supportsCategories => caps.contains('categories');

  factory HppPlugin.fromJson(Map<String, dynamic> j) => HppPlugin(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        version: (j['version'] ?? '').toString(),
        description: (j['description'] ?? '').toString(),
        subId: (j['sub_id'] ?? '').toString(),
        enabled: j['enabled'] != false,
        mature: j['mature'] == true,
        configurable: j['meta'] is Map &&
            (j['meta']['settings'] != null ||
                (j['meta']['endpoints'] is List && j['meta']['endpoints'].length > 1)),
        caps: ((j['caps'] ?? const []) as List).map((e) => e.toString()).toList(),
        proxyMode: (j['proxy_mode'] ?? 'inherit').toString(),
        resolvedProxy: j['resolved_proxy'] == true,
        vpnRecommended: j['vpn_recommended'] == true,
        health: WatchSourceHealth.fromJson(
          (j['health'] is Map) ? (j['health'] as Map).cast<String, dynamic>() : null,
        ),
        updatedAt: watchMediaNumber(j['updated_at'])?.toInt() ?? 0,
      );
}

class WatchCategory {
  const WatchCategory({
    required this.id,
    required this.label,
    this.children = const [],
  });

  final String id;
  final String label;
  final List<WatchCategory> children;

  factory WatchCategory.fromJson(Map<String, dynamic> j) => WatchCategory(
        id: (j['id'] ?? '').toString(),
        label: (j['label'] ?? j['title'] ?? j['id'] ?? '').toString(),
        children: ((j['children'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchCategory.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

class CapyProvider {
  const CapyProvider({
    required this.key,
    required this.id,
    required this.name,
    this.title = '',
    this.version = '',
    this.desc = '',
    this.enabled = true,
    this.usable = true,
    this.builtin = false,
    this.reason = '',
    this.caps = const [],
    this.categories = const [],
    this.proxyMode = 'inherit',
    this.resolvedProxy = false,
    this.vpnRecommended = false,
    this.health = const WatchSourceHealth(),
  });

  final String key; // sid:providerId
  final String id;
  final String name;
  final String title;
  final String version;
  final String desc;
  final bool enabled;
  final bool usable;
  final bool builtin;
  final String reason;
  final List<String> caps;
  final List<WatchCategory> categories;
  final String proxyMode;
  final bool resolvedProxy;
  final bool vpnRecommended;
  final WatchSourceHealth health;

  String get sid => key.contains(':') ? key.split(':').first : 'capy';

  factory CapyProvider.fromJson(Map<String, dynamic> j) => CapyProvider(
        key: (j['key'] ?? '').toString(),
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? j['title'] ?? j['id'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        version: (j['version'] ?? '').toString(),
        desc: (j['desc'] ?? '').toString(),
        enabled: j['enabled'] == true,
        usable: j['usable'] != false,
        builtin: j['builtin'] == true,
        reason: (j['reason'] ?? '').toString(),
        caps: ((j['caps'] ?? const []) as List).map((e) => e.toString()).toList(),
        categories: ((j['categories'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchCategory.fromJson(e.cast<String, dynamic>()))
            .toList(),
        proxyMode: (j['proxy_mode'] ?? 'inherit').toString(),
        resolvedProxy: j['resolved_proxy'] == true,
        vpnRecommended: j['vpn_recommended'] == true,
        health: WatchSourceHealth.fromJson(
          (j['health'] is Map) ? (j['health'] as Map).cast<String, dynamic>() : null,
        ),
      );
}

class CapyServer {
  const CapyServer({
    required this.id,
    required this.name,
    required this.base,
    this.hasToken = false,
    this.online = false,
    this.error = '',
    this.providers = const [],
    this.total = 0,
  });

  final String id;
  final String name;
  final String base;
  final bool hasToken;
  final bool online;
  final String error;
  final List<CapyProvider> providers;
  final int total;

  factory CapyServer.fromJson(Map<String, dynamic> j) => CapyServer(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        base: (j['base'] ?? '').toString(),
        hasToken: j['has_token'] == true,
        online: j['online'] == true,
        error: (j['error'] ?? '').toString(),
        providers: ((j['providers'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => CapyProvider.fromJson(e.cast<String, dynamic>()))
            .toList(),
        total: watchMediaNumber(j['total'])?.toInt() ?? 0,
      );
}

class WatchSourceCatalog {
  const WatchSourceCatalog({
    this.proxy = const WatchProxyConfig(),
    this.subscriptions = const [],
    this.plugins = const [],
    this.capyServers = const [],
  });

  final WatchProxyConfig proxy;
  final List<HppSubscription> subscriptions;
  final List<HppPlugin> plugins;
  final List<CapyServer> capyServers;

  List<HppPlugin> get enabledPlugins => plugins.where((p) => p.enabled).toList();

  List<CapyProvider> get enabledCapyProviders => [
        for (final s in capyServers)
          if (s.online)
            for (final p in s.providers)
              if (p.usable && p.enabled) p,
      ];

  factory WatchSourceCatalog.fromJson(Map<String, dynamic> j) {
    final hpp = (j['hpp'] is Map) ? (j['hpp'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    final capy = (j['capy'] is Map) ? (j['capy'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    final proxy = (j['proxy'] is Map) ? (j['proxy'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    return WatchSourceCatalog(
      proxy: WatchProxyConfig.fromJson(proxy),
      subscriptions: ((hpp['subscriptions'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => HppSubscription.fromJson(e.cast<String, dynamic>()))
          .toList(),
      plugins: ((hpp['plugins'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => HppPlugin.fromJson(e.cast<String, dynamic>()))
          .toList(),
      capyServers: ((capy['services'] ?? const []) as List)
          .whereType<Map>()
          .map((e) => CapyServer.fromJson(e.cast<String, dynamic>()))
          .toList(),
    );
  }
}

// Capy sends years as text (including an empty string). A bad optional
// number must not discard the entire page or throw on conversion to int.
num? watchMediaNumber(Object? value) {
  final n = value is num ? value : value is String ? num.tryParse(value.trim()) : null;
  return n != null && n.isFinite ? n : null;
}

bool capyHasMore(Map<String, dynamic> data, int page) {
  final more = data['hasMore'];
  if (more is bool) return more;
  return (watchMediaNumber(data['pageCount'])?.toInt() ?? 0) > page;
}

class WatchMediaItem {
  const WatchMediaItem({
    required this.id,
    required this.title,
    this.type = 'other',
    this.cover = '',
    this.coverFallback = '',
    this.coverHeaders = const {},
    this.coverTransform,
    this.backdrop = '',
    this.description = '',
    this.badge = '',
    this.score,
    this.year,
    this.tags = const [],
  });

  final String id;
  final String title;
  final String type;
  final String cover;
  final String coverFallback;
  final Map<String, String> coverHeaders;
  final Map<String, dynamic>? coverTransform;
  final String backdrop;
  final String description;
  final String badge;
  final double? score;
  final int? year;
  final List<String> tags;

  factory WatchMediaItem.fromJson(Map<String, dynamic> j) => WatchMediaItem(
        id: (j['id'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        type: (j['type'] ?? j['mediaType'] ?? 'other').toString(),
        cover: (j['cover'] ?? j['poster'] ?? '').toString(),
        coverFallback: (j['cover_fallback'] ?? '').toString(),
        coverHeaders: _strMap(j['cover_headers']),
        coverTransform: (j['cover_transform'] is Map)
            ? (j['cover_transform'] as Map).cast<String, dynamic>()
            : null,
        backdrop: (j['backdrop'] ?? '').toString(),
        description: (j['description'] ?? j['desc'] ?? '').toString(),
        badge: (j['badge'] ?? j['remark'] ?? '').toString(),
        score: watchMediaNumber(j['score'] ?? j['rating'])?.toDouble(),
        year: watchMediaNumber(j['year'])?.toInt(),
        tags: ((j['tags'] ?? const []) as List).map((e) => e.toString()).toList(),
      );
}

class WatchHomeSection {
  const WatchHomeSection({
    required this.id,
    required this.title,
    this.more = false,
    this.items = const [],
  });

  final String id;
  final String title;
  final bool more;
  final List<WatchMediaItem> items;

  factory WatchHomeSection.fromJson(Map<String, dynamic> j) => WatchHomeSection(
        id: (j['id'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        more: j['more'] == true,
        items: ((j['items'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchMediaItem.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

class WatchEpisode {
  const WatchEpisode({
    required this.id,
    required this.index,
    required this.label,
    this.episodeNumber,
  });

  final String id;
  final int index;
  final String label;
  final num? episodeNumber;

  factory WatchEpisode.fromJson(Map<String, dynamic> j) => WatchEpisode(
        id: (j['id'] ?? '').toString(),
        index: watchMediaNumber(j['index'])?.toInt() ?? 1,
        label: (j['label'] ?? j['title'] ?? '').toString(),
        episodeNumber: watchMediaNumber(j['episodeNumber']),
      );
}

class WatchPlaylist {
  const WatchPlaylist({
    required this.id,
    required this.label,
    this.kind = 'main',
    this.episodes = const [],
  });

  final String id;
  final String label;
  final String kind;
  final List<WatchEpisode> episodes;

  factory WatchPlaylist.fromJson(Map<String, dynamic> j) => WatchPlaylist(
        id: (j['id'] ?? '').toString(),
        label: (j['label'] ?? '默认线路').toString(),
        kind: (j['kind'] ?? 'main').toString(),
        episodes: ((j['episodes'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchEpisode.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

class WatchMediaDetail {
  const WatchMediaDetail({
    required this.id,
    required this.title,
    this.type = 'other',
    this.cover = '',
    this.coverHeaders = const {},
    this.coverTransform,
    this.description = '',
    this.tags = const [],
    this.score,
    this.year,
    this.playlists = const [],
  });

  final String id;
  final String title;
  final String type;
  final String cover;
  final Map<String, String> coverHeaders;
  final Map<String, dynamic>? coverTransform;
  final String description;
  final List<String> tags;
  final double? score;
  final int? year;
  final List<WatchPlaylist> playlists;

  factory WatchMediaDetail.fromJson(Map<String, dynamic> j) => WatchMediaDetail(
        id: (j['id'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        type: (j['type'] ?? j['mediaType'] ?? 'other').toString(),
        cover: (j['cover'] ?? j['poster'] ?? '').toString(),
        coverHeaders: _strMap(j['cover_headers']),
        coverTransform: (j['cover_transform'] is Map)
            ? (j['cover_transform'] as Map).cast<String, dynamic>()
            : null,
        description: (j['description'] ?? j['desc'] ?? '').toString(),
        tags: ((j['tags'] ?? const []) as List).map((e) => e.toString()).toList(),
        score: watchMediaNumber(j['score'] ?? j['rating'])?.toDouble(),
        year: watchMediaNumber(j['year'])?.toInt(),
        playlists: ((j['playlists'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchPlaylist.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );

  /// 兼容 Happy Capy `/api/dramas/.../{id}` 返回形状（`episodes: [{n, title}]`）。
  factory WatchMediaDetail.fromCapyJson(Map<String, dynamic> j) {
    final eps = <WatchEpisode>[];
    for (final raw in ((j['episodes'] ?? const []) as List).whereType<Map>()) {
      final n = watchMediaNumber(raw['n'])?.toInt() ?? (eps.length + 1);
      final title = (raw['title'] ?? '').toString().trim();
      eps.add(WatchEpisode(
        id: n.toString(),
        index: n,
        label: title.isNotEmpty ? title : '第$n集',
        episodeNumber: n,
      ));
    }
    return WatchMediaDetail(
      id: (j['id'] ?? '').toString(),
      title: (j['title'] ?? '').toString(),
      cover: (j['cover'] ?? j['poster'] ?? '').toString(),
      description: (j['desc'] ?? j['description'] ?? '').toString(),
      year: watchMediaNumber(j['year'])?.toInt(),
      playlists: [
        if (eps.isNotEmpty) WatchPlaylist(id: 'capy', label: '正片', episodes: eps),
      ],
    );
  }
}

class WatchStreamOption {
  const WatchStreamOption({
    required this.kind,
    this.format = '',
    this.label = '',
    this.url = '',
    this.headers = const {},
    this.proxyUrl = '',
    this.externalUrl = '',
    this.serverId = '',
    this.height,
  });

  final String kind; // 'media' | 'external'
  final String format;
  final String label;
  final String url;
  final Map<String, String> headers;
  final String proxyUrl;
  final String externalUrl;
  final String serverId;
  final int? height;

  factory WatchStreamOption.fromJson(Map<String, dynamic> j) => WatchStreamOption(
        kind: (j['kind'] ?? 'media').toString(),
        format: (j['format'] ?? '').toString(),
        label: (j['label'] ?? '').toString(),
        url: (j['url'] ?? '').toString(),
        headers: _strMap(j['headers']),
        proxyUrl: (j['proxy_url'] ?? '').toString(),
        externalUrl: (j['external_url'] ?? '').toString(),
        serverId: (j['server_id'] ?? '').toString(),
        height: watchMediaNumber(j['height'])?.toInt(),
      );
}

Map<String, String> _strMap(dynamic raw) {
  if (raw is! Map) return const {};
  final out = <String, String>{};
  for (final e in raw.entries) {
    if (e.value != null) out[e.key.toString()] = e.value.toString();
  }
  return out;
}

class WatchServerOption {
  const WatchServerOption({required this.id, required this.label});
  final String id;
  final String label;

  factory WatchServerOption.fromJson(Map<String, dynamic> j) => WatchServerOption(
        id: (j['id'] ?? '').toString(),
        label: (j['label'] ?? j['id'] ?? '').toString(),
      );
}

class WatchPlaybackInfo {
  const WatchPlaybackInfo({
    this.streams = const [],
    this.servers = const [],
  });

  final List<WatchStreamOption> streams;
  final List<WatchServerOption> servers;

  factory WatchPlaybackInfo.fromJson(Map<String, dynamic> j) => WatchPlaybackInfo(
        streams: ((j['streams'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchStreamOption.fromJson(e.cast<String, dynamic>()))
            .toList(),
        servers: ((j['servers'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchServerOption.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

class AggregateSearchGroup {
  const AggregateSearchGroup({
    required this.sourceType,
    required this.key,
    required this.name,
    this.pluginId = '',
    this.dramaSrc = '',
    this.dramaProvider = '',
    this.items = const [],
  });

  final String sourceType; // 'hpp' | 'capy'
  final String key;
  final String name;
  final String pluginId;
  final String dramaSrc;
  final String dramaProvider;
  final List<WatchMediaItem> items;

  factory AggregateSearchGroup.fromJson(Map<String, dynamic> j) => AggregateSearchGroup(
        sourceType: (j['source_type'] ?? 'hpp').toString(),
        key: (j['key'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        pluginId: (j['plugin_id'] ?? '').toString(),
        dramaSrc: (j['drama_src'] ?? '').toString(),
        dramaProvider: (j['drama_provider'] ?? '').toString(),
        items: ((j['items'] ?? const []) as List)
            .whereType<Map>()
            .map((e) => WatchMediaItem.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

class AlbumVideoItem {
  const AlbumVideoItem({
    required this.id,
    required this.name,
    this.created = 0,
    this.duration = 0,
  });

  final String id;
  final String name;
  final double created;
  final double duration;

  factory AlbumVideoItem.fromJson(Map<String, dynamic> j) => AlbumVideoItem(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? '').toString(),
        created: watchMediaNumber(j['created'])?.toDouble() ?? 0,
        duration: watchMediaNumber(j['duration'])?.toDouble() ?? 0,
      );
}
