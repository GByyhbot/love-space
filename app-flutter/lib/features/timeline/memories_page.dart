import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/chat/chat_models.dart' show ChatMedia;
import '../../core/sse/sse_client.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/selection_sheet.dart';
import '../auth/auth_state.dart';
import '../chat/media_bubble_widgets.dart' show MediaImageView;
import '../home/on_this_day_page.dart' show MemoryRecordTile;
import '../shell/glass_page_scaffold.dart';
import 'image_viewer.dart' show ImageViewerPage;
import 'record_story_sheet.dart';

part 'annual_memories_page.dart';
part 'memory_stories_page.dart';

class MemoriesPage extends ConsumerStatefulWidget {
  const MemoriesPage({super.key, this.day, this.initialMonth = ''});

  final String initialMonth;

  final String? day;

  @override
  ConsumerState<MemoriesPage> createState() => _MemoriesPageState();
}

class _MemoriesPageState extends ConsumerState<MemoriesPage>
    with WidgetsBindingObserver {
  final _scroll = ScrollController();
  final _rows = <Map<String, dynamic>>[];
  List<String> _months = const [];
  List<String> _places = const [];
  String _month = '';
  String _place = '';
  int _total = 0;
  int _generation = 0;
  Object? _next;
  bool _loading = true;
  bool _failed = false;
  bool get _detail => widget.day != null;

  @override
  void initState() {
    super.initState();
    _month = widget.initialMonth;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load({bool more = false}) async {
    if (more && (_next == null || _loading)) return;
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _failed = false;
      if (!more) _next = null;
    });
    try {
      final client = await ref.read(api.dioProvider.future);
      if (!mounted || generation != _generation) return;
      final response = await client.get('/api/memories', queryParameters: {
        if (_detail) 'day': widget.day,
        if (_month.isNotEmpty) 'month': _month,
        if (_place.isNotEmpty) 'place': _place,
        if (more) (_detail ? 'offset' : 'before'): _next,
      });
      if (!mounted || generation != _generation) return;
      final data = api.readPayload<Map>(response);
      final rows = (data[_detail ? 'items' : 'days'] as List)
          .map((e) => (e as Map).cast<String, dynamic>()).toList();
      final key = _detail ? 'id' : 'date';
      final seen = more ? _rows.map((e) => e[key]).toSet() : <dynamic>{};
      setState(() {
        if (!_detail) {
          _months = List<String>.from(data['months'] as List);
          _places = List<String>.from(data['places'] as List);
          _total = data['total'] as int;
        }
        if (!more) _rows.clear();
        _rows.addAll(rows.where((e) => seen.add(e[key])));
        _next = data['next'];
      });
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _failed = true;
        if (!more) {
          _rows.clear();
          _months = _places = const [];
          _total = 0;
        }
      });
    } finally {
      if (mounted && generation == _generation) setState(() => _loading = false);
    }
  }

  Future<void> _filter(bool byMonth) async {
    final options = byMonth ? _months : _places;
    final selected = byMonth ? _month : _place;
    final result = await showSelectionSheet<String>(
      context: context,
      title: byMonth ? '选择月份' : '选择旅记地点',
      selected: selected,
      options: [
        SelectionOption(value: '', label: byMonth ? '全部月份' : '全部地点'),
        for (final value in options) SelectionOption(value: value, label: value),
      ],
    );
    if (!mounted || result == null || result == selected) return;
    setState(() {
      if (byMonth) {
        _month = result;
      } else {
        _place = result;
      }
      _rows.clear();
      _total = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    await _load();
  }

  Widget _entry(Map<String, dynamic> json) {
    if (!_detail) {
      final date = json['date'] as String;
      return MemoryDayCard(
        key: ValueKey(date),
        data: json,
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => MemoriesPage(day: date)),
        ),
      );
    }
    final record = api.Record.fromJson(json);
    final me = ref.read(authProvider.notifier).me;
    final label = switch (record.kind) {
      'mood' => '心情 ${record.body['emoji'] ?? ''}',
      'anniversary' => '纪念日',
      'trip' => '旅记',
      _ => record.body['album_only'] == true ? '照片' : '时光',
    };
    return MemoryRecordTile(
      key: ValueKey(record.id),
      record: record,
      me: me,
      prefix: label,
      onTap: me == null ? null : () => showRecordStorySheet(
        context, record: record, me: me, badge: label,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(sseEventsProvider, (_, next) {
      final event = next.value;
      if (event?.other == true || event?.refresh == true) unawaited(_load());
    });
    return GlassPageScaffold(
      title: widget.day ?? '我们的回忆',
      actions: [
        if (!_detail)
          IconButton(
            tooltip: '回忆故事与自动相册',
            icon: const Icon(Icons.collections_bookmark_outlined),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => _MemoryStoriesPage(month: _month, place: _place),
            )),
          ),
        if (!_detail)
          IconButton(
            tooltip: '双人年度回忆',
            icon: const Icon(Icons.auto_stories_outlined),
            onPressed: () => openAnnualMemories(context),
          ),
      ],
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView.builder(
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(16, glassPageTopInset(context) + 12, 16, 48),
          itemCount: _rows.length + 2,
          itemBuilder: (context, i) {
            if (i == 0) {
              if (_detail) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (_total > 0)
                    Text('留下回忆的 $_total 天', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, children: [
                    ActionChip(
                      avatar: const Icon(Icons.calendar_month_outlined),
                      label: Text(_month.isEmpty ? '全部月份' : _month),
                      onPressed: () => _filter(true),
                    ),
                    if (_places.isNotEmpty || _place.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(Icons.place_outlined),
                        label: Text(_place.isEmpty ? '旅记地点' : _place,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        onPressed: () => _filter(false),
                      ),
                  ]),
                ]),
              );
            }
            if (i <= _rows.length) return _entry(_rows[i - 1]);
            if (_loading) return const Center(child: CircularProgressIndicator());
            if (_failed || _next != null) {
              return TextButton(
                onPressed: () => _load(more: _next != null),
                child: Text(_failed ? '暂时无法读取回忆，点此重试' : '查看更多'),
              );
            }
            if (_rows.isNotEmpty) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 48),
              child: Text(_detail ? '这一天的记录已删除或不再共享'
                  : _month.isNotEmpty || _place.isNotEmpty ? '换个月份或地点看看吧'
                  : '写下心情、发布动态或添加照片后，这里会自动整理你们的回忆。',
                  textAlign: TextAlign.center),
            );
          },
        ),
      ),
    );
  }
}

