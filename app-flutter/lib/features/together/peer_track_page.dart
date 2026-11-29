/// 2.8.7 全量施工令 · 轨迹页（照原型：示意画布 + 悬浮液态玻璃回放条 + 停留点列表）。
///
/// 三条红线：
/// · **不接商业地图 SDK**：点列按余弦修正等比例投影自绘到画布（无底图、无瓦片）；
/// · street 档不画折线、不显示精确距离，只摆网格化停留点并明示「仅街区」；
/// · off / 停用 → 整页关闭态（原型「定位报备已关闭」形态），不画假线。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/peer/peer_permissions.dart' show networkIconFor;
import '../../core/peer/peer_report_api.dart' show PeerEventItem, fetchPeerEvents;
import '../../core/peer/peer_report_data.dart' show PeerReport, fetchPeerReport;
import '../../core/peer/peer_track_data.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/empty_view.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/progress.dart';
import 'amap_track_map.dart';
import 'track_replay.dart';

/// 等比例余弦修正画布投影（支持 2~3 点、共线点、全天数百点与 street 仅停留点模式）。
class TrackCanvasMapper {
  TrackCanvasMapper({
    required List<PeerTrackPoint> points,
    required List<PeerTrackStay> stays,
    required Size size,
    EdgeInsets padding = const EdgeInsets.fromLTRB(20, 46, 20, 36),
  }) : _size = size {
    final coords = <(double, double)>[
      for (final p in points) (p.lat, p.lng),
      if (points.isEmpty)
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

    // 最小跨度兜底（≈11m），避免共线或紧邻 2~3 点拉满边界变形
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

/// 停留点气泡排版结果（供自绘与单测断言）。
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

/// 停留点紧凑时长（降级标签用）。
String formatStayShortDuration(int sec) {
  if (sec < 60) return '<1分钟';
  final m = sec ~/ 60;
  if (m < 60) return '$m分钟';
  final h = m ~/ 60;
  final rest = m % 60;
  return rest == 0 ? '$h小时' : '$h小时$rest分';
}

/// 气泡防重叠排版：依次尝试上/下/右/左槽位；名称重叠时降级为仅时长，仍重叠则跳过。
List<StayLabelPlacement> layoutStayLabels({
  required List<PeerTrackStay> stays,
  required TrackCanvasMapper mapper,
  required Size size,
  TextStyle textStyle = const TextStyle(fontSize: 10, fontWeight: FontWeight.w600),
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
      Offset(anchor.dx - w / 2, anchor.dy - h - 9), // 上方
      Offset(anchor.dx - w / 2, anchor.dy + 9), // 下方
      Offset(anchor.dx + 9, anchor.dy - h / 2), // 右侧
      Offset(anchor.dx - w - 9, anchor.dy - h / 2), // 左侧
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
      placed.add(StayLabelPlacement(
        stay: s,
        text: full,
        rect: fullRect,
        anchor: anchor,
        degradedToDuration: false,
      ));
      continue;
    }
    final dur = formatStayShortDuration(s.durationSec);
    final durRect = tryPlace(anchor, dur);
    if (durRect != null) {
      occupied.add(durRect);
      placed.add(StayLabelPlacement(
        stay: s,
        text: dur,
        rect: durRect,
        anchor: anchor,
        degradedToDuration: true,
      ));
    }
  }
  return placed;
}

/// 轨迹页选日窗口：今天往前 14 天（含今天共 15 天，与后端留存 15 天对齐）。
const int trackDateWindowDays = 14;

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

String _isoOf(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 选日是否可选（纯函数，供单测与日历边界共用）。
///
/// [iso] 为目标日 `yyyy-MM-dd`；[today] 可注入以便测试。未来日期与窗口外都不可选。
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

  /// 全屏态变化回调（壳层据此隐藏 AppBar / 底栏 / FAB）。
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

  /// 视角：true = 看对方，false = 看我。
  bool _peerView = true;

  /// 选中的日期（空 = 今天；只允许 15 天保留期内）。
  String _date = '';

  /// 回放时刻（unix 秒，ValueNotifier 驱动：拖动/60x 播放只局部重绘画布与浮条）。
  final ValueNotifier<double?> _tNotifier = ValueNotifier<double?>(null);
  Timer? _timer;
  bool _playing = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(_load);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _tNotifier.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final dio = await ref.read(api.dioProvider.future);
      final data = await fetchPeerTrack(dio, date: _date);
      List<PeerEventItem> events = const [];
      try {
        final day = await fetchPeerEvents(dio, date: _date);
        events = day.events;
      } catch (_) {
        // 事件流拿不到只影响回放读数，不影响轨迹本身
      }
      PeerReport? report;
      try {
        report = await fetchPeerReport(dio, date: _date);
      } catch (_) {
        // 状态摘要非必需，拉不到时仍正常展示轨迹并走点列/围栏地名
      }
      if (!mounted) return;
      _timer?.cancel();
      _tNotifier.value = null;
      setState(() {
        _data = data;
        _report = report;
        _events = events;
        _error = null;
        _loading = false;
        _playing = false;
        _cachedSide = null;        // 数据变了：重建解析后的 side
        _selectedStayIndex = null; // 换日/刷新后旧选中无效
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = api.errorDetail(e);
        _loading = false;
      });
    }
  }

