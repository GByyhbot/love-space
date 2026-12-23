import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform;
import '../../core/together/trip_export.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart' show Options;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_media.dart';
import '../../core/together/trip.dart';
import '../../core/together/journey.dart';
import '../../core/peer/peer_track_data.dart';
import '../settings/peer_place_picker.dart';
import 'amap_track_map.dart' show trackPresentation;
import '../../core/together/trip_tools.dart';
import '../../core/together/trip_planning.dart';
import '../../core/ui/direct_date_picker.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/glass_dialog.dart';
import '../../core/ui/hold_to_confirm.dart';
import '../../core/ui/selection_sheet.dart';
import '../chat/chat_toast.dart';
import '../settings/settings_widgets.dart';
import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import 'trip_map.dart';

part 'trip_actions.dart';
part 'trip_pair.dart';
part 'trip_editors.dart';
part 'trip_overview.dart';
part 'trip_routes.dart';

const _sections = [
  ('stop', '行程'),
  ('map', '地图'),
  ('cost', '花费'),
  ('pack', '行李'),
  ('memory', '回忆'),
];

class TripPage extends ConsumerStatefulWidget {
  const TripPage({super.key, this.id});
  final String? id;
  @override
  ConsumerState<TripPage> createState() => _TripPageState();
}

class _TripPageState extends ConsumerState<TripPage> {
  int _day = 1;
  String _section = 'stop';
  bool _busy = false;

  void _warn(String text) {
    if (mounted) {
      ref
          .read(chatToastProvider.notifier)
          .show(text, tone: ChatToastTone.error);
    }
  }

