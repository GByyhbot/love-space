part of 'trip_page.dart';

class _JourneyMap extends ConsumerStatefulWidget {
  const _JourneyMap({
    super.key,
    required this.page,
    required this.trip,
    required this.day,
  });
  final _TripPageState page;
  final Trip trip;
  final int day;
  @override
  ConsumerState<_JourneyMap> createState() => _JourneyMapState();
}

class _JourneyMapState extends ConsumerState<_JourneyMap> {
  final roads = <int, TripData>{};
  PeerTrackDay? track;
  bool all = false, busy = false;
  String status = '';
  Trip get trip => widget.trip;

  Future<void> _load(List<(int, int)> legs) async {
    final scope = ref.read(api.sessionScopeProvider);
    setState(() {
      busy = true;
      status = '';
    });
    TripData point(int i) => {
      'lat': trip.entries[i]['lat'],
      'lng': trip.entries[i]['lng'],
    };
    try {
      for (final (a, b) in legs) {
        if (!mounted || scope != ref.read(api.sessionScopeProvider)) return;
        if (roads.containsKey(b)) continue;
        final road = await widget.page._request('road', {
          'origin': point(a),
          'destination': point(b),
          'mode': travelMode(trip, trip.entries[b]),
        });
        if (!mounted || scope != ref.read(api.sessionScopeProvider)) return;
        setState(() => roads[b] = road);
      }
    } catch (e) {
      if (mounted) status = api.errorDetail(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _actual() async {
    if (track != null) {
      setState(() {
        track = null;
        status = '';
      });
      return;
    }
    final scope = ref.read(api.sessionScopeProvider);
    setState(() {
      busy = true;
      status = '';
    });
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (!mounted || scope != ref.read(api.sessionScopeProvider)) return;
      final result = await fetchPeerTrack(
        dio,
        date: tripDate(trip.date(widget.day)),
      );
      if (mounted && scope == ref.read(api.sessionScopeProvider)) {
        track = result;
      }
    } catch (e) {
      if (mounted) status = '暂时无法读取已共享轨迹';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _navigate(TripData e) async {
    final mode = switch (travelMode(trip, e)) {
      '步行' => 'walk',
      '骑行' => 'ride',
      '地铁' || '公交' => 'bus',
      _ => 'car',
    };
    final uri = Uri.https('uri.amap.com', '/navigation', {
      'to': "${e['lng']},${e['lat']},${e['name']}",
      'mode': mode,
      'callnative': '1',
    });
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {}
    if (mounted) widget.page._warn('无法打开导航');
  }

  @override
  Widget build(BuildContext context) {
    final day = widget.day;
    final points = <TripData>[], lines = <TripData>[], ids = <int>[];
    final legs = <(int, int)>[];
    final palette = [
      Colors.indigo,
      Colors.teal,
      Colors.deepPurple,
      Colors.brown,
      Colors.blue,
    ];
    void line(List<TripData> path, Color color, bool dashed) {
      lines.add({
        'points': path,
        'color': color.toARGB32().toSigned(32),
        'dashed': dashed,
      });
    }

    for (var d = all ? 1 : day; d <= (all ? trip.days : day); d++) {
      final selected = trip.indices('stop', d);
      ids.addAll(selected);
      for (final (j, i) in selected.indexed) {
        final e = trip.entries[i];
        if (!pinned(e)) continue;
        points.add({...e, 'trip': '第 $d 天 · 第 ${j + 1} 站'});
        if (j == 0) continue;
        final prev = selected[j - 1];
        final start = trip.entries[prev];
        if (!pinned(start)) continue;
        final road = roads[i];
        if (['自驾', '打车', '步行', '骑行'].contains(travelMode(trip, e))) {
          legs.add((prev, i));
        }
        line(
          road == null ? [start, e] : (road['points'] as List).cast<TripData>(),
          palette[(d - 1) % palette.length],
          road == null,
        );
      }
    }
    final actual = track;
    final info = <String>[];
    if (!all && actual != null) {
      for (final (side, label, color) in [
        (actual.mine, '我', Colors.orange),
        (actual.peer, 'TA', Colors.pink),
      ]) {
        final parts = trackPresentation(side);
        for (final run in parts.runs) {
          line(
            [
              for (final p in run) {'lat': p.lat, 'lng': p.lng},
            ],
            color,
            false,
          );
        }
        for (final p in parts.singles) {
          points.add({'name': '$label · 独立采样点', 'lat': p.lat, 'lng': p.lng});
        }
        info.add(
          '$label · ${parts.runs.length} 段 · ${parts.singles.length} 个单点',
        );
      }
    }
    final pending = legs.where((pair) => !roads.containsKey(pair.$2)).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('全程概览 · 按天分色'),
          value: all,
          onChanged: busy
              ? null
              : (v) => setState(() {
                  all = v;
                  status = '';
                }),
        ),
        if (points.isNotEmpty || lines.isNotEmpty)
          TripMap(
            key: ValueKey('$all:${roads.length}:${track != null}'),
            points: points,
            route: false,
            lines: lines,
          )
        else
          const Text('先标记地点，只有相邻且均已标记的站点才连线。'),
        const Text('虚线是计划示意，实线为已查询道路。跨天、缺坐标处不连线。'),
        if (!all) ...[
          if (pending.isNotEmpty)
            OutlinedButton(
              onPressed: busy ? null : () => _load(pending.take(12).toList()),
              child: Text('向高德发送起终点 · 查询 ${pending.length.clamp(1, 12)} 段道路'),
            ),
          if (legs.isEmpty) const Text('道路查询支持步行、骑行、自驾和打车。火车、航班等仅显示示意。'),
          OutlinedButton(
            onPressed: busy ? null : _actual,
            child: Text(track == null ? '对比当天已共享轨迹' : '隐藏实际轨迹'),
          ),
          if (track != null) Text('实际轨迹 · 橙色为我，粉色为 TA\n${info.join('  ')}'),
          TextButton(
            onPressed: () => widget.page._route(trip, day),
            child: const Text('按直线距离优化当天顺序'),
          ),
        ],
        if (busy) const LinearProgressIndicator(),
        if (status.isNotEmpty) Text(status),
        for (final i in ids) _row(i),
      ],
    );
  }

  Widget _row(int i) {
    final e = trip.entries[i], road = roads[i];
    final minutes = road == null ? 0 : ((road['seconds'] as int) / 60).ceil();
    final km = road == null ? 0.0 : (road['meters'] as int) / 1000;
    return Card(
      child: Column(
        children: [
          ListTile(
            title: Text("第 ${e['day']} 天 · ${e['name']}"),
            subtitle: Text(
              "${travelMode(trip, e)} · ${pinned(e) ? '已标记' : '缺坐标'}",
            ),
            onTap: () => widget.page._pin(trip, i),
            trailing: pinned(e)
                ? IconButton(
                    tooltip: '高德导航',
                    icon: const Icon(Icons.navigation_outlined),
                    onPressed: () => _navigate(e),
                  )
                : null,
          ),
          if (road != null)
            TextButton(
              onPressed: () => widget.page._visit(
                trip,
                i,
                roadMinutes: minutes,
                roadKm: km.round(),
              ),
              child: Text('${km.toStringAsFixed(2)} 公里 · 约 $minutes 分钟 · 填入规划'),
            ),
        ],
      ),
    );
  }
}
