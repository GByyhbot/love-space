part of 'trip_page.dart';

String _moneyField(dynamic n) => n == null ? '' : tripMoney(n);
String _numberField(dynamic n) => n == null || n == 0 ? '' : '$n';
int? _minutes(String value, int max) {
  if (value.trim().isEmpty) return 0;
  final n = int.tryParse(value.trim());
  return n != null && n >= 0 && n <= max ? n : null;
}

extension _JourneyEditors on _TripPageState {
  Widget _choice(
    String title,
    String selected,
    List<String> options,
    ValueChanged<String> change,
  ) => OutlinedButton(
    onPressed: () async {
      final result = await showSelectionSheet<String>(
        context: context,
        title: title,
        selected: selected,
        options: [
          for (final option in options)
            SelectionOption(value: option, label: option),
        ],
      );
      if (mounted && result != null) change(result);
    },
    child: Text('$title · $selected'),
  );

  Future<void> _transport(Trip t, int day) async {
    final scope = ref.read(api.sessionScopeProvider);
    final journey = t.body['journey'] as TripData? ?? {};
    final daily = Map<String, dynamic>.from(journey['daily'] ?? {});
    var mode = journey['mode'] as String? ?? '默认',
        today = daily['$day'] as String? ?? '默认';
    var start = journey['origin'] as String? ?? '',
        end = journey['returning'] as String? ?? '';
    var fuel = _moneyField(journey['fuel']),
        price = _moneyField(journey['price']);
    await showFormSheet(
      context,
      title: '出发与交通',
      saveLabel: '保存',
      onSave: (_, _) {},
      builder: (set) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field('出发地', start, (v) => start = v, limit: 80),
          _field('返程目的地', end, (v) => end = v, limit: 80),
          _choice('全程交通', mode, travelModes, (v) => set(() => mode = v)),
          _choice('第 $day 天', today, travelModes, (v) => set(() => today = v)),
          const Text('单段优先，其次当天，最后全程。未设置时显示待定。出发地和返程地如需导航，请作为首末站添加。'),
          _field('自驾百公里耗油（升）', fuel, (v) => fuel = v, numeric: true),
          _field('每升油价（元）', price, (v) => price = v, numeric: true),
        ],
      ),
      asyncSave: () async {
        final use = tripCents(fuel), unit = tripCents(price);
        if (use == null || use > 10000 || unit == null) {
          _warn('检查油耗与油价，百公里油耗不超过 100 升');
          return false;
        }
        if (today == '默认') {
          daily.remove('$day');
        } else {
          daily['$day'] = today;
        }
        return _write(t, {
          'journey': {
            ...journey,
            'mode': mode,
            'daily': daily,
            'origin': start.trim(),
            'returning': end.trim(),
            'fuel': use,
            'price': unit,
          },
        }, session: scope);
      },
    );
  }

  Future<void> _visit(Trip t, int i, {int? roadMinutes, int? roadKm}) async {
    final scope = ref.read(api.sessionScopeProvider);
    final e = t.entries[i],
        v = e['visit'] as TripData? ?? {},
        l = e['leg'] as TripData? ?? {};
    var mode = l['mode'] as String? ?? '默认',
        kind = v['kind'] as String? ?? '地点';
    var stay = _numberField(v['stay']),
        minutes = _numberField(roadMinutes ?? l['minutes']),
        buffer = _numberField(l['buffer']);
    var km = _numberField(roadKm ?? l['km']);
    var estimate = _moneyField(v['estimate']),
        fare = _moneyField(l['estimate']);
    var per = v['per_person'] == true, locked = v['locked'] == true;
    var status = v['booking'] as String? ?? '无',
        code = v['code'] as String? ?? '',
        deadline = v['deadline'] as String? ?? '',
        nights = _numberField(v['nights']);
    var alternative = v['alternative'] as String? ?? '';
    await showFormSheet(
      context,
      title: e['name'],
      saveLabel: '保存规划',
      onSave: (_, _) {},
      builder: (set) {
        final gas = fuelCost(t, int.tryParse(km) ?? 0);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _choice('地点类型', kind, travelKinds, (s) => set(() => kind = s)),
            _field('停留分钟', stay, (s) => stay = s, numeric: true),
            _field(
              '地点预计费用（元，留空未知，0 免费）',
              estimate,
              (s) => estimate = s,
              numeric: true,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('按每人报价 × 2'),
              value: per,
              onChanged: (b) => set(() => per = b),
            ),
            const Divider(),
            Text('到达本站 · 当前${travelMode(t, e)}'),
            _choice('本段交通', mode, travelModes, (s) => set(() => mode = s)),
            _field('路上分钟', minutes, (s) => minutes = s, numeric: true),
            _field('换乘或候车预留分钟', buffer, (s) => buffer = s, numeric: true),
            _field('路程（整数公里）', km, (s) => set(() => km = s), numeric: true),
            if (gas != null)
              TextButton(
                onPressed: () => set(() => fare = tripMoney(gas)),
                child: Text('用估算油费 ¥${tripMoney(gas)} 填入交通费'),
              ),
            KeyedSubtree(
              key: ValueKey(
                gas == null
                    ? 'fare'
                    : fare == tripMoney(gas)
                    ? 'fuel'
                    : 'manual',
              ),
              child: _field(
                '本段预计交通费（双人合计，元）',
                fare,
                (s) => fare = s,
                numeric: true,
              ),
            ),
            const Divider(),
            _choice('预订', status, [
              '无',
              '待订',
              '已订',
              '已取消',
            ], (s) => set(() => status = s)),
            if (kind == '住宿')
              _field('住宿晚数', nights, (s) => nights = s, numeric: true),
            _field('车次、航班或预约场次', code, (s) => code = s, limit: 40),
            _field(
              '取消截止（当地时间）',
              deadline,
              (s) => deadline = s,
              limit: 16,
              hint: '2027-05-01 18:00',
            ),
            _field('下雨或闭馆备选', alternative, (s) => alternative = s, limit: 120),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('锁定顺序'),
              subtitle: const Text('已订、已到访和锁定地点不会被自动调整'),
              value: locked,
              onChanged: (b) => set(() => locked = b),
            ),
          ],
        );
      },
      asyncSave: () async {
        final cost = tripCents(estimate), travel = tripCents(fare);
        final duration = _minutes(stay, 1440),
            road = _minutes(minutes, 10080),
            extra = _minutes(buffer, 1440),
            distance = _minutes(km, 50000);
        final count = kind == '住宿'
            ? _minutes(nights, t.days - (e['day'] as int))
            : 0;
        if (cost == null ||
            travel == null ||
            duration == null ||
            road == null ||
            extra == null ||
            count == null ||
            distance == null) {
          _warn('请检查费用、整数分钟、里程及退房日，退房不能晚于返程');
          return false;
        }
        final entries = t.entries.toList();
        entries[i] = {
          ...e,
          'visit': {
            ...v,
            if (v['source'] == 'AI') 'source': '手动',
            'kind': kind,
            'stay': duration,
            'estimate': estimate.trim().isEmpty ? null : cost,
            'per_person': per,
            'locked': locked,
            'booking': status,
            'nights': count,
            'code': code.trim(),
            'deadline': deadline.trim(),
            'alternative': alternative.trim(),
          },
          'leg': {
            'mode': mode,
            'minutes': road,
            'buffer': extra,
            'km': distance,
            'estimate': fare.trim().isEmpty ? null : travel,
          },
        };
        return _write(t, {'entries': entries}, session: scope);
      },
    );
  }

  Future<void> _diary(Trip t, int i) async {
    final scope = ref.read(api.sessionScopeProvider);
    final e = t.entries[i];
    var start = e['arrived'] as String? ?? '',
        end = e['left'] as String? ?? '',
        text = e['diary'] as String? ?? '';
    await showFormSheet(
      context,
      title: e['name'],
      saveLabel: '保存回忆',
      onSave: (_, _) {},
      builder: (_) => Column(
        children: [
          _field('实际到达', start, (s) => start = s, hint: '09:00', limit: 5),
          _field('实际离开', end, (s) => end = s, hint: '11:00', limit: 5),
          _field('旅行日记', text, (s) => text = s, limit: 1000, lines: 5),
        ],
      ),
      asyncSave: () async {
        if ([start, end].any((s) => s.isNotEmpty && clockMinutes(s) == null)) {
          _warn('时间请按 09:00 填写');
          return false;
        }
        final entries = t.entries.toList();
        entries[i] = {
          ...e,
          'arrived': start,
          'left': end,
          'diary': text.trim(),
        };
        return _write(t, {'entries': entries}, session: scope);
      },
    );
  }

  Future<void> _sortStops(Trip t, int day) async {
    final scope = ref.read(api.sessionScopeProvider);
    final ids = t.indices('stop', day);
    bool fixed(int i) {
      final p = t.entries[i];
      return p['visit']?['locked'] == true ||
          p['visit']?['booking'] == '已订' ||
          p['done'] == true;
    }

    await showFormSheet(
      context,
      title: '拖动调整顺序',
      saveLabel: '应用顺序',
      onSave: (_, _) {},
      builder: (set) => Column(
        children: [
          const Text('交通和旅费跟随到达站。调整后请核对时间、路程和费用。已订、已到访和锁定站固定在原位。'),
          SizedBox(
            height: 300,
            child: ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: ids.length,
              itemBuilder: (_, idx) => ListTile(
                key: ValueKey(ids[idx]),
                title: Text(t.entries[ids[idx]]['name']),
                trailing: fixed(ids[idx])
                    ? const Icon(Icons.lock_outline)
                    : ReorderableDragStartListener(
                        index: idx,
                        child: const Icon(Icons.drag_handle),
                      ),
              ),
              onReorderItem: (a, b) {
                if (ids
                    .sublist(a < b ? a : b, (a > b ? a : b) + 1)
                    .any(fixed)) {
                  _warn('请勿跨越固定站');
                  return;
                }
                set(() => ids.insert(b, ids.removeAt(a)));
              },
            ),
          ),
        ],
      ),
      asyncSave: () async {
        final entries = t.entries.toList();
        for (final (rank, i) in ids.indexed) {
          entries[i] = {...entries[i], 'rank': rank};
        }
        return _write(t, {'entries': entries}, session: scope);
      },
    );
  }
}
