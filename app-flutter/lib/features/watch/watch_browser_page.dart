/// 一起看选片浏览器：聚合搜索 + HGhub HPP 1.0 插件 + Happy Capy + 相册/本机视频。
library;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/chat/chat_media.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/glass_search_bar.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/watch/watch_api.dart';
import '../../core/watch/watch_controller.dart';
import '../../core/watch/watch_models.dart';
import '../chat/chat_toast.dart';
import 'watch_cover_image.dart';

class WatchBrowserPage extends ConsumerStatefulWidget {
  const WatchBrowserPage({super.key});

  @override
  ConsumerState<WatchBrowserPage> createState() => _WatchBrowserPageState();
}

class _WatchBrowserPageState extends ConsumerState<WatchBrowserPage> {
  final _searchCtrl = TextEditingController();

  WatchSourceCatalog? _catalog;
  bool _loadingCatalog = true;
  String _selectedTab = 'album'; // 'album' | 'hpp:<id>' | 'capy:<key>'

  // HPP state
  List<WatchHomeSection> _homeSections = const [];
  List<WatchCategory> _categories = const [];
  String _selectedCat = '';
  List<WatchMediaItem> _items = const [];
  String? _nextCursor;
  bool _loadingContent = false;
  String? _contentError;

  // Capy state
  int _capyPage = 1;
  bool _capyHasMore = false;

  // Album videos state
  List<AlbumVideoItem> _albumVideos = const [];

