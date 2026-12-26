/// C2 足迹点位页：稀疏点位散点/序号气泡地图 + 倒序足迹时间线卡片。
///
/// 规则对齐：
/// · 复用高德 3D `TextureMapView`（无 Key 降级自绘点位画布）；
/// · 连续轨迹按段绘制和回放，稀疏足迹独立展示；
/// · street 档不展示精确点位和精确距离，只摆网格化停留/足迹并明示「仅街区」；
/// · off / 停用 → 整页关闭态。
library;

import '../shell/glass_page_scaffold.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/ui/direct_date_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/peer/peer_report_api.dart'
    show PeerEventItem, fetchPeerEvents;
import '../../core/peer/peer_report_data.dart' show PeerReport, fetchPeerReport;
import '../../core/peer/map_cluster_motion.dart';
import '../../core/peer/peer_track_data.dart';
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/theme/app_icons.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/empty_view.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/liquid_glass_menu.dart';
import '../../core/ui/progress.dart';
import 'amap_track_map.dart';
import 'track_replay.dart';

/// 等比例余弦修正画布投影（支持 1 点、共线点、全天稀疏/聚簇点与 street 仅停留点模式）。
class TrackCanvasMapper {
  TrackCanvasMapper({
    required List<PeerTrackPoint> points,
    required List<PeerTrackStay> stays,
    required Size size,
    EdgeInsets padding = const EdgeInsets.fromLTRB(20, 46, 20, 36),
  }) : _size = size {
    final coords = <(double, double)>[
      for (final p in points) (p.lat, p.lng),
      for (final s in stays) (s.lat, s.lng),
    ];
    if (coords.isEmpty || size.width <= 0 || size.height <= 0) return;

    var minLat = coords.first.$1, maxLat = coords.first.$1;
    var minLng = coords.first.$2, maxLng = coords.first.$2;
    for (var i = 1; i < coords.length; i++) {
      minLat = math.min(minLat, coords[i].$1);
      maxLat = math.max(maxLat, coords[i].$1);
      minLng = math.min(minLng, coords[i].$2);
      maxLng = math.max(maxLng, coords[i].$2);
    }

    final centerLat = (minLat + maxLat) / 2;
    _cosLat = math.cos(centerLat * math.pi / 180.0).clamp(0.2, 1.0);

    const minSpan = 1e-4;
    final rawSpanLat = maxLat - minLat;
    final rawSpanLng = (maxLng - minLng) * _cosLat;
    final spanLat = math.max(rawSpanLat, minSpan);
    final spanLng = math.max(rawSpanLng, minSpan);

    _minLat = centerLat - spanLat / 2;
    _minLng = ((minLng + maxLng) / 2) - (spanLng / _cosLat) / 2;

    final safeW = math.max(1.0, size.width - padding.horizontal);
    final safeH = math.max(1.0, size.height - padding.vertical);
    _scale = math.min(safeW / spanLng, safeH / spanLat);
    _dx = padding.left + (safeW - spanLng * _scale) / 2;
    _dy = padding.top + (safeH - spanLat * _scale) / 2;
    _maxLat = _minLat + spanLat;
    _valid = true;
  }

  final Size _size;
  bool _valid = false;
  double _cosLat = 1.0;
  double _minLat = 0;
  double _maxLat = 0;
  double _minLng = 0;
  double _scale = 1.0;
  double _dx = 0;
  double _dy = 0;

  bool get valid => _valid;

  Offset toOffset(double lat, double lng) {
    if (!_valid) return Offset(_size.width / 2, _size.height / 2);
    final x = _dx + (lng - _minLng) * _cosLat * _scale;
    final y = _dy + (_maxLat - lat) * _scale;
    return Offset(
      x.clamp(8.0, math.max(8.0, _size.width - 8.0)),
      y.clamp(8.0, math.max(8.0, _size.height - 8.0)),
    );
  }
}

class StayLabelPlacement {
  const StayLabelPlacement({
    required this.stay,
    required this.text,
    required this.rect,
    required this.anchor,
    required this.degradedToDuration,
  });

  final PeerTrackStay stay;
  final String text;
  final Rect rect;
  final Offset anchor;
  final bool degradedToDuration;
}

String formatStayShortDuration(int sec) {
  if (sec < 60) return '<1分钟';
  final m = sec ~/ 60;
  if (m < 60) return '$m分钟';
  final h = m ~/ 60;
  final rest = m % 60;
  return rest == 0 ? '$h小时' : '$h小时$rest分';
}