  /// 全屏态（地图占满整页；仍在同一棵树上，靠 GlobalKey 保 State 与原生相机）。
  bool _fullscreen = false;

  /// 选中的停留点（进出全屏保留；换人/换日/重载时清空）。
  int? _selectedStayIndex;

  /// 地图固定 GlobalKey：小窗与全屏必须是同一个 State，否则必重建相机。
  final GlobalKey _mapKey = GlobalKey(debugLabel: 'peer-track-amap');

  /// 缓存解析后的 side：只在 _load() 完成与切人/切日时重算。
  /// 原 getter 每次 build 都新建实例（未重写 ==），导致每次 setState 都可能
  /// 触发原生 setTrackData → recenterCamera，把用户视角重置。
  PeerTrackSide? _cachedSide;

  PeerTrackSide get _side => _cachedSide ?? _recomputeSide();

  PeerTrackSide _recomputeSide() {
    _cachedSide = _resolveSide();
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

  void _togglePlay() {
    final points = _side.effectivePoints;
    if (points.length < 2) return;
    if (_playing) {
      _timer?.cancel();
      setState(() => _playing = false);
      return;
    }
    setState(() {
      _playing = true;
      final cur = _tNotifier.value;
      if (cur == null || cur >= points.last.ts) {
        _tNotifier.value = points.first.ts;
      }
    });
    // 60x 丝滑推进：33ms 一帧推进 2 秒，肉眼跟手不卡顿
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(milliseconds: 33), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      final cur = _tNotifier.value ?? points.first.ts;
      final next = cur + 2.0;
      if (next >= points.last.ts) {
        _tNotifier.value = points.last.ts;
        setState(() => _playing = false);
        t.cancel();
      } else {
        _tNotifier.value = next;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final side = _side;
    final hasReplay =
        _data != null && !side.hidden && side.effectivePoints.length >= 2;
    final topInset = widget.embedded ? ShellChromeScope.topInsetOf(context) : 0.0;
    if (_fullscreen) {
      // 全屏态：仍在同一棵树上换布局（绝不用 Navigator/Dialog 新建第二份地图）
      final full = Scaffold(
        backgroundColor: cs.surface,
        body: _fullscreenBody(theme, cs, side, hasReplay),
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
              detail: '轨迹拉不到：${_error ?? api.genericErrorText}',
              onRetry: _load,
            )
          else if (side.hidden)
            _closedCard(theme, cs, side)
          else if (side.isStreet && side.stays.isEmpty)
            _card(
              cs,
              child: const AppEmptyView(
                icon: AppIcons.locationOff,
                title: '这一天没有轨迹记录',
                hint: '仅街区共享时只显示停留点，不保留精确轨迹',
                padding: EdgeInsets.symmetric(vertical: 24),
              ),
            )
          else if (side.effectivePoints.isEmpty && side.stays.isEmpty)
            _card(
              cs,
              child: const AppEmptyView(
                icon: AppIcons.track,
                title: '这一天没有轨迹记录',
                hint: '不开定位或当天没走动，都不会画线',
                padding: EdgeInsets.symmetric(vertical: 24),
              ),
            )
          else ...[
            _canvasCard(theme, cs, side),
            const SizedBox(height: 12),
            if (hasReplay) ...[
              _replayBar(theme, cs, side),
              const SizedBox(height: 12),
            ],
            _staysCard(theme, cs, side),
          ],
        ],
      ),
    );
    final shell = widget.embedded
        ? body
        : Scaffold(
            appBar: AppBar(title: const Text('今日轨迹')),
            body: body,
          );
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, _) {},
      child: shell,
    );
  }


  /// 按钮上显示的日期文案：今天显示「今天」，其余显示「M月D日」。
  String _dateLabel() {
    if (_date.isEmpty) return '今天';
    final d = DateTime.tryParse(_date);
    if (d == null) return '今天';
    return '${d.month}月${d.day}日';
  }

  /// 是否为「自定义日」（既不是今天也不是昨天）——用于按钮高亮。
  bool get _isCustomDate => _date.isNotEmpty && _date != _yesterday();

  /// 打开日历选日。范围 = 近 15 天；今天映射回 `''`（现有口径一字不改），
  /// 昨天映射回昨天胶囊同值；其余直接写 ISO。
  Future<void> _pickDate() async {
    final now = _dateOnly(DateTime.now());
    final first = now.subtract(const Duration(days: trackDateWindowDays));
    final initial = _date.isEmpty ? now : (DateTime.tryParse(_date) ?? now);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isBefore(first) ? first : (initial.isAfter(now) ? now : initial),
      firstDate: first,
      lastDate: now,
      helpText: '选择日期（近 15 天）',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked == null || !mounted) return;
    final iso = _isoOf(picked);
    if (!trackDateSelectable(iso)) return; // 双保险：日历已限范围，这里再挡一次
    final mapped = iso == _isoOf(now) ? '' : iso;
    if (mapped == _date) return;
    setState(() {
      _date = mapped;
      // 与切胶囊同口径：清解析缓存 / 停留选中 / 回放状态，再 _load()
      _cachedSide = null;
      _selectedStayIndex = null;
      _playing = false;
      _tNotifier.value = null;
      _timer?.cancel();
    });
    _load();
  }

  Widget _topBar(ThemeData theme, ColorScheme cs) {
    final y = _yesterday();
    return Row(children: [
      LiquidPillSegmented<bool>(
        key: const Key('track-side-toggle'),
        selected: _peerView,
        segments: const [
          LiquidPillSegment(value: true, label: 'TA'),
          LiquidPillSegment(value: false, label: '我'),
        ],
        onChanged: (v) => setState(() {
          _peerView = v;
          _tNotifier.value = null;
          _timer?.cancel();
          _playing = false;
          _cachedSide = null;
          _selectedStayIndex = null;
        }),
      ),
      const SizedBox(width: 8),
      // 日历选日入口：显示当前所选日期，自定义日高亮（零新增背景模糊）
      _dateChip(theme, cs),
      const SizedBox(width: 6),
      Expanded(
        child: Align(
          alignment: Alignment.centerRight,
          child: LiquidPillSegmented<String>(
            // 自定义日不落进任何胶囊（否则会错亮「昨天」）
            selected: _date.isEmpty ? '' : (_date == y ? y : '__custom__'),
            segments: [
              const LiquidPillSegment(
                key: Key('track-date-today'),
                value: '',
                label: '今天',
              ),
              LiquidPillSegment(
                key: const Key('track-date-yesterday'),
                value: y,
                label: '昨天',
              ),
            ],
            onChanged: (v) {
              if (_date == v) return;
              setState(() {
                _date = v;
                _cachedSide = null;
                _selectedStayIndex = null;
              });
              _load();
            },
          ),
        ),
      ),
    ]);
  }

  String _yesterday() {
    final d = DateTime.now().subtract(const Duration(days: 1));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  Widget _closedCard(ThemeData theme, ColorScheme cs, PeerTrackSide side) => _card(
        cs,
        key: const Key('track-closed'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
            side.halted.isPaused
                ? '已暂停报备 · 看不到这一天的轨迹'
                : '定位报备已关闭',
            style: theme.textTheme.titleSmall
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            side.halted.isPaused
                ? '对方暂停期间不采集，恢复后也不补报这段。'
                : '位置与轨迹共享关闭时不显示任何轨迹，也不保留历史。',
            style: theme.textTheme.bodySmall?.copyWith(color: cs.outline),
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(
            key: const Key('track-go-settings'),
            onPressed: () => context.push('/settings/peer-share'),
            child: const Text('去设置'),
          ),
        ]),
      );

  /// 公共地图子树：小窗与全屏**共用同一个 GlobalKey 与同一套手势栈**。
  /// 进出全屏只是布局重排（同一棵树），不 dispose/create，原生相机与
  /// 自绘降级的变换矩阵都保留。
  Widget _buildMapWidget(ColorScheme cs, PeerTrackSide side,
      {required double bottomOverlayInset}) {
    return ValueListenableBuilder<double?>(
      valueListenable: _tNotifier,
      builder: (context, t, _) {
        final reading = t == null ? null : pointAt(side.effectivePoints, t);
        return AmapTrackMapWidget(
          key: _mapKey,
          side: side,
          replayLat: reading?.lat,
          replayLng: reading?.lng,
          pathColor: cs.primary,
          bottomOverlayInset: bottomOverlayInset,
          fallbackBuilder: (ctx) => CustomPaint(
            key: const Key('track-canvas'),
            painter: _TrackPainter(
              side: side,
              pathColor: cs.primary,
              driveColor: cs.tertiary,
              stayColor: cs.secondary,
              gridColor: cs.outlineVariant,
              reading: reading,
              labelColor: cs.onSurface,
              bgLabel: cs.surface,
              brightness: Theme.of(ctx).brightness,
            ),
          ),
        );
      },
    );
  }

  /// 与「回到轨迹」同套胶囊的图标钮（纯 Container+BoxDecoration，不使用背景模糊滤镜）。
  /// 日历选日胶囊：显示当前所选日期；自定义日高亮。
  /// 与 `_mapPillIconButton` 同一视觉语言（纯 Container + Material/InkWell，
  /// 不引入背景模糊滤镜，模糊白名单文件集合保持不变）。
  Widget _dateChip(ThemeData theme, ColorScheme cs) {
    final selected = _isCustomDate;
    final fg = selected ? cs.primary : cs.onSurface;
    return Container(
      decoration: BoxDecoration(
        color: selected
            ? cs.primary.withValues(alpha: theme.brightness == Brightness.dark ? 0.22 : 0.12)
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
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.calendar_today_rounded, size: 13, color: fg),
              const SizedBox(width: 5),
              Text(
                _dateLabel(),
                style: theme.textTheme.labelMedium?.copyWith(color: fg),
              ),
            ]),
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
          color: cs.outline.withValues(alpha: 0.30),
          width: 0.9,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.14),
            blurRadius: 10,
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

  Widget _legendItem(ThemeData theme, ColorScheme cs, Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(width: 12, height: 2.5, color: color),
        const SizedBox(width: 4),
        Text(
          label,
          style: theme.textTheme.labelSmall
              ?.copyWith(color: cs.outline, fontSize: 10),
        ),
      ],
    );
  }

  Widget _legendPill(ThemeData theme, ColorScheme cs, PeerTrackSide side) {
    final useTransport = side.transportSegments.isNotEmpty;
    return Container(
      key: const Key('track-legend-pill'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: cs.surface.withValues(alpha: 0.88),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: useTransport
            ? [
                _legendItem(
                  theme,
                  cs,
                  transportModeColor('walk', theme.brightness),
                  '步行',
                ),
                const SizedBox(width: 8),
                _legendItem(
                  theme,
                  cs,
                  transportModeColor('bike', theme.brightness),
                  '骑行',
                ),
                const SizedBox(width: 8),
                _legendItem(
                  theme,
                  cs,
                  transportModeColor('car', theme.brightness),
                  '驾车',
                ),
              ]
            : [
                _legendItem(theme, cs, cs.primary, '步行/静止'),
                const SizedBox(width: 8),
                _legendItem(theme, cs, cs.tertiary, '驾车/通勤'),
              ],
      ),
    );
  }

  /// 全屏态：地图占满整页；顶部悬浮条（TA/我 + 收起）、紧凑 HUD、图例与底部回放条；
  /// 停留列表与其他卡片隐藏（零新增背景模糊滤镜）。
  Widget _fullscreenBody(
      ThemeData theme, ColorScheme cs, PeerTrackSide side, bool hasReplay) {
    final pad = MediaQuery.paddingOf(context);
    final overlayBottom = hasReplay ? (pad.bottom + 128.0) : (pad.bottom + 16.0);
    final ready = !side.hidden && side.effectivePoints.isNotEmpty;
    final summaryText = (!side.isStreet &&
            side.transportSummary != null &&
            !side.transportSummary!.isEmpty)
        ? side.transportSummary!.formatTransportSummaryZh()
        : '';
    return Stack(
      children: [
        Positioned.fill(
          child: ready
              ? _buildMapWidget(cs, side, bottomOverlayInset: overlayBottom)
              : Container(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
                  alignment: Alignment.center,
                  child: side.hidden
                      ? _closedCard(theme, cs, side)
                      : AppEmptyView(
                          icon: AppIcons.track,
                          title: '这一天没有轨迹记录',
                          hint: '可切回小窗或换一天',
                          padding: const EdgeInsets.symmetric(vertical: 24),
                        ),
                ),
        ),
        Positioned(
          top: pad.top + 8,
          left: 12,
          right: 12,
          child: Row(children: [
            LiquidPillSegmented<bool>(
              key: const Key('track-side-toggle'),
              selected: _peerView,
              segments: const [
                LiquidPillSegment(value: true, label: 'TA'),
                LiquidPillSegment(value: false, label: '我'),
              ],
              onChanged: (v) => setState(() {
                _peerView = v;
                _tNotifier.value = null;
                _timer?.cancel();
                _playing = false;
                _cachedSide = null;
                _selectedStayIndex = null;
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
          ]),
        ),
        if (!side.hidden && side.hasTrack)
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
                  Text(
                    side.isStreet ? '仅街区（不画折线）' : '当日路线',
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (side.effectiveDistanceM != null) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        summaryText.isEmpty
                            ? '已移动 ${_km(side.effectiveDistanceM!)}'
                            : '已移动 ${_km(side.effectiveDistanceM!)} · $summaryText',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: tabularStyle(
                          theme.textTheme.labelSmall
                              ?.copyWith(color: cs.outline),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        if (ready && !side.isStreet && side.effectivePoints.length >= 2)
          Positioned(
            bottom: overlayBottom,
            left: 12,
            child: _legendPill(theme, cs, side),
          ),
        if (hasReplay)
          Positioned(
            left: 12,
            right: 12,
            bottom: pad.bottom + 12,
            child: _replayBar(theme, cs, side),
          ),
      ],
    );
  }

  Widget _canvasCard(ThemeData theme, ColorScheme cs, PeerTrackSide side) {
    return _card(
      cs,
      padding: const EdgeInsets.all(10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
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
                // 全屏入口（右上角，HUD 条下方，不挡轨迹与停留点）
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
                // 顶部悬浮 HUD 条（原型一致：实时位置状态 + 里程）
                Positioned(
                  top: 8,
                  left: 8,
                  right: 8,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: cs.surface.withValues(alpha: 0.88),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: cs.outlineVariant.withValues(alpha: 0.55),
                      ),
                    ),
                    child: Row(children: [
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
                              ? '仅街区（不画折线）'
                              : (side.stays.isNotEmpty
                                  ? side.stays.last.displayName
                                  : '当日路线'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (side.effectiveDistanceM != null) ...[
                        const SizedBox(width: 8),
                        Text(
                          '已移动 ${_km(side.effectiveDistanceM!)}',
                          style: tabularStyle(
                            theme.textTheme.labelSmall
                                ?.copyWith(color: cs.outline),
                          ),
                        ),
                      ],
                    ]),
                  ),
                ),
                // 左下角图例小胶囊
                if (!side.isStreet && side.effectivePoints.length >= 2)
                  Positioned(
                    bottom: 8,
                    left: 8,
                    child: _legendPill(theme, cs, side),
                  ),
              ],
            ),
          ),
        ),
        if (side.isStreet)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 2),
            child: Text('仅街区共享：只给停留点，不给精确路线与距离',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.outline)),
          ),
        if (side.stays.isNotEmpty) ...[
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              for (final s in side.stays.take(6))
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(
                    '${s.displayName} · ${_dur(s.durationSec)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tabularStyle(theme.textTheme.labelSmall),
                  ),
                ),
            ]),
          ),
        ],
      ]),
    );
  }

  Widget _replayBar(ThemeData theme, ColorScheme cs, PeerTrackSide side) {
    final points = side.effectivePoints;
    final nets = _netRecords();
    final batteries = _batteryReadings();
    return ValueListenableBuilder<double?>(
      valueListenable: _tNotifier,
      builder: (context, rawT, _) {
        final t = rawT ?? points.first.ts;
        final net = netAt(nets, t);
        final batt = batteryAt(batteries, t);
        final speed = speedKmhAt(points, t);
        return LiquidGlassCard(
          key: const Key('track-replay'),
          radius: kGlassSheetRadius,
          padding: const EdgeInsets.fromLTRB(12, 10, 14, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                IconButton.filledTonal(
                  key: const Key('track-play'),
                  onPressed: _togglePlay,
                  icon: Icon(_playing
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded),
                ),
                const SizedBox(width: Spacing.xs),
                Expanded(
                  child: Slider(
                    key: const Key('track-slider'),
                    value: replayProgress(points, t),
                    onChanged: (v) {
                      _timer?.cancel();
                      if (_playing) setState(() => _playing = false);
                      _tNotifier.value = timeAtProgress(points, v);
                    },
                  ),
                ),
                const SizedBox(width: Spacing.xs),
                Text(
                  _clock(t),
                  style: AppType.numeric(
                    theme,
                    base: theme.textTheme.labelLarge?.copyWith(
                      color: cs.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ]),
              const SizedBox(height: Spacing.xs),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _readout(theme, cs, '速度',
                      speed == null ? '—' : '${speed.toStringAsFixed(0)} km/h'),
                  Flexible(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (net != null) ...[
                          Icon(networkIconFor(net.net),
                              size: 13, color: cs.outline),
                          const SizedBox(width: Spacing.xs),
                        ],
                        Flexible(
                          child: _readout(theme, cs, '网络', net?.label ?? '—'),
                        ),
                      ],
                    ),
                  ),
                  _readout(theme, cs, '电量', batt == null ? '—' : '$batt%'),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _readout(ThemeData theme, ColorScheme cs, String label, String value) =>
      Row(mainAxisSize: MainAxisSize.min, children: [
        Text('$label ',
            style: theme.textTheme.labelSmall?.copyWith(color: cs.outline)),
        Flexible(
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.numeric(
              theme,
              base: theme.textTheme.labelSmall
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ),
      ]);

  Widget _staysCard(ThemeData theme, ColorScheme cs, PeerTrackSide side) {
    if (side.stays.isEmpty) {
      return _card(
        cs,
        child: Text('这一天没有停留点（停留不足 5 分钟不单独记）',
            style: theme.textTheme.bodySmall?.copyWith(color: cs.outline)),
      );
    }
    return _card(
      cs,
      key: const Key('track-stays'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Text('停留点与通勤节点', style: AppType.title(theme)),
          const Spacer(),
          Text('点击定位到时间轴', style: AppType.caption(theme)),
        ]),
        const SizedBox(height: Spacing.sm),
        for (var i = 0; i < side.stays.length; i++) ...[
          if (i > 0)
            Divider(
              height: 1,
              color: cs.outlineVariant.withValues(alpha: 0.45),
            ),
          _stayRow(theme, cs, side.stays[i], i + 1),
        ],
      ]),
    );
  }

  Widget _stayRow(
      ThemeData theme, ColorScheme cs, PeerTrackStay s, int index) {
    final selected = _selectedStayIndex == index - 1;
    return InkWell(
      key: Key('track-stay-selected-${index - 1}'),
      borderRadius: BorderRadius.circular(AppRadius.small),
      onTap: () {
        _timer?.cancel();
        setState(() {
          if (_playing) _playing = false;
          _selectedStayIndex = index - 1;   // 进出全屏保留选中
        });
        _tNotifier.value = s.arrivedAt;
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: AppTouch.minTarget),
        child: Padding(
          padding: const EdgeInsets.symmetric(
              vertical: Spacing.sm, horizontal: Spacing.xs),
          child: Row(children: [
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
                  color: s.ongoing ? cs.onPrimary : cs.onSecondaryContainer,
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
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  '${_clock(s.arrivedAt)}'
                  '${s.ongoing ? ' – 至今' : ' – ${_clock(s.leftAt!)}'}',
                  style: tabularStyle(
                    theme.textTheme.labelSmall?.copyWith(color: cs.outline),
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
        ]),
        ),
      ),
    );
  }

  List<PeerNetRecord> _netRecords() {
    final out = <PeerNetRecord>[];
    for (final e in _events) {
      if (e.mine != !_peerView) continue;   // 与 sideEvents 同口径：只取当前选中一侧
      if (e.type != 'state.net') continue;
      final p = e.payload;
      out.add(PeerNetRecord(
        ts: e.ts,
        net: (p['net'] ?? '').toString(),
        ssid: (p['ssid'] ?? '').toString(),
      ));
    }
    out.sort((a, b) => a.ts.compareTo(b.ts));
    return out;
  }

  List<BatteryReading> _batteryReadings() {
    final out = <BatteryReading>[];
    for (final e in _events) {
      if (e.mine != !_peerView) continue;   // 同上：回放条电量不得混入另一侧
      if (e.type != 'state.battery') continue;
      final level = (e.payload['level'] as num?)?.toInt();
      if (level == null) continue;
      out.add(BatteryReading(ts: e.ts, level: level));
    }
    out.sort((a, b) => a.ts.compareTo(b.ts));
    return out;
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
  }) =>
      LiquidGlassCard(key: key, padding: padding, child: child);
}