  // Aggregate search state
  bool _searchMode = false;
  List<AggregateSearchGroup> _searchGroups = const [];
  bool _searching = false;
  String? _searchError;
  int _searchRequest = 0;
  bool _catalogFailed = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(_loadCatalog);
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    if (!mounted) return;
    final request = ++_contentRequest;
    setState(() {
      _catalogFailed = false;
      _loadingContent = false;
      _loadingCatalog = true;
      _contentError = null;
    });
    try {
      var cat = await ref.read(watchApiProvider).getSources();
      if (!mounted || request != _contentRequest) return;
      if (cat.plugins.isEmpty && cat.subscriptions.isNotEmpty) {
        // 首次进入自动同步默认 HGhub-Plugin 订阅，确保开箱可用
        try {
          await ref.read(watchApiProvider).syncHpp();
          if (!mounted || request != _contentRequest) return;
          cat = await ref.read(watchApiProvider).getSources();
        } catch (_) {}
      }
      if (!mounted || request != _contentRequest) return;
      final enabledHpp = cat.enabledPlugins;
      final enabledCapy = cat.enabledCapyProviders;
      var firstTab = 'album';
      if (enabledHpp.isNotEmpty) {
        firstTab = 'hpp:${enabledHpp.first.id}';
      } else if (enabledCapy.isNotEmpty) {
        firstTab = 'capy:${enabledCapy.first.key}';
      }
      setState(() {
        _catalog = cat;
        _selectedTab = firstTab;
        _loadingCatalog = false;
      });
      await _loadSelectedSource();
    } catch (e) {
      if (!mounted || request != _contentRequest) return;
      setState(() {
        _loadingCatalog = false;
        _catalogFailed = true;
        _contentError = e.toString();
      });
    }
  }

  // A previous tab or category may finish after the current one.
  int _contentRequest = 0;

  Future<void> _loadSelectedSource() async {
    final request = ++_contentRequest;
    setState(() {
      _loadingContent = true;
      _contentError = null;
      _albumVideos = const [];
      _homeSections = const [];
      _categories = const [];
      _selectedCat = '';
      _items = const [];
      _nextCursor = null;
      _capyPage = 1;
      _capyHasMore = false;
    });
    try {
      final api = ref.read(watchApiProvider);
      if (_selectedTab == 'album') {
        final vids = await api.albumVideos();
        if (mounted && request == _contentRequest) setState(() => _albumVideos = vids);
      } else if (_selectedTab.startsWith('hpp:')) {
        final pid = _selectedTab.substring(4);
        final plugin = _catalog?.enabledPlugins.where((p) => p.id == pid).firstOrNull;
        List<WatchHomeSection> secs = const [];
        List<WatchCategory> cats = const [];
        if (plugin?.supportsHome != false) {
          try {
            secs = await api.hppHome(pid);
          } catch (_) {}
        }
        if (plugin?.supportsCategories != false) {
          try {
            cats = await api.hppCategories(pid);
          } catch (_) {}
        }
        List<WatchMediaItem> listItems = const [];
        String? next;
        if (secs.isEmpty && cats.isNotEmpty) {
          final firstCat = cats.first.id;
          final page = await api.hppList(pid, category: firstCat);
          listItems = page.items;
          next = page.next;
          if (!mounted || request != _contentRequest) return;
          _selectedCat = firstCat;
        }
        if (mounted && request == _contentRequest) {
          setState(() {
            _homeSections = secs;
            _categories = cats;
            _items = listItems;
            _nextCursor = next;
          });
        }
      } else if (_selectedTab.startsWith('capy:')) {
        final key = _selectedTab.substring(5);
        final prov = _catalog?.enabledCapyProviders.where((p) => p.key == key).firstOrNull;
        if (prov != null) {
          final cats = prov.categories;
          final catId = cats.isNotEmpty ? cats.first.id : '';
          final page = await api.capyList(prov.sid, prov.id, category: catId, page: 1);
          if (mounted && request == _contentRequest) {
            setState(() {
              _categories = cats;
              _selectedCat = catId;
              _items = page.items;
              _capyHasMore = page.hasMore;
            });
          }
        }
      }
    } catch (e) {
      if (mounted && request == _contentRequest) setState(() => _contentError = e.toString());
    } finally {
      if (mounted && request == _contentRequest) setState(() => _loadingContent = false);
    }
  }

  Future<void> _selectCategory(String catId) async {
    final request = ++_contentRequest;
    setState(() {
      _capyHasMore = false;
      _selectedCat = catId;
      _loadingContent = true;
      _contentError = null;
      _items = const [];
      _nextCursor = null;
      _capyPage = 1;
    });
    try {
      final api = ref.read(watchApiProvider);
      if (_selectedTab.startsWith('hpp:')) {
        final pid = _selectedTab.substring(4);
        final res = await api.hppList(pid, category: catId);
        if (mounted && request == _contentRequest) {
          setState(() {
            _items = res.items;
            _nextCursor = res.next;
          });
        }
      } else if (_selectedTab.startsWith('capy:')) {
        final key = _selectedTab.substring(5);
        final prov = _catalog?.enabledCapyProviders.where((p) => p.key == key).firstOrNull;
        if (prov != null) {
          final res = await api.capyList(prov.sid, prov.id, category: catId, page: 1);
          if (mounted && request == _contentRequest) {
            setState(() {
              _items = res.items;
              _capyHasMore = res.hasMore;
            });
          }
        }
      }
    } catch (e) {
      if (mounted && request == _contentRequest) setState(() => _contentError = e.toString());
    } finally {
      if (mounted && request == _contentRequest) setState(() => _loadingContent = false);
    }
  }

  Future<void> _loadMore() async {
    if (_loadingContent) return;
    final request = ++_contentRequest;
    setState(() => _loadingContent = true);
    try {
      final api = ref.read(watchApiProvider);
      if (_selectedTab.startsWith('hpp:') && _nextCursor != null) {
        final pid = _selectedTab.substring(4);
        final res = await api.hppList(pid, category: _selectedCat, cursor: _nextCursor!);
        if (mounted && request == _contentRequest) {
          setState(() {
            _items = [..._items, ...res.items];
            _nextCursor = res.next;
          });
        }
      } else if (_selectedTab.startsWith('capy:') && _capyHasMore) {
        final key = _selectedTab.substring(5);
        final prov = _catalog?.enabledCapyProviders.where((p) => p.key == key).firstOrNull;
        if (prov != null) {
          final nextP = _capyPage + 1;
          final res = await api.capyList(prov.sid, prov.id, category: _selectedCat, page: nextP);
          if (mounted && request == _contentRequest) {
            setState(() {
              _capyPage = nextP;
              _items = [..._items, ...res.items];
              _capyHasMore = res.hasMore;
            });
          }
        }
      }
    } catch (e) {
      if (mounted && request == _contentRequest) {
        ref.read(chatToastProvider.notifier).show(e.toString(), tone: ChatToastTone.error);
      }
    } finally {
      if (mounted && request == _contentRequest) setState(() => _loadingContent = false);
    }
  }

  Future<void> _runAggregateSearch(String raw) async {
    final request = ++_searchRequest;
    final q = raw.trim();
    setState(() {
      _searchMode = q.isNotEmpty;
      _searching = q.isNotEmpty;
      _searchGroups = const [];
      _searchError = null;
    });
    if (q.isEmpty) return;
    try {
      final groups = await ref.read(watchApiProvider).aggregateSearch(q);
      if (!mounted || request != _searchRequest) return;
      setState(() {
        _searchGroups = groups;
        _searching = false;
      });
    } catch (e) {
      if (!mounted || request != _searchRequest) return;
      setState(() {
        _searchError = e.toString();
        _searching = false;
      });
    }
  }

  Future<void> _retryBrowse() {
    if (_catalogFailed) return _loadCatalog();
    if (_selectedCat.isNotEmpty) return _selectCategory(_selectedCat);
    return _loadSelectedSource();
  }

  Future<void> _pickLocalVideo() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.video);
    final file = res?.files.firstOrNull;
    if (file == null || file.path == null || file.path!.isEmpty) return;
    await ref.read(watchControllerProvider.notifier).playLocalVideo(file.path!, file.name);
    if (mounted) context.pop();
  }

  Future<void> _openHppDetail(String pluginId, WatchMediaItem item) async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _WatchDetailSheet(
        sourceType: 'hpp',
        pluginId: pluginId,
        item: item,
        onPlayComplete: () {
          if (mounted) context.pop();
        },
      ),
    );
  }

  Future<void> _openCapyDetail(String sid, String provider, WatchMediaItem item) async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _WatchDetailSheet(
        sourceType: 'capy',
        dramaSrc: sid,
        dramaProvider: provider,
        item: item,
        onPlayComplete: () {
          if (mounted) context.pop();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final baseAsync = ref.watch(chatBaseProvider);
    final headersAsync = ref.watch(mediaCookieHeadersProvider);
    final base = baseAsync.value ?? '';
    final headers = headersAsync.value ?? const <String, String>{};
    final cat = _catalog;

    return ApplePageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          title: const Text('选片源'),
          actions: [
            IconButton(
              tooltip: '本机视频',
              icon: const Icon(Icons.folder_open_rounded),
              onPressed: _pickLocalVideo,
            ),
            IconButton(
              tooltip: '插件管理',
              icon: const Icon(Icons.extension_rounded),
              onPressed: () async {
                await context.push('/watch/plugins');
                await _loadCatalog();
              },
            ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
              child: GlassSearchBar(
                controller: _searchCtrl,
                hintText: '全源聚合搜索片名 / 关键词…',
                onSubmitted: _runAggregateSearch,
                onChanged: (value) {
                  if (_searchMode && value.trim().isEmpty) _runAggregateSearch('');
                },
                onClear: () {
                  _searchCtrl.clear();
                  _runAggregateSearch('');
                },
              ),
            ),
            if (!_searchMode && !_loadingCatalog && !_catalogFailed && cat != null)
              _buildSourceStrip(cat),
            Expanded(
              child: _loadingCatalog
                  ? const Center(child: CircularProgressIndicator())
                  : _searchMode
                      ? _buildSearchResults(base, headers)
                      : _buildBrowseBody(base, headers),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSourceStrip(WatchSourceCatalog cat) {
    final chips = <({String key, String label})>[
      const (key: 'album', label: '相册视频'),
      for (final p in cat.enabledPlugins) (key: 'hpp:${p.id}', label: p.name),
      for (final p in cat.enabledCapyProviders) (key: 'capy:${p.key}', label: p.name),
    ];
    return SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        itemCount: chips.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final c = chips[i];
          final selected = c.key == _selectedTab;
          return ChoiceChip(
            label: Text(c.label),
            selected: selected,
            onSelected: (_) {
              setState(() => _selectedTab = c.key);
              _loadSelectedSource();
            },
          );
        },
      ),
    );
  }

  Widget _buildSearchResults(String base, Map<String, String> headers) {
    if (_searching) return const Center(child: CircularProgressIndicator());
    if (_searchError != null) return Center(child: Text(_searchError!));
    if (_searchGroups.isEmpty) {
      return const Center(child: Text('没有搜到匹配的影片'));
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
      itemCount: _searchGroups.length,
      itemBuilder: (context, gi) {
        final g = _searchGroups[gi];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(g.name,
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700)),
            ),
            SizedBox(
              height: 196,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: g.items.length,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (context, ii) {
                  final item = g.items[ii];
                  return SizedBox(
                    width: 112,
                    child: _PosterCard(
                      item: item,
                      base: base,
                      headers: headers,
                      onTap: () => g.sourceType == 'hpp'
                          ? _openHppDetail(g.pluginId, item)
                          : _openCapyDetail(g.dramaSrc, g.dramaProvider, item),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildBrowseBody(String base, Map<String, String> headers) {
    final showingHome = _selectedCat.isEmpty && _homeSections.isNotEmpty;
    if (_loadingContent && _items.isEmpty && !showingHome && _albumVideos.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_contentError != null && (_catalogFailed || (_items.isEmpty && !showingHome))) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_contentError!, textAlign: TextAlign.center),
              const SizedBox(height: 10),
              ElevatedButton(onPressed: _retryBrowse, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_selectedTab == 'album') {
      if (_albumVideos.isEmpty) {
        return const Center(child: Text('空间相册里还没有视频'));
      }
      return ListView.separated(
        padding: const EdgeInsets.all(14),
        itemCount: _albumVideos.length,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (context, i) {
          final v = _albumVideos[i];
          return LiquidGlassCard(
            child: ListTile(
              leading: const Icon(Icons.movie_rounded),
              title: Text(v.name.isNotEmpty ? v.name : '相册视频',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: v.duration > 0 ? Text('${v.duration.round()} 秒') : null,
              trailing: const Icon(Icons.play_arrow_rounded),
              onTap: () async {
                await ref.read(watchControllerProvider.notifier).playAlbumVideo(v);
                if (context.mounted) context.pop();
              },
            ),
          );
        },
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
      children: [
        if (_categories.isNotEmpty)
          SizedBox(
            height: 42,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _categories.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, i) {
                final c = _categories[i];
                return FilterChip(
                  label: Text(c.label),
                  selected: c.id == _selectedCat,
                  onSelected: (_) => _selectCategory(c.id),
                );
              },
            ),
          ),
        const SizedBox(height: 8),
        if (_selectedCat.isEmpty && _homeSections.isNotEmpty)
          for (final sec in _homeSections) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(sec.title,
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700)),
            ),
            SizedBox(
              height: 196,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: sec.items.length,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (context, i) => SizedBox(
                  width: 112,
                  child: _PosterCard(
                    item: sec.items[i],
                    base: base,
                    headers: headers,
                    onTap: () => _openItem(sec.items[i]),
                  ),
                ),
              ),
            ),
          ],
        if (_items.isNotEmpty) ...[
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 10,
              crossAxisSpacing: 10,
              childAspectRatio: 0.58,
            ),
            itemCount: _items.length,
            itemBuilder: (context, i) => _PosterCard(
              item: _items[i],
              refreshCover: _coverRefresh(_items[i]),
              base: base,
              headers: headers,
              onTap: () => _openItem(_items[i]),
            ),
          ),
          if (_nextCursor != null || _capyHasMore)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: ElevatedButton(
                  onPressed: _loadingContent ? null : _loadMore,
                  child: Text(_loadingContent ? '加载中…' : '加载更多'),
                ),
              ),
            ),
        ],
      ],
    );
  }

  Future<String> Function()? _coverRefresh(WatchMediaItem item) {
    if (!_selectedTab.startsWith('capy:')) return null;
    final key = _selectedTab.substring(5);
    final source = _catalog?.enabledCapyProviders.where((p) => p.key == key).firstOrNull;
    if (source == null) return null;
    return () async {
      final detail = await ref.read(watchApiProvider).capyDetail(source.sid, source.id, item.id, fresh: true);
      return detail.cover;
    };
  }

  void _openItem(WatchMediaItem item) {
    if (_selectedTab.startsWith('hpp:')) {
      _openHppDetail(_selectedTab.substring(4), item);
    } else if (_selectedTab.startsWith('capy:')) {
      final key = _selectedTab.substring(5);
      final prov = _catalog?.enabledCapyProviders.where((p) => p.key == key).firstOrNull;
      if (prov != null) _openCapyDetail(prov.sid, prov.id, item);
    }
  }
}