List<StayLabelPlacement> layoutStayLabels({
  required List<PeerTrackStay> stays,
  required TrackCanvasMapper mapper,
  required Size size,
  TextStyle textStyle = const TextStyle(
    fontSize: 10,
    fontWeight: FontWeight.w600,
  ),
}) {
  if (stays.isEmpty || size.width <= 40 || size.height <= 60) {
    return const <StayLabelPlacement>[];
  }
  const padX = 7.0;
  const padY = 3.0;
  const safeTop = 44.0;
  const safeBottom = 30.0;
  const safeSide = 8.0;
  final maxLabelW = math.max(48.0, size.width * 0.38);

  final placed = <StayLabelPlacement>[];
  final occupied = <Rect>[];

  Rect? tryPlace(Offset anchor, String label) {
    final tp = TextPainter(
      text: TextSpan(text: label, style: textStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: maxLabelW);

    final w = tp.width + padX * 2;
    final h = tp.height + padY * 2;
    final maxLeft = math.max(safeSide, size.width - safeSide - w);
    final maxTop = math.max(safeTop, size.height - safeBottom - h);

    final candidates = <Offset>[
      Offset(anchor.dx - w / 2, anchor.dy - h - 9),
      Offset(anchor.dx - w / 2, anchor.dy + 9),
      Offset(anchor.dx + 9, anchor.dy - h / 2),
      Offset(anchor.dx - w - 9, anchor.dy - h / 2),
    ];

    for (final c in candidates) {
      final left = c.dx.clamp(safeSide, maxLeft);
      final top = c.dy.clamp(safeTop, maxTop);
      final rect = Rect.fromLTWH(left, top, w, h);
      final inflated = rect.inflate(2.5);
      if (!occupied.any((o) => o.overlaps(inflated))) {
        return rect;
      }
    }
    return null;
  }

  for (final s in stays) {
    final anchor = mapper.toOffset(s.lat, s.lng);
    final full = s.displayName;
    final fullRect = tryPlace(anchor, full);
    if (fullRect != null) {
      occupied.add(fullRect);
      placed.add(
        StayLabelPlacement(
          stay: s,
          text: full,
          rect: fullRect,
          anchor: anchor,
          degradedToDuration: false,
        ),
      );
      continue;
    }
    final dur = formatStayShortDuration(s.durationSec);
    final durRect = tryPlace(anchor, dur);
    if (durRect != null) {
      occupied.add(durRect);
      placed.add(
        StayLabelPlacement(
          stay: s,
          text: dur,
          rect: durRect,
          anchor: anchor,
          degradedToDuration: true,
        ),
      );
    }
  }
  return placed;
}

const int trackDateWindowDays = 14;

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

String _isoOf(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

bool trackDateSelectable(String iso, {DateTime? today}) {
  final t = _dateOnly(today ?? DateTime.now());
  final d = DateTime.tryParse(iso);
  if (d == null) return false;
  final day = _dateOnly(d);
  if (day.isAfter(t)) return false;
  return t.difference(day).inDays <= trackDateWindowDays;
}

class PeerTrackPage extends ConsumerStatefulWidget {
  const PeerTrackPage({
    super.key,
    this.embedded = false,
    this.onSwitchTab,
    this.onFullscreenChanged,
  });

  final bool embedded;
  final ValueChanged<int>? onSwitchTab;
  final ValueChanged<bool>? onFullscreenChanged;

  @override
  ConsumerState<PeerTrackPage> createState() => _PeerTrackPageState();
}

class _PeerTrackPageState extends ConsumerState<PeerTrackPage> {
  PeerTrackDay? _data;
  PeerReport? _report;
  List<PeerEventItem> _events = const [];
  bool _loading = false;
  String? _error;

  bool _peerView = true;
  String _date = '';
  bool _fullscreen = false;
  int? _selectedOrderIndex;
  int? _selectedStayIndex;
  ({double lat, double lng})? _focusedPoint;

  final GlobalKey _mapKey = GlobalKey(debugLabel: 'peer-track-amap');
  PeerTrackSide? _cachedSide;
  List<FootprintNode>? _cachedNodes;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: (state) {
      if (state != AppLifecycleState.resumed && mounted && _playback != null) {
        setState(_pauseReplay);
      }
    });
    Future.microtask(_load);
  }

  late final AppLifecycleListener _lifecycle;
  int _loadSeq = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) _pauseReplay();
  }

  Future<void> _load() async {
    if (!mounted) return;
    final seq = ++_loadSeq;
    final date = _date;
    bool active() => mounted && seq == _loadSeq;
    setState(() => _loading = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (!active()) return;
      final data = await fetchPeerTrack(dio, date: date);
      if (!active()) return;
      List<PeerEventItem> events = const [];
      try {
        final day = await fetchPeerEvents(dio, date: date);
        events = day.events;
      } catch (_) {}
      if (!active()) return;
      PeerReport? report;
      try {
        report = await fetchPeerReport(dio, date: date);
      } catch (_) {}
      if (!active()) return;
      setState(() {
        _data = data;
        _report = report;
        _events = events;
        _error = null;
        _loading = false;
        _resetReplay();
        _cachedSide = null;
        _cachedNodes = null;
        _selectedOrderIndex = null;
        _selectedStayIndex = null;
        _focusedPoint = null;
      });
    } catch (e) {
      if (!active()) return;
      setState(() {
        _error = api.errorDetail(e);
        _loading = false;
      });
    }
  }

  Timer? _playback;
  int _replayIndex = 0;
  double? _progress;

  void _pauseReplay() {
    _playback?.cancel();
    _playback = null;
  }

  void _resetReplay() {
    _pauseReplay();
    _replayIndex = 0;
    _progress = null;
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _pauseReplay();
    super.dispose();
  }

  Widget _replayControls(PeerTrackSide side) {
    final runs = trackPresentation(side).runs;
    final run = runs[_replayIndex];
    final progress = _progress ?? 0;
    final ts = timeAtProgress(run, progress);
    final time = TimeOfDay.fromDateTime(
      DateTime.fromMillisecondsSinceEpoch((ts * 1000).round()),
    ).format(context);
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(16),
      child: Row(
        children: [
          IconButton(
            tooltip: _playback == null ? '播放轨迹' : '暂停回放',
            icon: Icon(_playback == null ? Icons.play_arrow : Icons.pause),
            onPressed: () => setState(() {
              if (_playback != null) {
                _pauseReplay();
                return;
              }
              if (progress >= 1) _progress = 0;
              _progress ??= 0;
              _playback = Timer.periodic(const Duration(milliseconds: 100), (
                _,
              ) {
                setState(() {
                  _progress = ((_progress ?? 0) + 0.005).clamp(0.0, 1.0);
                  if (_progress == 1) {
                    _playback?.cancel();
                    _playback = null;
                  }
                });
              });
            }),
          ),
          Expanded(
            child: Slider(
              key: const Key('track-replay-slider'),
              value: progress,
              semanticFormatterCallback: (_) => time,
              onChanged: (value) => setState(() => _progress = value),
            ),
          ),
          Text(time),
          if (runs.length > 1)
            LiquidGlassPopupMenuButton<int>(
              tooltip: '选择连续轨迹段',
              initialValue: _replayIndex,
              onSelected: (index) => setState(() {
                _resetReplay();
                _replayIndex = index;
                _progress = 0;
              }),
              itemBuilder: (_) => [
                for (var i = 0; i < runs.length; i++)
                  LiquidGlassMenuItem(
                    value: i,
                    label: '第 ${i + 1} 段',
                    icon: Icons.route_rounded,
                  ),
              ],
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text('${_replayIndex + 1}/${runs.length}'),
              ),
            )
          else
            const SizedBox(width: 12),
        ],
      ),
    );
  }

  PeerTrackSide get _side => _cachedSide ?? _recomputeSide();

  List<FootprintNode> get _nodes {
    if (_cachedNodes != null) return _cachedNodes!;
    final s = _side;
    _cachedNodes = clusterFootprintPoints(s.footprintPoints, s.stays);
    return _cachedNodes!;
  }

  PeerTrackSide _recomputeSide() {
    _cachedSide = _resolveSide();
    _cachedNodes = null;
    return _cachedSide!;
  }

  void _setFullscreen(bool value) {
    if (_fullscreen == value) return;
    setState(() => _fullscreen = value);
    widget.onFullscreenChanged?.call(value);
  }

  PeerTrackSide _resolveSide() {
    final raw = _peerView
        ? (_data?.peer ?? const PeerTrackSide())
        : (_data?.mine ?? const PeerTrackSide());
    final st = _peerView ? _report?.status.peer : _report?.status.mine;
    final sideEvents = _events
        .where((e) => e.mine == !_peerView)
        .toList(growable: false);
    return resolveTrackSideStays(
      raw,
      statusLatestLat: st?.lat,
      statusLatestLng: st?.lng,
      statusLatestPlaceName: st?.placeName ?? '',
      sideEvents: sideEvents,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final side = _side;
    final nodes = _nodes;
    // 顶栏统一化：独立页走 GlassPageScaffold（内含 ShellChromeScope），
    // embedded 仍读父级作用域；两种模式统一取 topInset，不再对独立页写死 0。
    final topInset = widget.embedded
        ? ShellChromeScope.topInsetOf(context)
        : glassPageTopInset(context);
    if (_fullscreen) {
      final full = Scaffold(
        backgroundColor: cs.surface,
        body: _fullscreenBody(theme, cs, side, nodes),
      );
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _setFullscreen(false);
        },
        child: full,
      );
    }
    final body = RefreshIndicator(
      edgeOffset: topInset,
      color: cs.primary,
      backgroundColor: theme.brightness == Brightness.dark
          ? cs.surfaceContainerHigh
          : cs.surface,
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(
          16,
          topInset + 12,
          16,
          widget.embedded ? Spacing.pageBottom + 80 : Spacing.pageBottom,
        ),
        children: [
          _topBar(theme, cs),
          const SizedBox(height: 12),
          if (_loading && _data == null)
            const AppProgress()
          else if (_data == null)
            AppErrorView(
              detail: '足迹拉不到：${_error ?? api.genericErrorText}',
              onRetry: _load,
            )
          else if (side.hidden)
            _closedCard(theme, cs, side)
          else if (side.isStreet && side.stays.isEmpty)
            _card(
              cs,
              child: const AppEmptyView(
                icon: AppIcons.locationOff,
                title: '这一天没有足迹记录',
                hint: '仅街区共享时只显示网格停留点，不保留精确坐标',
                padding: EdgeInsets.symmetric(vertical: 24),
              ),
            )
          else if (nodes.isEmpty &&
              side.stays.isEmpty &&
              trackPresentation(side).runs.isEmpty &&
              trackPresentation(side).singles.isEmpty)
            _card(
              cs,
              child: const AppEmptyView(
                icon: AppIcons.track,
                title: '这一天没有足迹记录',
                hint: '开启位置共享后，会按定时和移动自动记录关键足迹',
                padding: EdgeInsets.symmetric(vertical: 24),
              ),
            )
          else ...[
            _canvasCard(theme, cs, side, nodes),
            if (trackPresentation(side).runs.isNotEmpty) ...[
              const SizedBox(height: 8),
              _replayControls(side),
            ],
            const SizedBox(height: 12),
            if (nodes.isNotEmpty) ...[
              _timelineCard(theme, cs, side, nodes),
              const SizedBox(height: 12),
            ],
            _staysCard(theme, cs, side),
          ],
        ],
      ),
    );
    final shell = widget.embedded
        ? body
        : ApplePageBackground(
            child: GlassPageScaffold(
              wrapBackground: false,
              backgroundColor: Colors.transparent,
              title: '足迹点位',
              body: body,
            ),
          );
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {},
      child: shell,
    );
  }

  String _dateLabel() {
    if (_date.isEmpty) return '今天';
    final d = DateTime.tryParse(_date);
    if (d == null) return '今天';
    return '${d.month}月${d.day}日';
  }

  bool get _isCustomDate => _date.isNotEmpty && _date != _yesterday();

  Future<void> _pickDate() async {
    final now = _dateOnly(DateTime.now());
    final first = now.subtract(const Duration(days: trackDateWindowDays));
    final initial = _date.isEmpty ? now : (DateTime.tryParse(_date) ?? now);
    final picked = await showDirectDatePicker(
      context: context,
      initialDate: initial.isBefore(first)
          ? first
          : (initial.isAfter(now) ? now : initial),
      firstDate: first,
      lastDate: now,
      helpText: '选择日期（近 15 天）',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked == null || !mounted) return;
    final iso = _isoOf(picked);
    if (!trackDateSelectable(iso)) return;
    final mapped = iso == _isoOf(now) ? '' : iso;
    _changeDate(mapped);
  }

  void _changeDate(String mapped) {
    if (mapped == _date) return;
    setState(() {
      _date = mapped;
      _data = null;
      _report = null;
      _events = const [];
      _error = null;
      _resetReplay();
      _cachedSide = null;
      _cachedNodes = null;
      _selectedOrderIndex = null;
      _selectedStayIndex = null;
      _focusedPoint = null;
    });
    _load();
  }

  Widget _topBar(ThemeData theme, ColorScheme cs) {
    final y = _yesterday();
    return Row(
      children: [
        LiquidPillSegmented<bool>(
          key: const Key('track-side-toggle'),
          selected: _peerView,
          segments: const [
            LiquidPillSegment(value: true, label: 'TA'),
            LiquidPillSegment(value: false, label: '我'),
          ],
          onChanged: (v) => setState(() {
            _peerView = v;
            _resetReplay();
            _cachedSide = null;
            _cachedNodes = null;
            _selectedOrderIndex = null;
            _selectedStayIndex = null;
            _focusedPoint = null;
          }),
        ),
        const SizedBox(width: 8),
        _dateChip(theme, cs),
        const SizedBox(width: 6),
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: LiquidPillSegmented<String>(
              selected: _date.isEmpty ? '' : (_date == y ? y : '__custom__'),
              segments: [
                const LiquidPillSegment(
                  key: Key('track-date-today'),
                  value: '',
                  label: '今天',
                ),
                LiquidPillSegment(
                  key: Key('track-date-yesterday'),
                  value: y,
                  label: '昨天',
                ),
              ],
              onChanged: _changeDate,
            ),
          ),
        ),
      ],
    );
  }

  String _yesterday() {
    final d = DateTime.now().subtract(const Duration(days: 1));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  Widget _closedCard(ThemeData theme, ColorScheme cs, PeerTrackSide side) =>
      _card(
        cs,
        key: const Key('track-closed'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              side.halted.isPaused ? '已暂停报备 · 看不到这一天的足迹' : '定位报备已关闭',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              side.halted.isPaused
                  ? '对方暂停期间不采集，恢复后也不补报这段。'
                  : '位置与足迹共享关闭时不显示任何位置，也不保留历史。',
              style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(
              key: const Key('track-go-settings'),
              onPressed: () => context.push('/settings/peer-share'),
              child: const Text('去设置'),
            ),
          ],
        ),
      );

  double? _snappedDistanceM;
  PeerTrackSide? _snappedDistanceSide;

  double? _effectiveDisplayDistanceM(PeerTrackSide side) {
    if (identical(_snappedDistanceSide, side) && _snappedDistanceM != null) {
      return _snappedDistanceM;
    }
    return side.continuousDistanceM;
  }

  Widget _buildMapWidget(
    ColorScheme cs,
    PeerTrackSide side, {
    required double bottomOverlayInset,
  }) {
    final runs = trackPresentation(side).runs;
    final progress = _progress;
    final run = _replayIndex < runs.length ? runs[_replayIndex] : null;
    final replay = run == null || progress == null
        ? null
        : pointAt(run, timeAtProgress(run, progress));
    return AmapTrackMapWidget(
      key: _mapKey,
      side: side,
      focusedPoint: _focusedPoint,
      replayPosition: replay,
      pathColor: cs.primary,
      bottomOverlayInset: bottomOverlayInset,
      onSnappedDistanceChanged: (distanceM) {
        if (!mounted) return;
        setState(() {
          _snappedDistanceSide = side;
          _snappedDistanceM = distanceM;
        });
      },
      fallbackBuilder: (ctx) => CustomPaint(
        key: const Key('track-canvas'),
        painter: _FootprintPainter(
          side: side,
          replayPosition: replay,
          pinColor: cs.primary,
          stayColor: cs.secondary,
          gridColor: cs.outlineVariant,
          labelColor: cs.onSurface,
          bgLabel: cs.surface,
          zoomScale: MapZoomScaleScope.of(ctx),
          motionOn: ctx.motionOn,
        ),
      ),
    );
  }

  Widget _dateChip(ThemeData theme, ColorScheme cs) {
    final selected = _isCustomDate;
    final fg = selected ? cs.primary : cs.onSurface;
    return Container(
      decoration: BoxDecoration(
        color: selected
            ? cs.primary.withValues(
                alpha: theme.brightness == Brightness.dark ? 0.22 : 0.12,
              )
            : (theme.brightness == Brightness.dark
                  ? cs.surfaceContainerHigh.withValues(alpha: 0.94)
                  : cs.surface.withValues(alpha: 0.96)),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(
          color: selected
              ? cs.primary.withValues(alpha: 0.55)
              : cs.outline.withValues(alpha: 0.30),
          width: 0.9,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: InkWell(
          key: const Key('track-date-picker'),
          borderRadius: BorderRadius.circular(AppRadius.pill),
          onTap: _pickDate,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.calendar_today_rounded, size: 13, color: fg),
                const SizedBox(width: 5),
                Text(
                  _dateLabel(),
                  style: theme.textTheme.labelMedium?.copyWith(color: fg),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _mapPillIconButton(
    ThemeData theme,
    ColorScheme cs, {
    required Key key,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: theme.brightness == Brightness.dark
            ? cs.surfaceContainerHigh.withValues(alpha: 0.94)
            : cs.surface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(
          color: cs.outline.withValues(alpha: 0.16),
          width: 0.9,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 6,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          onTap: onTap,
          child: Tooltip(
            message: tooltip,
            child: Padding(
              padding: const EdgeInsets.all(9),
              child: Icon(icon, size: 20, color: cs.onSurface),
            ),
          ),
        ),
      ),
    );
  }

  String _hudTitle(PeerTrackSide side, List<FootprintNode> nodes) {
    if (side.isStreet) return '仅街区（不显示精确点位）';
    if (nodes.isNotEmpty) {
      return '${nodes.first.displayPlace} · ${nodes.length} 处足迹';
    }
    if (side.stays.isNotEmpty) return side.stays.last.displayName;
    return '当日足迹';
  }

  Widget _fullscreenBody(
    ThemeData theme,
    ColorScheme cs,
    PeerTrackSide side,
    List<FootprintNode> nodes,
  ) {
    final pad = MediaQuery.paddingOf(context);
    final overlayBottom = pad.bottom + 16.0;
    final hasReplay = trackPresentation(side).runs.isNotEmpty;
    final ready =
        !side.hidden &&
        (nodes.isNotEmpty ||
            side.stays.isNotEmpty ||
            trackPresentation(side).runs.isNotEmpty ||
            trackPresentation(side).singles.isNotEmpty);
    return Stack(
      children: [
        Positioned.fill(
          child: ready
              ? _buildMapWidget(
                  cs,
                  side,
                  bottomOverlayInset: overlayBottom + (hasReplay ? 56 : 0),
                )
              : Container(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
                  alignment: Alignment.center,
                  child: side.hidden
                      ? _closedCard(theme, cs, side)
                      : AppEmptyView(
                          icon: AppIcons.track,
                          title: '这一天没有足迹记录',
                          hint: '可切回小窗或换一天',
                          padding: const EdgeInsets.symmetric(vertical: 24),
                        ),
                ),
        ),
        Positioned(
          top: pad.top + 8,
          left: 12,
          right: 12,
          child: Row(
            children: [
              LiquidPillSegmented<bool>(
                key: const Key('track-side-toggle'),
                selected: _peerView,
                segments: const [
                  LiquidPillSegment(value: true, label: 'TA'),
                  LiquidPillSegment(value: false, label: '我'),
                ],
                onChanged: (v) => setState(() {
                  _peerView = v;
                  _resetReplay();
                  _cachedSide = null;
                  _cachedNodes = null;
                  _selectedOrderIndex = null;
                  _selectedStayIndex = null;
                  _focusedPoint = null;
                }),
              ),
              const Spacer(),
              _mapPillIconButton(
                theme,
                cs,
                key: const Key('track-fullscreen-exit'),
                icon: Icons.fullscreen_exit_rounded,
                tooltip: '退出全屏',
                onTap: () => _setFullscreen(false),
              ),
            ],
          ),
        ),
        if (hasReplay)
          Positioned(
            left: 12,
            right: 12,
            bottom: overlayBottom,
            child: _replayControls(side),
          ),
        if (!side.hidden && ready)
          Positioned(
            top: pad.top + 56,
            left: 12,
            right: 12,
            child: Container(
              key: const Key('track-fullscreen-hud'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: cs.surface.withValues(alpha: 0.90),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.55),
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: side.isStreet ? cs.secondary : cs.primary,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      side.isStreet
                          ? '仅街区（不显示精确点位）'
                          : '当日足迹 · ${nodes.length} 处',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (_effectiveDisplayDistanceM(side) != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      '已移动 ${_km(_effectiveDisplayDistanceM(side)!)}',
                      style: tabularStyle(
                        theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _canvasCard(
    ThemeData theme,
    ColorScheme cs,
    PeerTrackSide side,
    List<FootprintNode> nodes,
  ) {
    return _card(
      cs,
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 1.32,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(kGlassInnerRadius),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Container(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.38),
                      child: _buildMapWidget(cs, side, bottomOverlayInset: 8),
                    ),
                  ),
                  Positioned(
                    top: 44,
                    right: 8,
                    child: _mapPillIconButton(
                      theme,
                      cs,
                      key: const Key('track-fullscreen-enter'),
                      icon: Icons.fullscreen_rounded,
                      tooltip: '全屏查看',
                      onTap: () => _setFullscreen(true),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    left: 8,
                    right: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: cs.surface.withValues(alpha: 0.88),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: cs.outlineVariant.withValues(alpha: 0.55),
                        ),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: side.isStreet ? cs.secondary : cs.primary,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _hudTitle(side, nodes),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (_effectiveDisplayDistanceM(side) != null) ...[
                            const SizedBox(width: 8),
                            Text(
                              '已移动 ${_km(_effectiveDisplayDistanceM(side)!)}',
                              style: tabularStyle(
                                theme.textTheme.labelSmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (side.isStreet)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 2),
              child: Text(
                '仅街区共享：只显示网格位置，不提供精确点位与距离',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          if (side.stays.isNotEmpty) ...[
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final s in side.stays.take(6))
                    Chip(
                      visualDensity: VisualDensity.compact,
                      backgroundColor: cs.surfaceContainerLow,
                      side: BorderSide.none,
                      label: Text(
                        '${s.displayName} · ${_dur(s.durationSec)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tabularStyle(theme.textTheme.labelSmall),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _timelineCard(
    ThemeData theme,
    ColorScheme cs,
    PeerTrackSide side,
    List<FootprintNode> nodes,
  ) {
    return _card(
      cs,
      key: const Key('track-timeline'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('足迹时间线', style: AppType.title(theme)),
              const Spacer(),
              Text('点选在地图高亮', style: AppType.caption(theme)),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          for (var i = 0; i < nodes.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                color: cs.outlineVariant.withValues(alpha: 0.45),
              ),
            _timelineRow(theme, cs, nodes[i]),
          ],
        ],
      ),
    );
  }

  Widget _timelineRow(ThemeData theme, ColorScheme cs, FootprintNode n) {
    final selected = _selectedOrderIndex == n.orderIndex;
    final spanText = n.endTs > n.startTs + 60
        ? '${_clock(n.startTs)} – ${_clock(n.endTs)}'
        : _clock(n.startTs);
    return InkWell(
      key: Key('track-node-${n.orderIndex}'),
      borderRadius: BorderRadius.circular(AppRadius.small),
      onTap: () => setState(() {
        _selectedOrderIndex = n.orderIndex;
        _focusedPoint = (lat: n.lat, lng: n.lng);
      }),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: AppTouch.minTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            vertical: Spacing.sm,
            horizontal: Spacing.xs,
          ),
          child: Row(
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected ? cs.primary : cs.primaryContainer,
                ),
                alignment: Alignment.center,
                child: Text(
                  '${n.orderIndex}',
                  style: tabularStyle(
                    theme.textTheme.labelSmall?.copyWith(
                      color: selected ? cs.onPrimary : cs.onPrimaryContainer,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      n.displayPlace,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$spanText · ${triggerLabelZh(n.trigger)}'
                      '${n.durationSec >= 300 ? ' · 停留 ${_dur(n.durationSec)}' : ''}',
                      style: tabularStyle(
                        theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _staysCard(ThemeData theme, ColorScheme cs, PeerTrackSide side) {
    if (side.stays.isEmpty) {
      return _card(
        cs,
        child: Text(
          '这一天暂无长时停留点（停留 5 分钟以上自动归档）',
          style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
      );
    }
    return _card(
      cs,
      key: const Key('track-stays'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('今日停留点', style: AppType.title(theme)),
              const Spacer(),
              Text('点击居中地图', style: AppType.caption(theme)),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          for (var i = 0; i < side.stays.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                color: cs.outlineVariant.withValues(alpha: 0.45),
              ),
            _stayRow(theme, cs, side.stays[i], i + 1),
          ],
        ],
      ),
    );
  }

  Widget _stayRow(ThemeData theme, ColorScheme cs, PeerTrackStay s, int index) {
    final selected = _selectedStayIndex == index - 1;
    return InkWell(
      key: Key('track-stay-selected-${index - 1}'),
      borderRadius: BorderRadius.circular(AppRadius.small),
      onTap: () {
        setState(() {
          _selectedStayIndex = index - 1;
          _focusedPoint = (lat: s.lat, lng: s.lng);
        });
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: AppTouch.minTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            vertical: Spacing.sm,
            horizontal: Spacing.xs,
          ),
          child: Row(
            children: [
              Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected
                      ? cs.primaryContainer
                      : (s.ongoing ? cs.primary : cs.secondaryContainer),
                ),
                alignment: Alignment.center,
                child: Text(
                  '$index',
                  style: tabularStyle(
                    theme.textTheme.labelSmall?.copyWith(
                      color: selected
                          ? cs.onPrimaryContainer
                          : (s.ongoing ? cs.onPrimary : cs.onSecondaryContainer),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${_clock(s.arrivedAt)}'
                      '${s.ongoing ? ' – 至今' : ' – ${_clock(s.leftAt!)}'}',
                      style: tabularStyle(
                        theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _dur(s.durationSec),
                style: tabularStyle(
                  theme.textTheme.labelMedium?.copyWith(
                    color: s.ongoing ? cs.primary : cs.outline,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _km(double m) =>
      m < 1000 ? '${m.round()} 米' : '${(m / 1000).toStringAsFixed(1)} 公里';

  String _dur(int sec) {
    if (sec < 60) return '不足 1 分钟';
    final m = sec ~/ 60;
    if (m < 60) return '$m 分钟';
    final h = m ~/ 60;
    final rest = m % 60;
    return rest == 0 ? '$h 小时' : '$h 小时 $rest 分钟';
  }

  String _clock(double? ts) {
    if (ts == null || ts <= 0) return '—';
    final d = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.hour)}:${two(d.minute)}';
  }

  Widget _card(
    ColorScheme cs, {
    required Widget child,
    Key? key,
    EdgeInsetsGeometry padding = const EdgeInsets.all(Spacing.cardPad),
  }) => LiquidGlassCard(key: key, padding: padding, child: child);
}

/// 自绘足迹点位画布（无底图降级模式）：绘制序号足迹标记、选中高亮与停留气泡（不画连续折线）。
class _FootprintPainter extends CustomPainter {
  _FootprintPainter({
    required this.side,
    required this.replayPosition,
    required this.pinColor,
    required this.stayColor,
    required this.gridColor,
    required this.labelColor,
    required this.bgLabel,
    this.zoomScale = 1.0,
    this.motionOn = true,
  });

  final PeerTrackSide side;
  final ReplayPoint? replayPosition;
  final Color pinColor;
  final Color stayColor;
  final Color gridColor;
  final Color labelColor;
  final Color bgLabel;
  final double zoomScale;
  final bool motionOn;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = gridColor.withValues(alpha: 0.30)
      ..strokeWidth = 0.6;
    for (var i = 1; i < 4; i++) {
      final x = size.width * i / 4;
      final y = size.height * i / 4;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }

    final runs = trackPresentation(side).runs;
    final pts = [
      ...trackPresentation(side).singles,
      for (final run in runs) ...run,
    ];
    final mapper = TrackCanvasMapper(
      points: pts,
      stays: side.stays,
      size: size,
    );
    if (!mapper.valid) return;

    final spans = trackPolylineSpans(side);
    for (final line in spans) {
      final path = Path();
      final a = mapper.toOffset(line.points.first.lat, line.points.first.lng);
      path.moveTo(a.dx, a.dy);
      for (final point in line.points.skip(1)) {
        final p = mapper.toOffset(point.lat, point.lng);
        path.lineTo(p.dx, p.dy);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = line.color(pinColor)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    final mapMarkers = trackMapMarkers(side);
    if (!side.isStreet && spans.isEmpty && mapMarkers.length >= 2) {
      final ordered = [...mapMarkers]
        ..sort((a, b) => a.point.ts.compareTo(b.point.ts));
      final dashPaint = Paint()
        ..color = pinColor.withValues(alpha: 0.72)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.6
        ..strokeCap = StrokeCap.round;
      for (var i = 0; i < ordered.length - 1; i++) {
        final p0 = mapper.toOffset(ordered[i].point.lat, ordered[i].point.lng);
        final p1 = mapper.toOffset(
          ordered[i + 1].point.lat,
          ordered[i + 1].point.lng,
        );
        final dist = (p1 - p0).distance;
        if (dist <= 0) continue;
        final dir = (p1 - p0) / dist;
        var pos = 0.0;
        while (pos < dist) {
          final end = math.min(pos + 6.0, dist);
          canvas.drawLine(p0 + dir * pos, p0 + dir * end, dashPaint);
          pos = end + 5.0;
        }
      }
    }

    final rawTrackPoints = [
      for (final marker in mapMarkers)
        mapper.toOffset(marker.point.lat, marker.point.lng),
    ];
    final clusteredTrack = computeZoomClusterPositions(
      rawTrackPoints,
      zoom: zoomScale,
      motionOn: motionOn,
    );
    for (final pt in clusteredTrack) {
      canvas.drawCircle(
        pt.position,
        6.5 * pt.scale,
        Paint()..color = bgLabel,
      );
      canvas.drawCircle(
        pt.position,
        4.5 * pt.scale,
        Paint()..color = pinColor,
      );
    }

    final rawStayPoints = [
      for (final s in side.stays) mapper.toOffset(s.lat, s.lng),
    ];
    final clusteredStays = computeZoomClusterPositions(
      rawStayPoints,
      zoom: zoomScale,
      motionOn: motionOn,
    );
    for (final pt in clusteredStays) {
      canvas.drawCircle(
        pt.position,
        7.5 * pt.scale,
        Paint()..color = bgLabel,
      );
      canvas.drawCircle(
        pt.position,
        5.5 * pt.scale,
        Paint()..color = stayColor,
      );
    }
    final labelStyle = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      color: labelColor,
    );
    final placements = layoutStayLabels(
      stays: side.stays,
      mapper: mapper,
      size: size,
      textStyle: labelStyle,
    );
    final maxLabelW = math.max(48.0, size.width * 0.38);
    for (var idx = 0; idx < placements.length; idx++) {
      final item = placements[idx];
      final alpha = mapLabelOpacity(idx, zoomScale, motionOn: motionOn);
      if (alpha <= 0.02) continue;
      final rrect = RRect.fromRectAndRadius(
        item.rect,
        const Radius.circular(8),
      );
      canvas.drawRRect(
        rrect,
        Paint()..color = bgLabel.withValues(alpha: 0.90 * alpha),
      );
      canvas.drawRRect(
        rrect,
        Paint()
          ..color = stayColor.withValues(alpha: 0.55 * alpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0,
      );
      final tp = TextPainter(
        text: TextSpan(
          text: item.text,
          style: labelStyle.copyWith(color: labelColor.withValues(alpha: alpha)),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: maxLabelW);
      tp.paint(canvas, Offset(item.rect.left + 7, item.rect.top + 3));
    }
    final replay = replayPosition;
    if (replay != null) {
      final p = mapper.toOffset(replay.lat, replay.lng);
      canvas.drawCircle(p, 8, Paint()..color = bgLabel);
      canvas.drawCircle(p, 6, Paint()..color = pinColor);
    }
  }

  @override
  bool shouldRepaint(covariant _FootprintPainter old) =>
      old.replayPosition != replayPosition ||
      old.side != side ||
      old.pinColor != pinColor ||
      old.bgLabel != bgLabel ||
      old.zoomScale != zoomScale ||
      old.motionOn != motionOn;
}