/// 示意画布：无底图，支持等比例投影、亚像素抽稀与气泡防重叠降级。
class _TrackPainter extends CustomPainter {
  _TrackPainter({
    required this.side,
    required this.pathColor,
    required this.driveColor,
    required this.stayColor,
    required this.gridColor,
    required this.labelColor,
    required this.bgLabel,
    this.brightness = Brightness.light,
    this.reading,
  });

  final PeerTrackSide side;
  final Color pathColor;
  final Color driveColor;
  final Color stayColor;
  final Color gridColor;
  final Color labelColor;
  final Color bgLabel;
  final Brightness brightness;
  final ReplayPoint? reading;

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

    final pts = side.effectivePoints;
    final mapper = TrackCanvasMapper(
      points: pts,
      stays: side.stays,
      size: size,
    );
    if (!mapper.valid) return;

    // 折线：有交通分档时按三色实线分段绘，缺省回退老版步行实线/驾车虚线
    if (!side.isStreet && pts.length >= 2) {
      if (side.transportSegments.isNotEmpty) {
        for (final seg in side.transportSegments) {
          final slice = sliceSegmentPoints(pts, seg);
          if (slice.length < 2) continue;
          final segPath = Path();
          var prevPx = mapper.toOffset(slice.first.lat, slice.first.lng);
          segPath.moveTo(prevPx.dx, prevPx.dy);
          for (var i = 1; i < slice.length; i++) {
            final curPx = mapper.toOffset(slice[i].lat, slice[i].lng);
            final isLast = i == slice.length - 1;
            if (!isLast && (curPx - prevPx).distanceSquared < 1.5) {
              continue;
            }
            segPath.lineTo(curPx.dx, curPx.dy);
            prevPx = curPx;
          }
          canvas.drawPath(
            segPath,
            Paint()
              ..color = transportModeColor(seg.transport, brightness)
              ..strokeWidth = 3.0
              ..style = PaintingStyle.stroke
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round,
          );
        }
      } else {
        final solidPath = Path();
        final drivePaint = Paint()
          ..color = driveColor
          ..strokeWidth = 2.8
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round;

        var prevPt = pts.first;
        var prevPx = mapper.toOffset(prevPt.lat, prevPt.lng);
        for (var i = 1; i < pts.length; i++) {
          final curPt = pts[i];
          final curPx = mapper.toOffset(curPt.lat, curPt.lng);
          final isLast = i == pts.length - 1;
          if (!isLast && (curPx - prevPx).distanceSquared < 1.5) {
            continue;
          }
          if (_driveBetween(prevPt.ts, curPt.ts)) {
            _dashLine(canvas, prevPx, curPx, drivePaint);
          } else {
            solidPath.moveTo(prevPx.dx, prevPx.dy);
            solidPath.lineTo(curPx.dx, curPx.dy);
          }
          prevPt = curPt;
          prevPx = curPx;
        }
        canvas.drawPath(
          solidPath,
          Paint()
            ..color = pathColor
            ..strokeWidth = 3.0
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round,
        );
      }

      final firstPx = mapper.toOffset(pts.first.lat, pts.first.lng);
      final lastPx = mapper.toOffset(pts.last.lat, pts.last.lng);
      canvas.drawCircle(firstPx, 6, Paint()..color = bgLabel);
      _dot(canvas, firstPx, pathColor, 4.5);
      canvas.drawCircle(lastPx, 6.5, Paint()..color = bgLabel);
      _dot(canvas, lastPx, pathColor.withValues(alpha: 0.72), 4.5);
    }