class _PosterCard extends StatelessWidget {
  const _PosterCard({
    required this.item,
    required this.base,
    required this.headers,
    required this.onTap,
    this.refreshCover,
  });

  final WatchMediaItem item;
  final String base;
  final Map<String, String> headers;
  final VoidCallback onTap;
  final Future<String> Function()? refreshCover;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Container(
                width: double.infinity,
                color: Colors.black12,
                child: WatchCoverImage(
                  item: item,
                  base: base,
                  cookieHeaders: headers,
                  refreshCover: refreshCover,
                ),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            item.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }
}

class _WatchDetailSheet extends ConsumerStatefulWidget {
  const _WatchDetailSheet({
    required this.sourceType,
    this.pluginId = '',
    this.dramaSrc = '',
    this.dramaProvider = '',
    required this.item,
    required this.onPlayComplete,
  });

  final String sourceType;
  final String pluginId;
  final String dramaSrc;
  final String dramaProvider;
  final WatchMediaItem item;
  final VoidCallback onPlayComplete;

  @override
  ConsumerState<_WatchDetailSheet> createState() => _WatchDetailSheetState();
}

class _WatchDetailSheetState extends ConsumerState<_WatchDetailSheet> {
  WatchMediaDetail? _detail;
  String? _error;
  bool _loading = true;
  int _playlistIdx = 0;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final api = ref.read(watchApiProvider);
      final d = widget.sourceType == 'hpp'
          ? await api.hppDetail(widget.pluginId, widget.item.id)
          : await api.capyDetail(widget.dramaSrc, widget.dramaProvider, widget.item.id);
      if (mounted) setState(() => _detail = d);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final detail = _detail;
    final playlists = detail?.playlists ?? const <WatchPlaylist>[];
    final activePl = playlists.isNotEmpty ? playlists[_playlistIdx.clamp(0, playlists.length - 1)] : null;
    return AppleSheetContainer(
      title: detail?.title.isNotEmpty == true ? detail!.title : widget.item.title,
      maxHeightFactor: 0.8,
      child: _loading
          ? const SizedBox(height: 160, child: Center(child: CircularProgressIndicator()))
          : _error != null
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_error!),
                      const SizedBox(height: 8),
                      ElevatedButton(onPressed: _load, child: const Text('重试')),
                    ],
                  ),
                )
              : SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (detail?.description.isNotEmpty == true) ...[
                        Text(detail!.description,
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall),
                        const SizedBox(height: 12),
                      ],
                      if (playlists.length > 1) ...[
                        Wrap(
                          spacing: 8,
                          children: [
                            for (var i = 0; i < playlists.length; i++)
                              ChoiceChip(
                                label: Text(playlists[i].label),
                                selected: i == _playlistIdx,
                                onSelected: (_) => setState(() => _playlistIdx = i),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                      ],
                      if (activePl == null || activePl.episodes.isEmpty)
                        const Text('暂无可播放分集')
                      else
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final ep in activePl.episodes)
                              ActionChip(
                                label: Text(ep.label.isNotEmpty ? ep.label : '第${ep.index}集'),
                                onPressed: () async {
                                  Navigator.of(context).pop();
                                  if (widget.sourceType == 'hpp') {
                                    await ref.read(watchControllerProvider.notifier).playHppEpisode(
                                          pluginId: widget.pluginId,
                                          detail: detail!,
                                          playlist: activePl,
                                          episode: ep,
                                        );
                                  } else {
                                    await ref.read(watchControllerProvider.notifier).playCapyEpisode(
                                          sid: widget.dramaSrc,
                                          provider: widget.dramaProvider,
                                          detail: detail!,
                                          episode: ep.index,
                                        );
                                  }
                                  widget.onPlayComplete();
                                },
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
    );
  }
}
