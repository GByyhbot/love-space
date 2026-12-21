part of 'trip_page.dart';

extension _TripPair on _TripPageState {
  Future<DateTime?> _pickTravelDate(DateTime initial, {DateTime? first}) =>
      showDirectDatePicker(
        context: context,
        initialDate: initial,
        firstDate: first ?? DateTime(2000),
        lastDate: DateTime(2100, 12, 31),
      );

  String _overlapText(Trip trip) {
    final plans = travelPlans(trip);
    if (plans.isEmpty) return '填写各自的空闲日期，找出共同时间';
    if (plans.length == 1) return '已有一人填写，等待另一人';
    final range = commonWindow(plans);
    if (range == null) return '可出行时间暂时没有交集';
    return '共同空闲 ${tripDate(range.$1)} 至 ${tripDate(range.$2)}'
        ' · ${calendarDays(range.$1, range.$2)} 天';
  }

  Widget _pairCard(Trip trip) {
    final count = (trip.body['confirmed'] as List? ?? []).length;
    return Card(
      margin: const EdgeInsets.only(top: 10),
      child: ListTile(
        leading: const Icon(Icons.people_alt_outlined),
        title: Text(count == 2 ? '双方已确认行程' : '双人规划 · $count/2 已确认'),
        subtitle: Text(_overlapText(trip)),
        trailing: const Icon(Icons.chevron_right),
        onTap: _busy ? null : () => _pairSheet(trip),
      ),
    );
  }

  Future<void> _pairSheet(Trip trip) async {
    final scope = ref.read(api.sessionScopeProvider);
    final String id;
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (!mounted || scope != ref.read(api.sessionScopeProvider)) return;
      final me = api.readPayload<TripData>(await dio.get('/api/me'));
      id = me['user']['id'] as String;
    } catch (e) {
      _warn(api.errorDetail(e));
      return;
    }
    if (!mounted || scope != ref.read(api.sessionScopeProvider)) return;
    final plans = trip.body['plans'] as Map? ?? {};
    final mine = plans[id] as TripData?;
    final other =
        plans.entries.where((e) => e.key != id).firstOrNull?.value as TripData?;
    final confirmed = trip.body['confirmed'] as List? ?? [];
    final signed = confirmed.contains(id);
    var first = mine == null ? trip.start : DateTime.parse(mine['start']);
    var last = mine == null
        ? trip.date(trip.days)
        : DateTime.parse(mine['end']);
    var pace = mine?['pace'] as String? ?? '适中';
    var likes = mine?['likes'] as String? ?? '';
    var places = mine?['places'] as String? ?? '';
    var avoid = mine?['avoid'] as String? ?? '';
    var share = mine?['share_ai'] == true;
    var open = true;
    TripData input() => {
      'start': tripDate(first),
      'end': tripDate(last),
      'pace': pace,
      'likes': likes.trim(),
      'places': places.trim(),
      'avoid': avoid.trim(),
      'share_ai': share,
    };
    final initial = input();
    bool edited() => initial.entries.any((e) => input()[e.key] != e.value);
    final choice = await showFormSheet(
      context,
      title: '双人规划',
      saveLabel: '保存我的偏好',
      onSave: (_, _) {},
      builder: (set) {
        final overlap = commonWindow([input(), if (other != null) other]);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('我的可出行时间', style: Theme.of(context).textTheme.titleMedium),
            OutlinedButton(
              onPressed: () async {
                final pick = await _pickTravelDate(first);
                if (pick != null && open && mounted) {
                  set(() {
                    first = pick;
                    if (last.isBefore(first)) last = first;
                  });
                }
              },
              child: Text('最早出发  ${tripDate(first)}'),
            ),
            OutlinedButton(
              onPressed: () async {
                final pick = await _pickTravelDate(last, first: first);
                if (pick != null && open && mounted) set(() => last = pick);
              },
              child: Text('最晚返程  ${tripDate(last)}'),
            ),
            if (other != null) ...[
              Text('TA 的时间  ${other['start']} 至 ${other['end']}'),
              Text(planSummary(other)),
              const SizedBox(height: 8),
              Text(
                overlap == null
                    ? '暂时没有共同时间，请协商后调整'
                    : '共同空闲  ${tripDate(overlap.$1)} 至 ${tripDate(overlap.$2)}'
                          '（${calendarDays(overlap.$1, overlap.$2)} 天）',
              ),
            ] else
              const Text('等 TA 填写后，会自动计算共同空闲时间。'),
            const Divider(),
            const Text('我的旅行节奏'),
            Wrap(
              spacing: 8,
              children: [
                for (final option in ['轻松', '适中', '紧凑'])
                  ChoiceChip(
                    label: Text(option),
                    selected: pace == option,
                    onSelected: (_) => set(() => pace = option),
                  ),
              ],
            ),
            _field(
              '旅行偏好',
              likes,
              (v) => likes = v,
              limit: 160,
              hint: '例如，徒步、看海',
            ),
            _field('想去的地方', places, (v) => places = v, limit: 160),
            _field('想避开的项目', avoid, (v) => avoid = v, limit: 160),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('允许 AI 使用我的偏好'),
              subtitle: const Text('双方可见。开启后任一方生成时会发送上述节奏和偏好，不发送你的空闲日期。'),
              value: share,
              onChanged: (v) => set(() => share = v),
            ),
            const Divider(),
            Text('当前行程  ${trip.range}'),
            Text(
              '共同预算  ${trip.budget == 0 ? "待商议" : "¥${tripMoney(trip.budget)}"}',
            ),
            Text(
              'TA ${confirmed.any((uid) => uid != id) ? "已确认" : "尚未确认"} · 时间、路线、预算或偏好变化后需重新确认',
            ),
            Builder(
              builder: (buttonContext) => OutlinedButton.icon(
                icon: Icon(signed ? Icons.undo : Icons.check_circle_outline),
                label: Text(signed ? '撤回我的确认' : '确认当前行程'),
                onPressed: () async {
                  if (edited()) {
                    _warn('请先保存我的偏好，再确认行程');
                    return;
                  }
                  final ok = await _write(trip, {
                    'confirm': !signed,
                    'revision': trip.body['revision'],
                  }, session: scope);
                  if (ok &&
                      buttonContext.mounted &&
                      ModalRoute.of(buttonContext)?.isCurrent == true) {
                    Navigator.pop(buttonContext, false);
                  }
                },
              ),
            ),
          ],
        );
      },
      asyncSave: () =>
          _write(trip, {'my_plan': input(), 'base_plan': mine}, session: scope),
    );
    open = false;
    if (choice == true && mounted) {
      ref.read(chatToastProvider.notifier).show('已保存，可在编辑旅记中采用共同日期');
    }
  }
}