    // 停留点圆点 + 防重叠气泡
    for (final s in side.stays) {
      final p = mapper.toOffset(s.lat, s.lng);
      canvas.drawCircle(p, 7.5, Paint()..color = bgLabel);
      _dot(canvas, p, stayColor, 5.5);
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
    for (final item in placements) {
      final rrect = RRect.fromRectAndRadius(item.rect, const Radius.circular(8));
      canvas.drawRRect(
        rrect,
        Paint()..color = bgLabel.withValues(alpha: 0.90),
      );
      canvas.drawRRect(
        rrect,
        Paint()
          ..color = stayColor.withValues(alpha: 0.55)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0,
      );
      final tp = TextPainter(
        text: TextSpan(text: item.text, style: labelStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: maxLabelW);
      tp.paint(canvas, Offset(item.rect.left + 7, item.rect.top + 3));
    }

    // 回放光点
    final r = reading;
    if (r != null) {
      final p = mapper.toOffset(r.lat, r.lng);
      canvas.drawCircle(p, 11, Paint()..color = pathColor.withValues(alpha: 0.24));
      canvas.drawCircle(p, 7, Paint()..color = bgLabel);
      _dot(canvas, p, pathColor, 5);
    }
  }

  bool _driveBetween(double aTs, double bTs) {
    for (final s in side.effectiveSegments) {
      if (s.type == 'drive' && aTs >= s.startTs && bTs <= s.endTs) return true;
    }
    return false;
  }

  void _dot(Canvas canvas, Offset p, Color c, double r) =>
      canvas.drawCircle(p, r, Paint()..color = c);

  void _dashLine(Canvas canvas, Offset a, Offset b, Paint paint) {
    const dash = 6.0, gap = 4.0;
    final total = (b - a).distance;
    if (total <= 0) return;
    final dir = (b - a) / total;
    var d = 0.0;
    while (d < total) {
      final end = math.min(d + dash, total);
      canvas.drawLine(a + dir * d, a + dir * end, paint);
      d = end + gap;
    }
  }

  @override
  bool shouldRepaint(covariant _TrackPainter old) =>
      old.reading != reading ||
      old.side != side ||
      old.pathColor != pathColor ||
      old.bgLabel != bgLabel ||
      old.brightness != brightness;
}
