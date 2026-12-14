part of 'trip_page.dart';

extension _TripActions on _TripPageState {
  Future<void> _tools(Trip trip, int day) async {
    final choice = await showSelectionSheet<String>(
      context: context,
      title: '旅行工具',
      selected: '',
      options: const [
        SelectionOption(
          value: 'ai',
          label: 'AI 生成攻略',
          leading: Icon(Icons.auto_awesome_outlined),
        ),
        SelectionOption(
          value: 'book',
          label: '导入车票、机票或酒店订单',
          leading: Icon(Icons.confirmation_number_outlined),
        ),
        SelectionOption(
          value: 'map',
          label: '当天路线与顺序优化',
          leading: Icon(Icons.route_outlined),
        ),
        SelectionOption(
          value: 'album',
          label: '旅行相册',
          leading: Icon(Icons.photo_library_outlined),
        ),
        SelectionOption(
          value: 'report',
          label: '双人回忆报告',
          leading: Icon(Icons.auto_stories_outlined),
        ),
      ],
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case 'ai':
        await _importStops(trip, day, true);
      case 'book':
        await _importStops(trip, day, false);
      case 'map':
        await _route(trip, day);
      case 'album':
        _memories(trip, true);
      case 'report':
        _memories(trip, false);
    }
  }

  Future<TripData> _request(String action, TripData data) async {
    final dio = await ref.read(api.dioProvider.future);
    final res = await dio.post(
      '/api/trips/$action',
      data: data,
      options: Options(receiveTimeout: const Duration(seconds: 55)),
    );
    return api.readPayload<TripData>(res);
  }

