part of 'memories_page.dart';

void openAnnualMemories(BuildContext context) {
  Navigator.of(context).push(MaterialPageRoute<void>(
    builder: (_) => const _AnnualMemoriesPage(),
  ));
}

final _annualProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, int?>((ref, year) async {
  ref.watch(api.sessionScopeProvider);
  ref.listen(sseEventsProvider, (_, next) {
    if (next.value?.other == true || next.value?.refresh == true) {
      ref.invalidateSelf();
    }
  });
  final dio = await ref.watch(api.dioProvider.future);
  final response = await dio.get('/api/memories/annual', queryParameters: {
    'year': ?year,
  });
  return api.readPayload<Map<String, dynamic>>(response);
});

class _AnnualMemoriesPage extends ConsumerStatefulWidget {
  const _AnnualMemoriesPage();

  @override
  ConsumerState<_AnnualMemoriesPage> createState() => _AnnualMemoriesState();
}

class _AnnualMemoriesState extends ConsumerState<_AnnualMemoriesPage>
    with WidgetsBindingObserver {
  int? _year;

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
      ref.invalidate(_annualProvider(_year));
    }
  }

  Future<void> _select(int current, List<int> years) async {
    final selected = await showSelectionSheet<int>(
      context: context,
      title: '选择年份',
      selected: current,
      options: [
        for (final y in years) SelectionOption(value: y, label: '$y 年'),
      ],
    );
    if (mounted && selected != null && selected != current) {
      setState(() => _year = selected);
    }
  }

  void _open(MemoriesPage page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  @override
  Widget build(BuildContext context) {
    final provider = _annualProvider(_year);
    final result = ref.watch(provider);
    final data = result.asData?.value;
    final years = List<int>.from(data?['years'] ?? const []);
    final year = data?['year'] as int?;
    return GlassPageScaffold(
      title: '双人年度回忆',
      actions: [
        if (year != null && years.isNotEmpty)
          TextButton(
            onPressed: () => _select(year, years),
            child: Text('$year 年 ▾'),
          ),
      ],
      body: RefreshIndicator(
        onRefresh: () async {
          try {
            ref.invalidate(provider);
            await ref.read(provider.future);
          } catch (_) {
            // The provider exposes the failure to the retry button below.
          }
        },
        child: ListView(
          key: ValueKey(_year),
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(16, glassPageTopInset(context) + 16, 16, 48),
          children: [
            if (result.isLoading)
              const Center(child: CircularProgressIndicator())
            else if (result.hasError)
              TextButton(
                onPressed: () => ref.invalidate(provider),
                child: const Text('暂时无法读取年度回忆，点此重试'),
              )
            else if (data == null || data['days'] == 0)
              const Center(child: Text('这一年还没有共享回忆'))
            else
              ..._sections(data),
          ],
        ),
      ),
    );
  }

  List<Widget> _sections(Map<String, dynamic> data) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final year = data['year'].toString().padLeft(4, '0');
    final months = List<int>.from(data['months']);
    final moods = (data['top_moods'] as List).cast<Map>();
    final trips = (data['journeys'] as List).cast<Map>();
    final places = (data['top_places'] as List).cast<Map>();
    final best = data['highlight'] as Map<String, dynamic>?;
    return [
      LiquidGlassCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('$year 年，我们留下了', style: theme.textTheme.titleMedium),
          Text('${data['days']} 天回忆',
              style: theme.textTheme.headlineMedium?.copyWith(color: cs.primary)),
          Text('其中 ${data['both_days']} 天，两个人都留下了记录'),
          const Divider(height: 28),
          Wrap(spacing: 16, runSpacing: 8, children: [
            Text('${data['posts']} 条动态'),
            Text('${data['photos']} 张照片'),
            Text('${data['moods']} 份心情'),
            Text('${data['anniversaries']} 个纪念日'),
          ]),
          if (moods.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(spacing: 12, children: [
              const Text('常见心情'),
              for (final m in moods) Text('${m['emoji']}  ${m['count']} 次'),
            ]),
          ],
        ]),
      ),
      const SizedBox(height: 16),
      LiquidGlassCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('每月记录天数', style: theme.textTheme.titleLarge),
          const Text('点月份，回到那段时光'),
          for (final (i, count) in months.indexed)
            if (count > 0)
              InkWell(
                onTap: () => _open(MemoriesPage(
                  initialMonth: '$year-${(i + 1).toString().padLeft(2, '0')}',
                )),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(children: [
                    Text('${i + 1} 月'),
                    const SizedBox(width: 14),
                    Expanded(child: LinearProgressIndicator(
                      value: count / 31,
                      minHeight: 8,
                      borderRadius: BorderRadius.circular(8),
                    )),
                    const SizedBox(width: 14),
                    Text('$count 天'),
                    const Icon(Icons.chevron_right_rounded),
                  ]),
                ),
              ),
        ]),
      ),
      const SizedBox(height: 16),
      LiquidGlassCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('一起走过的地方', style: theme.textTheme.titleLarge),
          Text('${trips.length} 段旅记 · 到访 ${data['visits']} 次'),
          if (places.isNotEmpty)
            Wrap(spacing: 12, children: [
              for (final place in places) Text('${place['name']} · ${place['count']} 次'),
            ]),
          const SizedBox(height: 8),
          Text('旅记按出发年统计，只计算已勾选到访且日期已到的站点。',
              style: theme.textTheme.bodySmall),
        ]),
      ),
      if (best != null) ...[
        const SizedBox(height: 20),
        Text('记录最多的一天', style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        MemoryDayCard(
          data: best,
          onTap: () => _open(MemoriesPage(day: best['date'] as String)),
        ),
      ],
      for (final trip in trips)
        ListTile(
          leading: const Icon(Icons.place_outlined),
          title: Text(trip['title']),
          subtitle: Text("${trip['date']} · 到访 ${trip['visits']} 站 · ${trip['photos']} 张照片"),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => context.push('/together/trips/${trip['id']}'),
        ),
    ];
  }
}