  Future<bool> _write(
    Trip? trip,
    TripData? changes, {
    String? clientId,
    Object? session,
  }) async {
    if (!mounted || _busy) return false;
    if (trip?.offline == true) {
      _warn('请联网刷新后再保存，避免覆盖双方更新');
      return false;
    }
    final scope = ref.read(api.sessionScopeProvider);
    if (session != null && scope != session) return false;
    setState(() => _busy = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (!mounted || scope != ref.read(api.sessionScopeProvider)) return false;
      final payload = {
        'kind': 'trip',
        'body':
            changes != null &&
                (changes.containsKey('my_plan') ||
                    changes.containsKey('confirm'))
            ? changes
            : {...?trip?.body, ...?changes},
      };
      final deleting = trip != null && changes == null;
      final revision = trip?.body['revision'];
      if (deleting && (revision is! int || revision < 1)) {
        _warn('缺少旅记版本，请刷新后再删除');
        return false;
      }
      final result = trip == null
          ? await dio.post('/api/records', data: {...payload, 'client_id': clientId})
          : deleting
          ? await dio.delete('/api/trips/${trip.id}/revisions/$revision')
          : await dio.put('/api/records/${trip.id}', data: payload);
      if (!mounted || scope != ref.read(api.sessionScopeProvider)) return false;
      if (result.statusCode == 409) {
        ref.invalidate(tripsProvider);
      }
      final receipt = api.readPayload<Map>(result);
      final saved = receipt['body'];
      final version = saved is Map ? saved['revision'] : null;
      final id = receipt['id'];
      final confirmed = deleting
          ? receipt['ok'] == true
          : receipt['kind'] == 'trip' &&
              receipt['deleted'] == null &&
              id is String && id.isNotEmpty &&
              version is int && version > 0 &&
              (trip == null
                  ? clientId != null && receipt['client_id'] == clientId
                  : id == trip.id && (revision is! int || version > revision));
      if (!confirmed || result.extra['offline'] == true) {
        ref.invalidate(tripsProvider);
        _warn('未收到有效旅记回执，请刷新核对后再操作');
        return false;
      }
      ref.invalidate(tripsProvider);
      return true;
    } catch (e) {
      if (mounted && scope == ref.read(api.sessionScopeProvider)) {
        _warn(api.errorDetail(e));
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editTrip([Trip? trip]) async {
    final scope = ref.read(api.sessionScopeProvider);
    final key = const Uuid().v4();
    var name = trip?.title ?? '';
    var date = trip?.start ?? DateTime.now();
    var end =
        trip?.date(trip.days) ?? DateTime(date.year, date.month, date.day + 2);
    final overlap = trip == null ? null : commonWindow(travelPlans(trip));
    var open = true;
    var money = trip == null || trip.budget == 0 ? '' : tripMoney(trip.budget);
    var pack = true;
    await showFormSheet(
      context,
      title: trip == null ? '新建旅记' : '编辑旅记',
      saveLabel: '保存',
      onSave: (_, _) {},
      builder: (set) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field('目的地或旅记名', name, (v) => name = v, limit: 60, hint: '例如，青海湖环线'),
          OutlinedButton.icon(
            icon: const Icon(Icons.calendar_month_rounded),
            label: Text('出发  ${tripDate(date)}'),
            onPressed: () async {
              final pick = await _pickTravelDate(date);
              if (pick != null && mounted && open) {
                set(() {
                  final duration = calendarDays(date, end);
                  date = pick;
                  end = DateTime(
                    date.year,
                    date.month,
                    date.day + duration - 1,
                  );
                  if (end.year > 2100) end = DateTime(2100, 12, 31);
                });
              }
            },
          ),
          OutlinedButton.icon(
            icon: const Icon(Icons.event_available_outlined),
            label: Text('返程  ${tripDate(end)}'),
            onPressed: () async {
              final pick = await _pickTravelDate(end, first: date);
              if (pick != null && mounted && open) set(() => end = pick);
            },
          ),
          Text('共 ${calendarDays(date, end)} 天，含出发和返程当天'),
          if (trip != null) Text(_overlapText(trip)),
          if (overlap != null)
            TextButton(
              onPressed: () => set(() {
                date = overlap.$1;
                end = overlap.$2;
              }),
              child: const Text('采用双方共同日期'),
            ),
          if (trip != null && date != trip.start)
            const Text('更改出发日会按原来的第几天整体移动已有安排和花费。'),
          _field('预算（元，可不填）', money, (v) => money = v, numeric: true),
          if (trip == null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: pack,
              title: const Text('加入常用行李清单'),
              onChanged: (v) => set(() => pack = v ?? false),
            ),
          const Text('你和 TA 都能查看和编辑这趟旅记。'),
        ],
      ),
      asyncSave: () async {
        final count = calendarDays(date, end);
        final budget = tripCents(money);
        if (name.trim().isEmpty || count < 1 || count > 366 || budget == null) {
          _warn('请检查旅记名和预算，单趟行程最长 366 天');
          return false;
        }
        if (trip != null && trip.entries.any((e) => e['day'] > count)) {
          _warn('请先移动或删除超出日期的安排和花费');
          return false;
        }
        return _write(
          trip,
          {
            'title': name.trim(),
            'date': tripDate(date),
            'days': count,
            'budget': budget,
            if (trip?.body['journey'] != null)
              'journey': {
                ...trip!.body['journey'] as TripData,
                'daily': {
                  for (final pair
                      in (trip.body['journey']['daily'] as Map).entries)
                    if (int.parse(pair.key) <= count) pair.key: pair.value,
                },
              },
            if (trip == null && pack)
              'entries': [
                for (final label in [
                  '身份证件',
                  '充电器和充电宝',
                  '换洗衣物',
                  '洗漱用品',
                  '雨具',
                  '常用药品',
                ])
                  {'type': 'pack', 'name': label},
              ],
          },
          clientId: key,
          session: scope,
        );
      },
    );
    open = false;
  }

  Future<void> _editEntry(
    Trip trip,
    int day, [
    int? index,
    TripData? linked,
  ]) async {
    final scope = ref.read(api.sessionScopeProvider);
    final old = index == null ? null : trip.entries[index];
    final type = linked != null ? 'cost' : old?['type'] as String? ?? _section;
    var target = old?['target'] as String? ?? linked?['uid'] as String?;
    var transit = old?['transit'] == true,
        settled = old?['settled'] != false,
        task = old?['task'] == true;
    var category = old?['category'] as String? ?? '其他';
    var payer = old?['payer'] as String? ?? '';
    var refund = _numberField(old?['refund']) == ''
        ? ''
        : tripMoney(old!['refund']);
    final stop = type == 'stop', cost = type == 'cost';
    final label = stop
        ? '地点'
        : cost
        ? '花费'
        : '行李';
    var name = old?['name'] as String? ?? linked?['name'] as String? ?? '';
    var note = old?['note'] as String? ?? '';
    var time = old?['time'] as String? ?? '';
    var amount = cost && old != null ? tripMoney(old['cents']) : '';
    var photo = old?[cost ? 'receipt' : 'photo'] as String? ?? '';
    var selectedDay = old?['day'] as int? ?? (type == 'pack' ? 1 : day);
    XFile? file;
    final ok = await showFormSheet(
      context,
      title: '${old == null ? '添加' : '编辑'}$label',
      saveLabel: '保存',
      onSave: (_, _) {},
      builder: (set) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (type != 'pack')
            OutlinedButton(
              onPressed: () async {
                final picked = await showSelectionSheet<int>(
                  context: context,
                  title: '选择日期',
                  selected: selectedDay,
                  options: [
                    for (var i = 1; i <= trip.days; i++)
                      SelectionOption(
                        value: i,
                        label: '第 $i 天  ·  ${tripDate(trip.date(i))}',
                      ),
                  ],
                );
                if (picked != null && mounted) set(() => selectedDay = picked);
              },
              child: Text(
                '第 $selectedDay 天  ·  ${tripDate(trip.date(selectedDay))}',
              ),
            ),
          _field(
            stop
                ? '地点或行程安排'
                : cost
                ? '花费项目'
                : '行李名称',
            name,
            (v) => name = v,
            limit: 80,
            hint: stop ? '景点、餐厅、住宿或车次' : null,
          ),
          if (stop)
            _field('时间（可不填）', time, (v) => time = v, limit: 5, hint: '09:30'),
          if (type == 'pack')
            SwitchListTile(
              title: const Text('出行待办'),
              value: task,
              onChanged: (b) => set(() => task = b),
            ),
          if (cost) ...[
            _field('实际支付（元）', amount, (v) => amount = v, numeric: true),
            _field('已退款（元）', refund, (v) => refund = v, numeric: true),
            _field('付款人（昵称或共同）', payer, (v) => payer = v, limit: 60),
            _choice('分类', category, categories, (v) => set(() => category = v)),
            OutlinedButton(
              onPressed: () async {
                final id = await showSelectionSheet<String>(
                  context: context,
                  title: '关联行程',
                  selected: target ?? '',
                  options: [
                    const SelectionOption(value: '', label: '独立支出'),
                    for (final row in trip.ofType('stop'))
                      SelectionOption(
                        value: row['uid'],
                        label:
                            "第 ${row['day']} 天 · ${row['time']} ${row['name']}",
                      ),
                  ],
                );
                if (id != null && mounted) {
                  set(() {
                    target = id.isEmpty ? null : id;
                    transit = false;
                  });
                }
              },
              child: Text(
                target == null
                    ? '关联行程 · 独立支出'
                    : "关联 · ${trip.entries.firstWhere((r) => r['uid'] == target)['name']}",
              ),
            ),
            if (target != null) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('属于到达本站的交通费'),
                value: transit,
                onChanged: (b) => set(() {
                  transit = b;
                  if (b) category = '交通';
                }),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('本项目已结清'),
                subtitle: const Text('分笔付款时仅最后一笔开启，结清后不再预留差额'),
                value: settled,
                onChanged: (b) => set(() => settled = b),
              ),
            ],
          ],
          _field(
            '备注（可不填）',
            note,
            (v) => note = v,
            limit: 1000,
            lines: 3,
            hint: stop ? '地址、预订信息或此刻的心情' : null,
          ),
          if (stop || cost)
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      try {
                        final picked = await ImagePicker().pickImage(
                          source: ImageSource.gallery,
                          maxWidth: 2400,
                          imageQuality: 88,
                        );
                        if (picked != null && mounted) set(() => file = picked);
                      } catch (_) {
                        _warn('无法读取照片，请检查相册权限');
                      }
                    },
                    icon: const Icon(Icons.photo_outlined),
                    label: Text(
                      file != null
                          ? '已选照片，重新选择'
                          : photo.isEmpty
                          ? cost
                                ? '添加支付凭证'
                                : '添加照片'
                          : '更换照片',
                    ),
                  ),
                ),
                if (file != null || photo.isNotEmpty)
                  IconButton(
                    tooltip: '移除照片',
                    onPressed: () => set(() {
                      photo = '';
                      file = null;
                    }),
                    icon: const Icon(Icons.close),
                  ),
              ],
            ),
        ],
      ),
      asyncSave: () async {
        if (!mounted || scope != ref.read(api.sessionScopeProvider)) {
          return false;
        }
        final cents = tripCents(amount);
        if (name.trim().isEmpty) {
          _warn('请填写$label名称');
          return false;
        }
        final returned = tripCents(refund);
        if (cost && (returned == null || returned > (cents ?? 0))) {
          _warn('退款不能超过支付金额');
          return false;
        }
        if (cost && (cents == null || cents <= 0)) {
          _warn('请填写大于零的金额，最多两位小数');
          return false;
        }
        if (stop &&
            time.isNotEmpty &&
            !RegExp(r'^([01]\d|2[0-3]):[0-5]\d$').hasMatch(time)) {
          _warn('时间请按 09:30 的格式填写');
          return false;
        }
        final picked = file;
        if (picked != null) {
          try {
            final dio = await ref.read(api.dioProvider.future);
            final bytes = await picked.readAsBytes();
            if (!mounted || scope != ref.read(api.sessionScopeProvider)) {
              return false;
            }
            photo = await uploadChatMedia(dio, picked.name, bytes);
            file = null;
          } catch (_) {
            _warn('照片上传失败，请重试');
            return false;
          }
        }
        final entry = <String, dynamic>{
          ...?old,
          'type': type,
          'name': name.trim(),
          'note': note.trim(),
          'day': selectedDay,
          if (stop &&
              old != null &&
              old['visit']?['source'] == 'AI' &&
              (name.trim() != old['name'] ||
                  note.trim() != old['note'] ||
                  time != old['time'] ||
                  selectedDay != old['day']))
            'visit': {...old['visit'] as TripData, 'source': '手动'},
          if (stop) 'time': time,
          if (stop) 'photo': photo,
          if (stop && old != null && name.trim() != old['name']) ...{
            'lat': null,
            'lng': null,
          },
          if (type == 'pack') 'task': task,
          if (stop && old != null && old['day'] != selectedDay) 'rank': null,
          if (cost) ...{
            'cents': cents,
            'refund': returned,
            'category': category,
            'target': target,
            'payer': payer.trim(),
            'transit': transit,
            'settled': settled,
            'receipt': photo,
          },
        };
        final entries = trip.entries.toList();
        if (index == null) {
          entries.add(entry);
        } else {
          entries[index] = entry;
        }
        return _write(trip, {'entries': entries}, session: scope);
      },
    );
    if (ok == true && mounted && stop) setState(() => _day = selectedDay);
  }

  Widget _field(
    String label,
    String value,
    ValueChanged<String> change, {
    int limit = 12,
    int lines = 1,
    bool numeric = false,
    String? hint,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(label),
        const SizedBox(height: 6),
        TextFormField(
          initialValue: value,
          onChanged: change,
          maxLength: limit,
          maxLines: lines,
          keyboardType: numeric
              ? const TextInputType.numberWithOptions(decimal: true)
              : null,
          decoration: filledFieldDecoration(hint: hint, counterText: ''),
        ),
      ],
    ),
  );

  Future<void> _remove(Trip trip, [int? index]) async {
    final scope = ref.read(api.sessionScopeProvider);
    final ok = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: Text(index == null ? '删除整趟旅记？' : '删除这一项？'),
        content: Text(
          index == null
              ? '「${trip.title}」的行程、行李和花费会一起移入回收站。'
              : '这会同步删除双方旅记中的「${trip.entries[index]['name']}」。关联支出会保留为独立记录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          HoldToConfirmButton(onConfirm: () => Navigator.pop(ctx, true)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (index == null) {
      if (await _write(trip, null, session: scope) && mounted) context.pop();
    } else {
      await _write(trip, {
        'entries': removeJourneyEntry(trip, index),
      }, session: scope);
    }
  }

  Future<void> _map(String place) async {
    final url = Uri.https('uri.amap.com', '/search', {
      'keyword': place,
      'view': 'map',
      'callnative': '1',
    });
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
    } catch (_) {}
    _warn('无法打开地图，请检查地图或浏览器');
  }

  @override
  Widget build(BuildContext context) {
    final result = ref.watch(tripsProvider);
    final list = result.value ?? const <Trip>[];
    final trip = list.where((t) => t.id == widget.id).firstOrNull;
    final day = _day.clamp(1, trip?.days ?? 1);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return GlassPageScaffold(
      title: trip?.title ?? '双人旅记',
      actions: [
        if (trip != null)
          WebTopIconButton(
            tooltip: '复制行程',
            icon: Icons.copy_rounded,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: trip.itinerary()));
              if (mounted) {
                ref
                    .read(chatToastProvider.notifier)
                    .show('已复制日期和地点，不含照片、备注和花费', tone: ChatToastTone.success);
              }
            },
          ),
        WebTopIconButton(
          tooltip: '刷新旅记',
          icon: Icons.refresh_rounded,
          onPressed: () => ref.invalidate(tripsProvider),
        ),
      ],
      body: RefreshIndicator(
        edgeOffset: glassPageTopInset(context),
        onRefresh: () async {
          try {
            ref.invalidate(tripsProvider);
            await ref.read(tripsProvider.future);
          } catch (_) {}
        },
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            16,
            glassPageTopInset(context) + 12,
            16,
            36 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            if (_busy || result.isLoading) const LinearProgressIndicator(),
            if (list.any((row) => row.offline))
              const Text('正在查看离线快照，联网刷新后再编辑。'),
            if (result.hasError)
              AppErrorView(
                detail: api.errorDetail(result.error!),
                onRetry: () => ref.invalidate(tripsProvider),
              )
            else if (widget.id == null) ...[
              _cover(context, null),
              if (list.isNotEmpty) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () => _footprints(list),
                  icon: const Icon(Icons.public),
                  label: const Text('共同旅行足迹'),
                ),
                OutlinedButton.icon(
                  onPressed: () => context.push('/album/map?trips=1'),
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text('足迹与照片地图'),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _busy ? null : () => _editTrip(),
                icon: const Icon(Icons.add),
                label: const Text('新建旅记'),
              ),
              const SizedBox(height: 16),
              for (final row in list)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(20),
                    onTap: () => context.push('/together/trips/${row.id}'),
                    child: _cover(context, row),
                  ),
                ),
            ] else if (trip != null) ...[
              _cover(context, trip),
              _pairCard(trip),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _tools(trip, day),
                icon: const Icon(Icons.explore_outlined),
                label: const Text('旅行工具 · 攻略、路线与回忆'),
              ),
              Row(
                children: [
                  Expanded(
                    child: TextButton.icon(
                      onPressed: _busy ? null : () => _editTrip(trip),
                      icon: const Icon(Icons.edit_outlined),
                      label: const Text('编辑旅记'),
                    ),
                  ),
                  IconButton(
                    tooltip: '删除旅记',
                    onPressed: _busy ? null : () => _remove(trip),
                    icon: Icon(Icons.delete_outline, color: colors.error),
                  ),
                ],
              ),
              SettingsSegmented<String>(
                segments: _sections,
                selected: _section,
                onChanged: (v) => setState(() => _section = v),
              ),
              const SizedBox(height: 12),
              if (['stop', 'map', 'memory'].contains(_section))
                Row(
                  children: [
                    IconButton(
                      tooltip: '上一天',
                      onPressed: day == 1
                          ? null
                          : () => setState(() => _day = day - 1),
                      icon: const Icon(Icons.chevron_left),
                    ),
                    Expanded(
                      child: TextButton(
                        onPressed: () async {
                          final pick = await showSelectionSheet<int>(
                            context: context,
                            title: '跳转日期',
                            selected: day,
                            options: [
                              for (var i = 1; i <= trip.days; i++)
                                SelectionOption(
                                  value: i,
                                  label: '第 $i 天  ·  ${tripDate(trip.date(i))}',
                                ),
                            ],
                          );
                          if (pick != null && mounted) {
                            setState(() => _day = pick);
                          }
                        },
                        child: Text('第 $day 天  ·  ${tripDate(trip.date(day))}'),
                      ),
                    ),
                    IconButton(
                      tooltip: '下一天',
                      onPressed: day == trip.days
                          ? null
                          : () => setState(() => _day = day + 1),
                      icon: const Icon(Icons.chevron_right),
                    ),
                  ],
                ),
              if (_section == 'map')
                _JourneyMap(
                  key: ValueKey('${trip.id}:${trip.body['revision']}:$day'),
                  page: this,
                  trip: trip,
                  day: day,
                )
              else if (_section == 'memory')
                _memoryPanel(trip, day)
              else ...[
                if (_section == 'cost') ...[
                  Text(
                    '共花费 ¥${tripMoney(trip.spent)}',
                    style: theme.textTheme.titleLarge,
                  ),
                  if (trip.budget > 0) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: (trip.spent / trip.budget).clamp(0, 1).toDouble(),
                      borderRadius: BorderRadius.circular(8),
                      minHeight: 7,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '预算 ¥${tripMoney(trip.budget)} · ${trip.spent > trip.budget ? '超出' : '剩余'} ¥${tripMoney((trip.spent - trip.budget).abs())}',
                    ),
                  ],
                  Text('仅在本趟旅记统计，不重复写入共同账本。', style: theme.textTheme.bodySmall),
                  _costPanel(trip),
                ],
                if (_section == 'pack')
                  Text(
                    '已备好 ${trip.ofType('pack').where((e) => e['done'] == true).length} / ${trip.ofType('pack').length} 件',
                  ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: _busy ? null : () => _editEntry(trip, day),
                  icon: const Icon(Icons.add),
                  label: Text(switch (_section) {
                    'stop' => '添加地点',
                    'pack' => '添加行李',
                    _ => '记一笔旅费',
                  }),
                ),
                const SizedBox(height: 10),
                if (trip.indices(_section, day).isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(switch (_section) {
                      'stop' => '这一天还没有安排。可以先写下想去的地方，回来再补照片。',
                      'pack' => '还没有要带的物品。',
                      _ => '这趟旅行还没记录花费。',
                    }, textAlign: TextAlign.center),
                  ),
                if (_section == 'stop') _dayPanel(trip, day),
                for (final i in trip.indices(_section, day))
                  _entry(context, trip, i),
                if (_section == 'pack') _preparation(trip),
              ],
            ] else if (!result.isLoading)
              const Text('这趟旅记已被移除，返回列表查看其他行程。'),
          ],
        ),
      ),
    );
  }

  Widget _cover(BuildContext context, Trip? trip) {
    final stops = trip?.ofType('stop') ?? [];
    final photo = trip?.cover ?? '';
    return Container(
      constraints: const BoxConstraints(minHeight: 144),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xff286b72), Color(0xff2d4b78)],
        ),
      ),
      child: Stack(
        children: [
          if (photo.isNotEmpty)
            Positioned.fill(child: _photo(photo))
          else
            const Positioned(
              right: -12,
              top: -18,
              child: Icon(
                Icons.landscape_rounded,
                size: 166,
                color: Colors.white12,
              ),
            ),
          if (photo.isNotEmpty)
            const Positioned.fill(child: ColoredBox(color: Colors.black54)),
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  trip?.range ?? '我们一起出发',
                  style: const TextStyle(color: Colors.white),
                ),
                const SizedBox(height: 10),
                Text(
                  trip?.title ?? '下一站，去哪里？',
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  trip == null
                      ? '把每天的路线、行李和花费放在一起。'
                      : '已去 ${stops.where((e) => e['done'] == true).length} / ${stops.length} 站   ·   花费 ¥${tripMoney(trip.spent)}',
                  style: const TextStyle(color: Colors.white),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _photo(String mid) {
    final base = ref.watch(chatBaseProvider).value;
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    if (base == null || headers == null) return const SizedBox.shrink();
    return CachedNetworkImage(
      imageUrl: mediaUrl(base, mid),
      httpHeaders: headers,
      fit: BoxFit.cover,
      memCacheWidth: 1080,
      errorWidget: (_, _, _) =>
          const Center(child: Icon(Icons.broken_image_outlined)),
    );
  }

  Widget _entry(BuildContext context, Trip trip, int index) {
    final entry = trip.entries[index];
    final stop = entry['type'] == 'stop', cost = entry['type'] == 'cost';
    final theme = Theme.of(context);
    final done = entry['done'] == true;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if ((entry[cost ? 'receipt' : 'photo'] ?? '').toString().isNotEmpty)
            SizedBox(
              height: 164,
              child: _photo(entry[cost ? 'receipt' : 'photo']),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
            child: Row(
              children: [
                if (!cost)
                  Checkbox(
                    value: done,
                    onChanged: _busy
                        ? null
                        : (v) {
                            final updated = trip.entries.toList();
                            updated[index] = {...entry, 'done': v};
                            _write(trip, {'entries': updated});
                          },
                  ),
                Expanded(
                  child: InkWell(
                    onTap: _busy
                        ? null
                        : () =>
                              _editEntry(trip, _day.clamp(1, trip.days), index),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (stop || cost)
                          Text(
                            cost
                                ? '第 ${entry['day']} 天 · ¥${tripMoney(netCost(entry))}'
                                : (entry['time'] ?? '').toString().isEmpty
                                ? '时间待定'
                                : (entry['time'] ?? '').toString(),
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        if (cost) Text(_paymentLabel(trip, entry)),
                        if (entry['task'] == true) const Text('待办'),
                        Text(
                          entry['name'],
                          style: theme.textTheme.titleMedium?.copyWith(
                            decoration: done && !stop
                                ? TextDecoration.lineThrough
                                : null,
                          ),
                        ),
                        if ((entry['note'] ?? '').toString().isNotEmpty)
                          Text((entry['note'] ?? '').toString()),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '编辑',
                  onPressed: _busy
                      ? null
                      : () => _editEntry(trip, _day.clamp(1, trip.days), index),
                  icon: const Icon(Icons.edit_outlined, size: 19),
                ),
                IconButton(
                  tooltip: '删除',
                  onPressed: _busy ? null : () => _remove(trip, index),
                  icon: const Icon(Icons.delete_outline, size: 19),
                ),
              ],
            ),
          ),
          if (stop) _stopPanel(trip, index),
          if (stop)
            Wrap(
              children: [
                TextButton.icon(
                  onPressed: _busy ? null : () => _pin(trip, index),
                  icon: const Icon(Icons.add_location_alt_outlined, size: 18),
                  label: Text(pinned(entry) ? '已标记位置' : '标记位置'),
                ),
                TextButton.icon(
                  onPressed: () => _map(entry['name']),
                  icon: const Icon(Icons.map_outlined, size: 18),
                  label: Text(done ? '已到访 · 高德地图' : '在高德地图查看'),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