class MemoryDayCard extends StatelessWidget {
  const MemoryDayCard({super.key, required this.data, required this.onTap});

  final Map<String, dynamic> data;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final covers = List<String>.from(data['covers'] as List);
    final places = (data['places'] as List).join(' · ');
    final moods = (data['moods'] as List).join(' ');
    final quote = data['quote'] as String;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: LiquidGlassCard(
        child: InkWell(
          onTap: onTap,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Expanded(child: Text(data['date'] as String,
                  style: theme.textTheme.labelLarge?.copyWith(color: cs.primary))),
              if (moods.isNotEmpty)
                Flexible(child: Text(moods, maxLines: 1, overflow: TextOverflow.ellipsis)),
              const Icon(Icons.chevron_right_rounded),
            ]),
            const SizedBox(height: 8),
            Text(data['title'] as String, style: theme.textTheme.titleLarge),
            if (places.isNotEmpty) Text(places, maxLines: 2, overflow: TextOverflow.ellipsis),
            if (covers.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: AspectRatio(
                    aspectRatio: covers.length == 3 ? 2.6 : 1.9,
                    child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      for (final mid in covers) ...[
                        if (mid != covers.first) const SizedBox(width: 3),
                        Expanded(child: MediaImageView(mid: mid)),
                      ],
                    ]),
                  ),
                ),
              ),
            if (quote.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text('“$quote”', maxLines: 3, overflow: TextOverflow.ellipsis),
              ),
            const SizedBox(height: 10),
            Text(data['summary'] as String,
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
          ]),
        ),
      ),
    );
  }
}
