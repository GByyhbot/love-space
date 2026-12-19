part of 'memories_page.dart';

typedef _StoryFilter = ({String month, String place});

class _StoryBook {
  _StoryBook(this.data) {
    for (final row in (data['images'] as List).cast<Map<String, dynamic>>()) {
      final image = ChatMedia.fromJson(row);
      images[image.id] = image;
    }
  }

  final Map<String, dynamic> data;
  final images = <String, ChatMedia>{};

  List<ChatMedia> photos(Map<String, dynamic> row) =>
      (row['pictures'] as List).map((id) => images[id]).whereType<ChatMedia>().toList();
}

final _storiesProvider = FutureProvider.autoDispose
    .family<_StoryBook, _StoryFilter>((ref, filter) async {
  ref.watch(api.sessionScopeProvider);
  ref.listen(sseEventsProvider, (_, next) {
    if (next.value?.other == true || next.value?.refresh == true) {
      ref.invalidateSelf();
    }
  });
  final dio = await ref.watch(api.dioProvider.future);
  final response = await dio.get('/api/memories/stories', queryParameters: {
    if (filter.month.isNotEmpty) 'month': filter.month,
    if (filter.place.isNotEmpty) 'place': filter.place,
  });
  return _StoryBook(api.readPayload<Map<String, dynamic>>(response));
});

class _MemoryStoriesPage extends ConsumerStatefulWidget {
  const _MemoryStoriesPage({required this.month, required this.place});

  final String month;
  final String place;

  @override
  ConsumerState<_MemoryStoriesPage> createState() => _MemoryStoriesState();
}

