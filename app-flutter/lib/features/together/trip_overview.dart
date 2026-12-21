part of 'trip_page.dart';

extension _TripOverview on _TripPageState {
  String _paymentLabel(Trip t, TripData e) {
    final linked = t.entries.where((p) => p['uid'] == e['target']).firstOrNull;
    return [
      e['category'] ?? '其他',
      if ((e['payer'] ?? '') != '') e['payer'],
      if (linked != null)
        "${linked['name']}${e['transit'] == true ? '交通' : ''} · ${e['settled'] == false ? '分期' : '结清'}",
      if ((e['refund'] ?? 0) > 0) "已退 ¥${tripMoney(e['refund'])}",
    ].join(' · ');
  }

  Widget _costPanel(Trip t) {
    final totals = JourneyTotals(t);
    String breakdown(Map<Object, int> values) => values.entries
        .map((e) => '${e.key} ¥${tripMoney(e.value)}')
        .join('   ');
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '已估 ¥${tripMoney(totals.estimated)} · 预计总计 ¥${tripMoney(totals.forecast)}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text('实付净额加未结清差额 · ${totals.unknown} 项待估，不计入总计'),
            if (t.budget > 0 && totals.forecast > t.budget)
              Text(
                '预计超预算 ¥${tripMoney(totals.forecast - t.budget)}',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (totals.byDay.isNotEmpty)
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('按日期、分类和付款人查看'),
                children: [
                  Text(
                    breakdown({
                      for (final d in totals.byDay.keys.toList()..sort())
                        '第 $d 天': totals.byDay[d]!,
                    }),
                  ),
                  Text(breakdown(totals.byCategory)),
                  Text(breakdown(totals.byPayer)),
                ],
              ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('修改预计费用'),
              children: [
                for (final (i, e) in t.entries.indexed)
                  if (e['type'] == 'stop')
                    ListTile(
                      title: Text("第 ${e['day']} 天 · ${e['name']}"),
                      subtitle: Text(_estimateLabel(e)),
                      trailing: const Icon(Icons.edit_outlined),
                      onTap: () => _visit(t, i),
                    ),
                if (t.ofType('stop').isEmpty)
                  const Text('在行程里添加地点后可分别估算交通和地点费用。'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _estimateLabel(TripData e) {
    String fmt(int? n) => n == null
        ? '待估'
        : n == 0
        ? '免费'
        : '¥${tripMoney(n)}';
    return '地点 ${fmt(estimateFor(e, false))} · 交通 ${fmt(estimateFor(e, true))}';
  }

  Widget _stopPanel(Trip t, int i) {
    final e = t.entries[i], v = e['visit'], l = e['leg'];
    final stay = v?['stay'] ?? 0;
    final start = clockMinutes(e['time']);
    final nights = v?['nights'] as int? ?? 0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [
              v?['kind'] ?? '地点',
              if (v?['source'] == 'AI') 'AI 建议',
              if (v?['locked'] == true) '已锁定',
              '交通 ${travelMode(t, e)}',
              if ((l?['minutes'] ?? 0) > 0) "${l['minutes']} 分钟",
              if ((l?['buffer'] ?? 0) > 0) "预留 ${l['buffer']} 分钟",
              if (stay > 0) '停留 $stay 分钟',
              if (start != null && stay > 0)
                '预计离开 ${clockText((start + (stay as int)) % 1440)}',
            ].join(' · '),
          ),
          Text(_estimateLabel(e)),
          if (v != null)
            Text(
              [
                if (v['booking'] != null && v['booking'] != '无') v['booking'],
                if ((v['code'] ?? '') != '') v['code'],
                if (nights > 0)
                  "$nights 晚 · ${tripDate(t.date(e['day'] + nights))} 退房",
                if ((v['deadline'] ?? '') != '') "取消截止 ${v['deadline']}",
                if ((v['alternative'] ?? '') != '') "备选 ${v['alternative']}",
              ].join(' · '),
            ),
          Wrap(
            children: [
              TextButton(
                onPressed: () => _visit(t, i),
                child: const Text('交通与预估'),
              ),
              TextButton(
                onPressed: () => _editEntry(t, e['day'], null, e),
                child: const Text('记实付'),
              ),
              TextButton(
                onPressed: () => _diary(t, i),
                child: const Text('记回忆'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _dayPanel(Trip t, int day) {
    final j = t.body['journey'];
    final alerts = scheduleAlerts(t, day);
    final stops = t.indices('stop', day);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          children: [
            TextButton.icon(
              icon: const Icon(Icons.directions_outlined),
              onPressed: () => _transport(t, day),
              label: const Text('出发与交通'),
            ),
            if (stops.length > 1)
              TextButton.icon(
                icon: const Icon(Icons.reorder),
                onPressed: () => _sortStops(t, day),
                label: const Text('调整顺序'),
              ),
            TextButton(
              onPressed: () => _importStops(t, day, true),
              child: const Text('AI 规划'),
            ),
          ],
        ),
        if (j != null)
          Text(
            [
              if (j['origin'] != '') "从 ${j['origin']} 出发",
              if (j['returning'] != '') "返回 ${j['returning']}",
              "当日交通 ${travelMode(t, {'day': day})}",
            ].join(' · '),
          ),
        for (final a in alerts.entries)
          Text(
            "${t.entries[a.key]['name']} · ${a.value}",
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        if (alerts.isNotEmpty)
          TextButton(
            onPressed: () => _reschedule(t, day),
            child: const Text('预览顺延安排'),
          ),
      ],
    );
  }

  Future<void> _reschedule(Trip t, int day) async {
    final scope = ref.read(api.sessionScopeProvider);
    final entries = t.entries.toList();
    final changes = <String>[];
    int? end;
    for (final i in t.indices('stop', day)) {
      final e = entries[i];
      var start = clockMinutes(e['time']);
      final min =
          (end ?? 0) +
          (e['leg']?['minutes'] as int? ?? 0) +
          (e['leg']?['buffer'] as int? ?? 0);
      if (end != null &&
          (start == null || start < min) &&
          min < 1440 &&
          e['done'] != true &&
          e['visit']?['locked'] != true &&
          e['visit']?['booking'] != '已订') {
        changes.add("${e['name']}  ${e['time']} → ${clockText(min)}");
        start = min;
        entries[i] = {...e, 'time': clockText(min)};
      }
      if (start != null) end = start + (e['visit']?['stay'] as int? ?? 0);
    }
    if (changes.isEmpty) {
      _warn('无法自动顺延，请手动调整固定或跨天安排');
      return;
    }
    await showFormSheet(
      context,
      title: '顺延预览',
      saveLabel: '确认调整',
      onSave: (_, _) {},
      builder: (_) => Text([...changes, '保留固定安排，保存后请复核剩余冲突。'].join('\n')),
      asyncSave: () => _write(t, {'entries': entries}, session: scope),
    );
  }

  Widget _preparation(Trip t) {
    final reminders = journeyReminders(t, DateTime.now());
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(),
        Text('出行提醒', style: Theme.of(context).textTheme.titleMedium),
        if (reminders.isEmpty) const Text('暂无待处理提醒'),
        for (final r in reminders) Text(r),
        OutlinedButton.icon(
          onPressed: () => _weather(t),
          icon: const Icon(Icons.cloud_outlined),
          label: const Text('查询近期天气'),
        ),
      ],
    );
  }

  Future<void> _weather(Trip t) async {
    var city = t.title;
    var days = <String>[];
    await showFormSheet(
      context,
      title: '近期预报',
      saveLabel: '完成',
      onSave: (close, _) => close(),
      builder: (set) => Builder(
        builder: (ctx) => Column(
          children: [
            _field('城市或区县', city, (s) => city = s, limit: 80),
            const Text('查询时仅向高德发送地名与所选地区编码。'),
            TextButton(
              onPressed: () async {
                try {
                  final data = await _request('places', {
                    'keyword': city.trim(),
                  });
                  if (!ctx.mounted) return;
                  final choices = <String, String>{
                    for (final p in data['places'])
                      if (RegExp(r'^\d{6}$').hasMatch(p['adcode'] ?? ''))
                        p['adcode']: p['address'],
                  };
                  if (choices.isEmpty) {
                    _warn('未找到地区，请填写更具体的地标');
                    return;
                  }
                  final id = await showSelectionSheet<String>(
                    context: ctx,
                    title: '选择预报地区',
                    selected: '',
                    options: [
                      for (final e in choices.entries)
                        SelectionOption(value: e.key, label: e.value),
                    ],
                  );
                  if (id == null || !ctx.mounted) return;
                  final forecast = await _request('weather', {'city': id});
                  if (ctx.mounted) {
                    set(
                      () => days = [
                        forecast['city'],
                        for (final d in forecast['days'])
                          "${d['date']}  ${d['dayweather']} / ${d['nightweather']}  ${d['nighttemp']}–${d['daytemp']}℃",
                      ],
                    );
                  }
                } catch (e) {
                  if (ctx.mounted) _warn(api.errorDetail(e));
                }
              },
              child: const Text('搜索并选择地区'),
            ),
            for (final d in days) Text(d),
          ],
        ),
      ),
    );
  }

  Future<void> _exportFile(Trip t, bool calendar) async {
    final data = calendar
        ? tripCalendar(t, DateTime.now())
        : offlineItinerary(t);
    if (data.isEmpty) {
      _warn('没有可提醒的定时行程或取消截止时间');
      return;
    }
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: '保存旅行文件',
        fileName: "trip-${tripDate(t.start)}.${calendar ? 'ics' : 'html'}",
        bytes: utf8.encode(data),
      );
      if (path != null && mounted) {
        ref
            .read(chatToastProvider.notifier)
            .show(
              calendar ? '已导出，请在日历中导入并核对提醒' : '已导出，可离线打开并打印',
              tone: ChatToastTone.success,
            );
      }
    } catch (_) {
      _warn('未能保存文件，请检查可用空间和目标目录');
    }
  }

  Widget _memoryPanel(Trip t, int day) {
    final rows = t.indices('stop', day);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          children: [
            TextButton(
              onPressed: () => _memories(t, true),
              child: const Text('旅行相册'),
            ),
            TextButton(
              onPressed: () => _memories(t, false),
              child: const Text('查看报告'),
            ),
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: tripReport(t)));
                if (mounted) {
                  ref
                      .read(chatToastProvider.notifier)
                      .show('已复制报告，含花费和到访地点', tone: ChatToastTone.success);
                }
              },
              child: const Text('复制含花费报告'),
            ),
          ],
        ),
        if (!kIsWeb &&
            [
              TargetPlatform.android,
              TargetPlatform.iOS,
            ].contains(defaultTargetPlatform)) ...[
          OutlinedButton(
            onPressed: () => _exportFile(t, false),
            child: const Text('保存可打印的离线行程'),
          ),
          OutlinedButton(
            onPressed: () => _exportFile(t, true),
            child: const Text('导出日历提醒'),
          ),
          const Text('文件含地点名称和时间，请妥善保管。日历按设备本地时间提前 30 分钟提醒，变更后需重新导入。'),
        ],
        if (rows.isEmpty) const Text('当天没有行程'),
        for (final i in rows)
          ListTile(
            title: Text(t.entries[i]['name']),
            subtitle: Text(
              [
                t.entries[i]['done'] == true ? '已到访' : '未打卡',
                if ((t.entries[i]['arrived'] ?? '') != '')
                  "到达 ${t.entries[i]['arrived']}",
                if ((t.entries[i]['left'] ?? '') != '')
                  "离开 ${t.entries[i]['left']}",
                t.entries[i]['diary'] ?? '',
              ].join('  '),
            ),
            onTap: () => _diary(t, i),
            trailing: const Icon(Icons.edit_note),
          ),
      ],
    );
  }
}
