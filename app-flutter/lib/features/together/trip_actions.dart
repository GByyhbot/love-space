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

  Future<TripData> _request(String action, TripData data, {
    bool Function()? active,
  }) async {
    final dio = await ref.read(api.dioProvider.future);
    if (active != null && !active()) throw const FormatException();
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
        count = (trip.days - day + 1).toString();
    final remaining = trip.days - day + 1;
    final brief = sharedBrief(trip);
    var includeBrief = travelPlans(trip).any((p) => p['share_ai'] == true);
    var includeTransit = false, includeFixed = false, style = '常规';
    final fixed = trip
        .ofType('stop')
        .where(
          (e) =>
              e['visit']?['locked'] == true || e['visit']?['booking'] == '已订',
        );
    var compare = false;
    TripDraft? draft, second;
    var alternate = <TripData>[];
    var promoted = false;
    var running = false, open = true;
    var status = '';
    late StateSetter repaint;
    bool active() =>
        open && mounted && ref.read(api.sessionScopeProvider) == scope;
    void update(String message) {
      if (active()) repaint(() => status = message);
    }

    var rows = <TripData>[];
    var skipped = 0;
    final ok = await showFormSheet(
      context,
      title: ai ? '从第 $day 天开始规划' : '粘贴行程订单',
      saveLabel: ai ? '生成预览' : '识别预览',
      onSave: (_, _) {},
      builder: (set) {
        repaint = set;
        final n = int.tryParse(count.trim()) ?? 0;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ai) ...[
              if (status.isNotEmpty) ...[
                if (running) const LinearProgressIndicator(),
                Text(status, style: Theme.of(context).textTheme.titleSmall),
              ],
              AbsorbPointer(
                absorbing: running,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _field(
                      '目的地',
                      destination,
                      (v) => destination = v,
                      limit: 80,
                    ),
                    _field(
                      '规划天数（剩余 $remaining 天）',
                      count,
                      (v) => set(() => count = v),
                      numeric: true,
                    ),
                    if (n > 0 && n <= remaining)
                      Text(
                        '${tripDate(trip.date(day))} 至 ${tripDate(trip.date(day + n - 1))}'
                        ' · 预计调用 AI ${planCalls(n) * (compare ? 2 : 1)} 次，可能产生费用',
                      ),
                    if (n > 7 && n <= remaining)
                      const Text('先规划整体路线，再分段细化。达到频率限制后会等待，关闭窗口将停止后续请求。'),
                    _field(
                      '旅行偏好',
                      text,
                      (v) => text = v,
                      limit: 300,
                      lines: 3,
                      hint: '喜欢自然风景，节奏轻松',
                    ),
                    _choice('方案', style, [
                      '常规',
                      '少走路',
                      '省钱',
                      '雨天室内',
                    ], (v) => set(() => style = v)),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('另生成一份备选方案'),
                      subtitle: const Text('额外调用模型，预览时二选一'),
                      value: compare,
                      onChanged: (v) => set(() => compare = v ?? false),
                    ),
                    if (trip.body['journey'] != null)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('附带全程和每日交通偏好'),
                        value: includeTransit,
                        onChanged: (v) =>
                            set(() => includeTransit = v ?? false),
                      ),
                    if (fixed.isNotEmpty)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('避开固定时段'),
                        subtitle: const Text('仅发送所选日期内的天序和时间，不含名称、订单号和备注'),
                        value: includeFixed,
                        onChanged: (v) => set(() => includeFixed = v ?? false),
                      ),
                    if (brief.isNotEmpty)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('带上共同预算和已授权的偏好'),
                        subtitle: Text(brief),
                        value: includeBrief,
                        onChanged: (v) => set(() => includeBrief = v ?? false),
                      ),
                    const Text(
                      '发送目的地、天数和偏好。分段时还会发送规划起始日、总路线及本次生成的地点。请勿填写隐私信息。',
                    ),
                  ],
                ),
              ),
            ] else ...[
              const Text('每行一笔，需包含行程内的日期和车次、航班号或酒店名。仅在本机识别，请先去掉姓名、证件号和订单号。'),
              _field(
                '订单文本',
                text,
                (v) => text = v,
                limit: 8000,
                lines: 6,
                hint:
                    '06月01日 09:30 G101 北京南→上海虹桥\n06月02日 MU5102\n06月03日 入住湖畔酒店',
              ),
            ],
          ],
        );
      },
      asyncSave: () async {
        if (!active() || running) {
          return false;
        }
        if (ai) {
          final n = int.tryParse(count.trim());
          if (destination.trim().isEmpty ||
              n == null ||
              n < 1 ||
              n > remaining) {
            update('请填写目的地，规划天数不能超过剩余 $remaining 天');
            return false;
          }
          final preference = [
            if (text.trim().isNotEmpty) text.trim(),
            if (includeBrief && brief.isNotEmpty) brief,
            if (style != '常规') '方案偏好 $style',
            if (includeTransit)
              "交通 ${trip.body['journey']['mode']}，例外日期按本次第几天计算",
            if (includeTransit)
              for (var d = day; d < day + n; d++)
                if (trip.body['journey']['daily']['$d'] != null)
                  "第 ${d - day + 1} 天 ${trip.body['journey']['daily']['$d']}",
            if (includeFixed)
              for (final e in fixed)
                if (e['day'] >= day && e['day'] < day + n && e['time'] != '')
                  "第 ${e['day'] - day + 1} 天 ${e['time']} 已固定，停留 ${e['visit']['stay'] ?? 0} 分钟",
          ].join('\n');
          if (preference.length > (compare ? 1550 : 1600)) {
            update('附带的安排过多，请缩短范围或减少偏好');
            return false;
          }
          final current = draft;
          final plan =
              current == null ||
                  current.destination != destination.trim() ||
                  current.days != n ||
                  current.preference != preference
              ? TripDraft(
                  destination.trim(),
                  n,
                  preference,
                  tripDate(trip.date(day)),
                )
              : current;
          if (plan != current) second = null;
          draft = plan;
          running = true;
          var generating = plan;
          promoted = false;
          try {
            Future<bool> generate(TripDraft candidate) => candidate.generate(
              active: active,
              progress: (message) => update(
                compare ? '${identical(candidate, plan) ? "首选" : "备选"}方案 · $message' : message,
              ),
              request: (data) async {
                if (n > 7 || includeBrief || includeTransit || includeFixed) {
                  final dio = await ref.read(api.dioProvider.future);
                  if (!active()) throw const FormatException();
                  final latest = api.readPayload<TripData>(
                    await dio.get('/api/records/${trip.id}'),
                  );
                  if (!active()) throw const FormatException();
                  if (latest['body']['revision'] != trip.body['revision']) {
                    throw StateError('旅记已更新，请关闭后刷新再规划');
                  }
                }
                return _request('plan', data, active: active);
              },
            );
            if (!await generate(plan)) return false;
            alternate = [];
            if (compare) {
              final other = second ??= TripDraft(
                plan.destination,
                n,
                '$preference\n提供一条不同的备选路线，优先考虑雨天与低交通成本。',
                plan.departure,
              );
              generating = other;
              if (!await generate(other)) return false;
              alternate = freshStops(trip, [
                for (final row in other.stops)
                  {...row, 'day': day + (row['day'] as int) - 1},
              ]);
            }
            rows = freshStops(trip, [
              for (final row in plan.stops)
                {...row, 'day': day + (row['day'] as int) - 1},
            ]);
          } catch (e) {
            final reason = e is StateError
                ? e.message
                : e is FormatException
                ? '规划结果不完整，请确认后端已更新'
                : api.errorDetail(e);
            update(
              [
                if (generating != plan) '首选方案已保留，备选方案未完成。',
                reason,
                if (generating.route.isNotEmpty)
                  '已保留总路线和 ${generating.completed} 天，保持输入不变再点生成可继续。',
                if (generating != plan) '取消勾选备选方案可直接预览首选。',
              ].join(' '),
            );
            return false;
          } finally {
            running = false;
            if (active()) repaint(() {});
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
        if (rows.isEmpty && alternate.isNotEmpty) {
          promoted = true;
          rows = alternate;
          alternate = [];
        }
        if (rows.isEmpty) {
          _warn('没有可追加的安排，请检查日期、格式或重复项');
          return false;
        }
        return true;
      },
    );
    open = false;
    if (!mounted || ok != true || ref.read(api.sessionScopeProvider) != scope) {
      return;
    }
    final selected = rows.toSet();
    final first = rows;
    var useOther = false;
    var route = (promoted ? second : draft)?.route ?? const <String>[];
    final replacements = <TripData>{};
    List<TripData> suggestions() => ai
        ? replaceableSuggestions(trip, rows.map((r) => r['day'] as int).toSet())
        : <TripData>[];
    var candidates = suggestions();
    var page = 0;
    const batch = 20;
    await showFormSheet(
      context,
      title: '确认行程',
      saveLabel: candidates.isEmpty ? '追加到旅记' : '应用所选变更',
      onSave: (_, _) {},
      builder: (set) => Column(
        children: [
          Text(
            ai
                ? 'AI 时间与价格为待核实建议，默认只追加。'
                : '跳过 $skipped 行未识别、重复或超出行程的内容。请核对日期和名称。',
          ),
          if (alternate.isNotEmpty)
            SettingsSegmented<bool>(
              segments: const [(false, '首选方案'), (true, '备选方案')],
              selected: useOther,
              onChanged: (value) => set(() {
                useOther = value;
                rows = value ? alternate : first;
                candidates = suggestions();
                page = 0;
                route = (value ? second : draft)?.route ?? [];
                selected
                  ..clear()
                  ..addAll(rows);
                replacements.clear();
              }),
            ),
          if (candidates.isNotEmpty)
            ExpansionTile(
              title: Text('同时移除旧 AI 建议 · 已选 ${replacements.length} 站'),
              subtitle: const Text('只可移除本次有新增安排的日期，已关联消费等记录会保留。'),
              children: [
                for (final row in candidates)
                  CheckboxListTile(
                    value: replacements.contains(row),
                    title: Text(
                      "第 ${row['day']} 天 ${row['time']} · ${row['name']}",
                    ),
                    onChanged: (v) => set(() {
                      if (v == true) {
                        replacements.add(row);
                      } else {
                        replacements.remove(row);
                      }
                    }),
                  ),
              ],
            ),
          if (route.isNotEmpty)
            ExpansionTile(
              title: const Text('查看整体路线'),
              children: [for (final part in route) ListTile(title: Text(part))],
            ),
          if (rows.length > batch)
            Row(
              children: [
                IconButton(
                  tooltip: '上一批地点',
                  onPressed: page == 0 ? null : () => set(() => page--),
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(
                  child: Text(
                    '第 ${page + 1}/${(rows.length + batch - 1) ~/ batch} 页 · 已选 ${selected.length} 站',
                    textAlign: TextAlign.center,
                  ),
                ),
                IconButton(
                  tooltip: '下一批地点',
                  onPressed: (page + 1) * batch >= rows.length
                      ? null
                      : () => set(() => page++),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          for (final row in rows.skip(page * batch).take(batch))
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: selected.contains(row),
              title: Text(row['name']),
              subtitle: Text(
                '${tripDate(trip.date(row['day']))}  ${row['time']}\n${ai ? '${travelMode(trip, row)} · ${_estimateLabel(row)}\n' : ''}${row['note'] ?? ""}'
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
        final days = selected.map((e) => e['day']).toSet();
        if (replacements.any((r) => !days.contains(r['day']))) {
          _warn('移除旧建议的当天必须至少选择一项新安排');
          return false;
        }
        if (selected.length + trip.entries.length - replacements.length >
            2500) {
          _warn('旅记容量不足，请减少勾选的地点');
          return false;
        }
        return _write(trip, {
          'entries': [
            ...trip.entries.where((e) => !replacements.contains(e)),
            ...rows.where(selected.contains),
          ],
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
            TextButton(
              onPressed: () async {
                final p = await Navigator.of(ctx).push<PlacePoint>(
                  MaterialPageRoute(
                    builder: (_) => PeerPlacePicker(
                      label: '行程地点',
                      saved: pinned(item)
                          ? PlacePoint(
                              (item['lat'] as num).toDouble(),
                              (item['lng'] as num).toDouble(),
                            )
                          : null,
                    ),
                  ),
                );
                if (p != null && ctx.mounted) {
                  set(() => coords = '${p.lng},${p.lat}');
                }
              },
              child: const Text('在地图上选点'),
            ),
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
                entries[id] = {...after[i], 'rank': i};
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
              style: Theme.of(
                context,
              ).textTheme.bodyLarge?.copyWith(height: 1.65),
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