class _MemoryStoriesState extends ConsumerState<_MemoryStoriesPage>
    with WidgetsBindingObserver {
  late String _month = widget.month;
  bool _album = false;
  String _trip = '';
  String? _day;

  _StoryFilter get _filter => (month: _month, place: widget.place);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ref.invalidate(_storiesProvider(_filter));
    }
  }

  Future<void> _pickMonth(String month, List<String> months) async {
    final value = await showSelectionSheet<String>(
      context: context,
      title: '选择故事月份',
      selected: month,
      options: [for (final m in months) SelectionOption(value: m, label: m)],
    );
    if (!mounted || value == null || value == month) return;
    setState(() {
      _month = value;
      _trip = '';
      _day = null;
    });
  }

  Future<void> _pickAlbum(List<Map<String, dynamic>> trips) async {
    final value = await showSelectionSheet<String>(
      context: context,
      title: '选择自动相册',
      selected: _trip,
      options: [
        const SelectionOption(value: '', label: '整月照片'),
        for (final t in trips)
          SelectionOption(value: t['id'] as String, label: "${t['date']} · ${t['title']}"),
      ],
    );
    if (mounted && value != null) setState(() => _trip = value);
  }

  @override
  Widget build(BuildContext context) {
    final provider = _storiesProvider(_filter);
    final result = ref.watch(provider);
    final data = result.asData?.value;
    return GlassPageScaffold(
      title: _album ? '自动相册' : '回忆故事',
      actions: [
        TextButton.icon(
          onPressed: () => setState(() => _album = !_album),
          icon: Icon(_album ? Icons.menu_book_outlined : Icons.photo_library_outlined),
          label: Text(_album ? '看故事' : '自动相册'),
        ),
      ],
      body: Padding(
        padding: EdgeInsets.only(top: glassPageTopInset(context) + 8),
        child: SafeArea(
          top: false,
          child: result.isLoading
              ? const Center(child: CircularProgressIndicator())
              : data == null
                  ? Center(child: TextButton(
                      onPressed: () => ref.invalidate(provider),
                      child: const Text('暂时无法读取故事，点此重试'),
                    ))
                  : _body(data),
        ),
      ),
    );
  }

  Widget _body(_StoryBook book) {
    final data = book.data;
    final month = data['month'] as String;
    final months = List<String>.from(data['months']);
    final days = (data['chapters'] as List).cast<Map<String, dynamic>>();
    final trips = (data['trips'] as List).cast<Map<String, dynamic>>();
    final images = book.images;
    final trip = trips.where((t) => t['id'] == _trip).firstOrNull;
    final start = days.indexWhere((day) => day['date'] == _day);
    final current = start < 0 ? 0 : start;

    return Column(children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(children: [
          if (month.isNotEmpty)
            ActionChip(
              label: Text(month),
              avatar: const Icon(Icons.calendar_month_outlined),
              onPressed: months.isEmpty ? null : () => _pickMonth(month, months),
            ),
          const SizedBox(width: 12),
          Expanded(child: Text(
            _album
                ? '${trip == null ? images.length : (trip['pictures'] as List).length} 张照片'
                : days.isEmpty ? '暂无记录' : '第 ${current + 1} / ${days.length} 天',
            textAlign: TextAlign.end,
          )),
        ]),
      ),
      if (widget.place.isNotEmpty)
        Text('在 ${widget.place} 的日子', maxLines: 1, overflow: TextOverflow.ellipsis),
      if (_album && trips.isNotEmpty)
        TextButton.icon(
          onPressed: () => _pickAlbum(trips),
          icon: const Icon(Icons.expand_more),
          label: Text(trip?['title'] ?? '整月照片', maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      if (days.isEmpty)
        const Expanded(child: Center(child: Text('这里还没有共享回忆')))
      else if (_album)
        Expanded(child: images.isEmpty
            ? const Center(child: Text('这个月还没有共享照片'))
            : _gallery(trip == null ? images.values.toList() : book.photos(trip),
                key: ValueKey((month, trip?['id']))))
      else ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
          child: LinearProgressIndicator(
            value: (current + 1) / days.length,
            borderRadius: BorderRadius.circular(4),
          ),
        ),
        Expanded(child: _StoryPager(
          key: ObjectKey(data),
          initial: current,
          count: days.length,
          onChanged: (i) => setState(() => _day = days[i]['date']),
          builder: (_, i) {
            final day = days[i];
            final date = day['date'] as String;
            final places = (day['places'] as List).join(' · ');
            final moods = (day['moods'] as List).join(' ');
            final theme = Theme.of(context);
            return _gallery(book.photos(day), key: ValueKey(date), header: LiquidGlassCard(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('$date  $moods', style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.primary)),
                const SizedBox(height: 10),
                Text(day['title'], style: theme.textTheme.headlineSmall),
                if (places.isNotEmpty) Text(places),
                if (day['quote'] != '')
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text('“${day['quote']}”', style: theme.textTheme.titleMedium),
                  ),
                Text(day['summary'], style: theme.textTheme.bodySmall),
                TextButton.icon(
                  onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => MemoriesPage(day: date),
                  )),
                  icon: const Icon(Icons.history_rounded),
                  label: const Text('回看这一天'),
                ),
              ]),
            ));
          },
        )),
      ],
    ]);
  }

  Widget _gallery(List<ChatMedia> images, {required Key key, Widget? header}) {
    return CustomScrollView(
      key: key,
      slivers: [
        if (header != null)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            sliver: SliverToBoxAdapter(child: header),
          ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          sliver: SliverGrid.builder(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: header == null ? 3 : images.length == 1 ? 1 : 2,
              crossAxisSpacing: 6,
              mainAxisSpacing: 6,
            ),
            itemCount: images.length,
            itemBuilder: (_, index) => LayoutBuilder(
              builder: (context, box) => MediaImageView(
                mid: images[index].id,
                size: box.maxWidth,
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => ImageViewerPage(images: images, initialIndex: index),
                )),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _StoryPager extends StatefulWidget {
  const _StoryPager({
    required super.key, required this.initial, required this.count,
    required this.builder, required this.onChanged,
  });

  final int initial;
  final int count;
  final IndexedWidgetBuilder builder;
  final ValueChanged<int> onChanged;

  @override
  State<_StoryPager> createState() => _StoryPagerState();
}

class _StoryPagerState extends State<_StoryPager> {
  late final _pages = PageController(initialPage: widget.initial, keepPage: false);
  late int _index = widget.initial;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _move(int index) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _pages.jumpToPage(index);
    } else {
      _pages.animateToPage(index, duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Expanded(child: PageView.builder(
        controller: _pages,
        itemCount: widget.count,
        itemBuilder: widget.builder,
        onPageChanged: (i) {
          setState(() => _index = i);
          widget.onChanged(i);
        },
      )),
      Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        IconButton(
          tooltip: '上一天',
          onPressed: _index > 0 ? () => _move(_index - 1) : null,
          icon: const Icon(Icons.chevron_left_rounded),
        ),
        TextButton(
          onPressed: _index > 0 ? () => _move(0) : null,
          child: const Text('从头看'),
        ),
        IconButton(
          tooltip: '下一天',
          onPressed: _index + 1 < widget.count ? () => _move(_index + 1) : null,
          icon: const Icon(Icons.chevron_right_rounded),
        ),
      ]),
    ]);
  }
}