  Future<void> _importStops(Trip trip, int day, bool ai) async {
    final scope = ref.read(api.sessionScopeProvider);
    var destination = trip.title,
        text = '',
        count = (trip.days - day + 1).clamp(1, 7).toString();
    var rows = <TripData>[];
    var skipped = 0;
    final ok = await showFormSheet(
      context,
      title: ai ? '从第 $day 天开始规划' : '粘贴行程订单',
      saveLabel: ai ? '生成预览' : '识别预览',
      onSave: (_, _) {},
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (ai) ...[
            _field('目的地', destination, (v) => destination = v, limit: 80),
            _field('天数（最多 7 天）', count, (v) => count = v, numeric: true),
            _field(
              '旅行偏好',
              text,
              (v) => text = v,
              limit: 300,
              lines: 3,
              hint: '喜欢自然风景，节奏轻松',
            ),
            const Text('仅将上面三项发给配置的 AI 服务。请勿填写隐私信息。'),
          ] else ...[
            const Text('每行一笔，需包含行程内的日期和车次、航班号或酒店名。仅在本机识别，请先去掉姓名、证件号和订单号。'),
            _field(
              '订单文本',
              text,
              (v) => text = v,
              limit: 8000,
              lines: 6,
              hint: '06月01日 09:30 G101 北京南→上海虹桥\n06月02日 MU5102\n06月03日 入住湖畔酒店',
            ),
          ],
        ],
      ),
      asyncSave: () async {
        if (!mounted || ref.read(api.sessionScopeProvider) != scope) {
          return false;
        }
        if (ai) {
          final n = int.tryParse(count);
          if (destination.trim().isEmpty ||
              n == null ||
              n < 1 ||
              n > 7 ||
              day + n - 1 > trip.days) {
            _warn('请填写目的地，天数不能超出剩余行程或 7 天');
            return false;
          }
          try {
            final result = await _request('plan', {
              'destination': destination.trim(),
              'preference': text.trim(),
              'days': n,
            });
            rows = freshStops(trip, [
              for (final row in result['stops'])
                {
                  ...Map<String, dynamic>.from(row),
                  'day': day + (row['day'] as int) - 1,
                },
            ]);
          } catch (e) {
            _warn(api.errorDetail(e));
            return false;
          }
        } else {
          final lines = text
              .split('\n')
              .where((s) => s.trim().isNotEmpty)
              .toList();
          rows = freshStops(
            trip,
            lines.map((s) => bookingStop(trip, s)).whereType<TripData>(),
          );
          skipped = lines.length - rows.length;
        }
        if (rows.isEmpty) {
          _warn('没有可追加的安排，请检查日期、格式或重复项');
          return false;
        }
        return true;
      },
    );
    if (!mounted || ok != true || ref.read(api.sessionScopeProvider) != scope) {
      return;
    }
    final selected = rows.toSet();
    await showFormSheet(
      context,
      title: '确认行程',
      saveLabel: '追加到旅记',
      onSave: (_, _) {},
      builder: (set) => Column(
        children: [
          Text(
            ai
                ? '请核对开放时间和交通安排。不会覆盖已有行程。'
                : '跳过 $skipped 行未识别、重复或超出行程的内容。请核对日期和名称。',
          ),
          for (final row in rows)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: selected.contains(row),
              title: Text(row['name']),
              subtitle: Text(
                '${tripDate(trip.date(row['day']))}  ${row['time']}\n${row['note'] ?? ""}'
                    .trim(),
              ),
              onChanged: (v) => set(() {
                if (v == true) {
                  selected.add(row);
                } else {
                  selected.remove(row);
                }
              }),
            ),
        ],
      ),
      asyncSave: () async {
        if (selected.isEmpty) {
          _warn('请至少勾选一项');
          return false;
        }
        return _write(trip, {
          'entries': [...trip.entries, ...rows.where(selected.contains)],
        }, session: scope);
      },
    );
  }

  Future<void> _pin(Trip trip, int index) async {
    final scope = ref.read(api.sessionScopeProvider);
    final item = trip.entries[index];
    var query = item['name'] as String,
        coords = pinned(item) ? '${item['lng']},${item['lat']}' : '';
    var results = <TripData>[];
    var waiting = false;
    await showFormSheet(
      context,
      title: '标记地图位置',
      saveLabel: '保存坐标',
      onSave: (_, _) {},
      builder: (set) => Builder(
        builder: (ctx) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _field('搜索地点（建议带城市）', query, (v) => query = v, limit: 80),
            OutlinedButton.icon(
              onPressed: waiting
                  ? null
                  : () async {
                      if (query.trim().isEmpty) return;
                      set(() {
                        waiting = true;
                        results = [];
                      });
                      try {
                        final response = await _request('places', {
                          'keyword': query.trim(),
                        });
                        if (!ctx.mounted) return;
                        results = (response['places'] as List).cast<TripData>();
                        if (results.isEmpty) _warn('没有匹配地点，请加上城市名称');
                      } catch (e) {
                        _warn(api.errorDetail(e));
                      } finally {
                        if (ctx.mounted) set(() => waiting = false);
                      }
                    },
              icon: const Icon(Icons.search),
              label: Text(waiting ? '搜索中…' : '在高德搜索'),
            ),
            for (final p in results)
              ListTile(
                title: Text(p['name']),
                subtitle: Text(p['address']),
                selected: coords == '${p['lng']},${p['lat']}',
                onTap: () => set(() => coords = '${p['lng']},${p['lat']}'),
              ),
            KeyedSubtree(
              key: ValueKey(coords),
              child: _field(
                '高德坐标（经度,纬度）',
                coords,
                (v) => coords = v,
                limit: 55,
                hint: '可手填，清空后保存可移除标记',
              ),
            ),
            const Text('仅在搜索时向高德发送关键词。保存前请核对位置。'),
          ],
        ),
      ),
      asyncSave: () async {
        final parts = coords.replaceAll('，', ',').split(',');
        final lng = double.tryParse(parts.first),
            lat = double.tryParse(parts.last);
        final clear = coords.trim().isEmpty;
        if (!clear &&
            (parts.length != 2 ||
                lng == null ||
                lat == null ||
                !lng.isFinite ||
                !lat.isFinite ||
                lng.abs() > 180 ||
                lat.abs() > 90)) {
          _warn('请输入有效的经度,纬度');
          return false;
        }
        final entries = trip.entries.toList();
        entries[index] = {
          ...item,
          'lat': clear ? null : lat,
          'lng': clear ? null : lng,
        };
        return _write(trip, {'entries': entries}, session: scope);
      },
    );
  }

  Future<void> _route(Trip trip, int day) async {
    final scope = ref.read(api.sessionScopeProvider);
    final ids = trip.indices('stop', day);
    final before = ids.map((i) => trip.entries[i]).toList();
    final missing = before.where((e) => !pinned(e)).toList();
    if (before.isEmpty) {
      _warn('请先添加当天的行程');
      return;
    }
    if (missing.isNotEmpty) {
      _warn('请先为「${missing.first['name']}」等 ${missing.length} 站标记位置');
      return;
    }
    final after = shorterRoute(before);
    final better = routeMeters(after) < routeMeters(before);
    String km(List<TripData> r) => (routeMeters(r) / 1000).toStringAsFixed(2);
    await showFormSheet(
      context,
      title: '第 $day 天 · 计划路线',
      saveLabel: better ? '采用顺序' : '完成',
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TripMap(points: after, route: true),
          const SizedBox(height: 12),
          Text(
            '站间直线距离 ${km(before)} km${better ? " → ${km(after)} km" : ""}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text(
            before.length > 80
                ? '超过 80 站，仅展示原顺序。'
                : better
                ? '已保留首站、已到访和定时安排。虚线仅供排行程参考。'
                : '没有找到更短的顺序。可调整未定时且未到访的地点。',
          ),
          for (final (i, p) in after.indexed)
            ListTile(
              leading: Text('${i + 1}'),
              title: Text(p['name']),
              trailing: Text(p['time']),
            ),
        ],
      ),
      onSave: (close, _) => close(),
      asyncSave: !better
          ? null
          : () async {
              final entries = trip.entries.toList();
              for (final (i, id) in ids.indexed) {
                entries[id] = after[i];
              }
              return _write(trip, {'entries': entries}, session: scope);
            },
    );
  }

  void _footprints(List<Trip> trips) {
    final visited = [
      for (final trip in trips)
        for (final stop in trip.ofType('stop'))
          if (stop['done'] == true)
            {
              ...stop,
              'trip': trip.title,
              'date': tripDate(trip.date(stop['day'])),
            },
    ];
    final points = visited.where(pinned).toList();
    showFormSheet(
      context,
      title: '共同旅行足迹',
      saveLabel: '完成',
      onSave: (close, _) => close(),
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (points.isNotEmpty) TripMap(points: points, route: false),
          const SizedBox(height: 12),
          Text('已到访 ${visited.length} 站，${points.length} 站有坐标。只显示旅记中勾选的地点。'),
          if (points.isEmpty) const Text('在行程卡片上点「标记位置」，再勾选到访。'),
          for (final (i, p) in points.indexed)
            ListTile(
              leading: Text('${i + 1}'),
              title: Text(p['name']),
              subtitle: Text('${p['trip']} · ${p['date']}'),
            ),
        ],
      ),
    );
  }

  void _memories(Trip trip, bool album) {
    final photos = travelPhotos(trip);
    final report = tripReport(trip);
    final base = ref.read(chatBaseProvider).value;
    final headers = ref.read(mediaCookieHeadersProvider).value;
    showFormSheet(
      context,
      title: album ? '旅行相册 · ${photos.length} 张' : '双人回忆报告',
      saveLabel: '完成',
      onSave: (close, _) => close(),
      builder: (_) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!album) ...[
            if (DateTime.now().isBefore(trip.date(trip.days + 1)))
              const Text('旅行尚未结束，报告会随行程更新。'),
            const SizedBox(height: 10),
            SelectableText(
              report,
              style: Theme.of(context).textTheme.bodyLarge
                  ?.copyWith(height: 1.65),
            ),
            const Divider(),
          ],
          if (photos.isEmpty) const Text('在行程地点添加照片后，会按日期自动收录到这里。'),
          for (final p in photos) ...[
            const SizedBox(height: 12),
            if (base != null && headers != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: SizedBox(
                  height: 225,
                  child: InteractiveViewer(
                    maxScale: 5,
                    child: CachedNetworkImage(
                      imageUrl: mediaUrl(base, p['photo']),
                      httpHeaders: headers,
                      fit: BoxFit.contain,
                      memCacheWidth: 1440,
                      errorWidget: (_, _, _) =>
                          const Icon(Icons.broken_image_outlined),
                    ),
                  ),
                ),
              )
            else
              const Text('照片暂不可用，请稍后重试'),
            Text('${tripDate(trip.date(p['day']))}  ·  ${p['name']}'),
            if (album && p['note'] != '') Text(p['note']),
          ],
        ],
      ),
    );
  }
}
