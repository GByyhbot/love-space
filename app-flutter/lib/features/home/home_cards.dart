/// 首页双卡（2.4.3 第 1、2 项）：历史上的今天 + 今年的我们。
///
/// 位置骨架（主人定案）：每日一句下方依次两卡； ListView 普通子组件，
/// 禁 overlay/毛玻璃 blur/手势层/AbsorbPointer——点击热区就是卡自身。
/// 取数并入首页既有加载流（provider 并行、失败静默→null 当无数据处理，
/// 不弹错不拖垮首页其他区块）；加载未完成先不渲染（无假卡闪烁），
/// 下拉刷新随首页 onRefresh 一并 invalidate。
/// 卡面家族：圆角 17 + outlineVariant 描边 + --shadow 双影（PostCard 同款）。
library;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/json_number.dart';
import '../../core/api/api_client.dart' show dioProvider, Record, readPayload, sessionScopeProvider;
import '../../core/chat/chat_models.dart' show ChatMedia;
import '../../core/theme/app_icons.dart';
import '../../core/theme/glass_theme.dart';
import '../../core/theme/glass_tokens.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/together/together_data.dart' show kindLabel;
import '../../core/ui/apple_ui.dart';
import '../../core/ui/liquid_glass.dart';
import '../chat/media_bubble_widgets.dart' show MediaImageView;

/// ── 数据模型 ─────────────────────────────────────────────────────────

/// GET /api/on-this-day 的年份分组（服务端已按年份倒序）。
class OnThisDayGroup {
  const OnThisDayGroup({
    required this.year,
    required this.isToday,
    required this.items,
  });

  final int year;
  final bool isToday;
  final List<Record> items;

  factory OnThisDayGroup.fromJson(Map<String, dynamic> j) => OnThisDayGroup(
        year: jsonNumber(j['year'])?.toInt() ?? 0,
        isToday: j['is_today'] == true,
        items: (j['items'] is List ? j['items'] as List : const [])
            .whereType<Map>()
            .where((e) => e['body'] == null || e['body'] is Map)
            .map((e) => Record.fromJson(e.cast<String, dynamic>()))
            .toList(),
      );
}

/// GET /api/yearbook 响应（统计全部服务端算好，App 只渲染不自算）。
class Yearbook {
  const Yearbook({
    required this.year,
    required this.isCurrent,
    required this.total,
    required this.photos,
    required this.moodDays,
    required this.wishesDone,
    required this.anniversaries,
    required this.moods,
    required this.activeDays,
    required this.streak,
    required this.interactions,
    required this.byKind,
    required this.bestMonth,
    required this.bestWeekday,
    required this.topKind,
    required this.moodTop,
    required this.words,
  });

  final int year;
  final bool isCurrent;
  final int total;
  final int photos;
  final int moodDays;
  final int wishesDone;
  final int anniversaries;
  final int moods;
  final int activeDays;
  final int streak;
  final int interactions;
  final Map<String, int> byKind;
  final Map<String, dynamic>? bestMonth;
  final Map<String, dynamic>? bestWeekday;
  final Map<String, dynamic>? topKind;
  final List<Map<String, dynamic>> moodTop;
  final List<Map<String, dynamic>> words;

  factory Yearbook.fromJson(Map<String, dynamic> j) => Yearbook(
        year: jsonNumber(j['year'])?.toInt() ?? 0,
        isCurrent: j['is_current'] == true,
        total: jsonNumber(j['total'])?.toInt() ?? 0,
        photos: jsonNumber(j['photos'])?.toInt() ?? 0,
        // 2.4.3 新字段：今年有 mood 记录的去重天数（「天心情」口径单一事实源）
        moodDays: jsonNumber(j['mood_days'])?.toInt() ?? 0,
        wishesDone: jsonNumber(j['wishes_done'])?.toInt() ?? 0,
        anniversaries: jsonNumber(j['anniversaries'])?.toInt() ?? 0,
        moods: jsonNumber(j['moods'])?.toInt() ?? 0,
        activeDays: jsonNumber(j['active_days'])?.toInt() ?? 0,
        streak: jsonNumber(j['streak'])?.toInt() ?? 0,
        interactions: jsonNumber(j['interactions'])?.toInt() ?? 0,
        byKind: (j['by_kind'] is Map ? j['by_kind'] as Map : const {})
            .cast<String, dynamic>()
            .map((k, v) => MapEntry(k, jsonNumber(v)?.toInt() ?? 0)),
        bestMonth: j['best_month'] is Map
            ? (j['best_month'] as Map).cast<String, dynamic>()
            : null,
        bestWeekday: j['best_weekday'] is Map
            ? (j['best_weekday'] as Map).cast<String, dynamic>()
            : null,
        topKind: j['top_kind'] is Map
            ? (j['top_kind'] as Map).cast<String, dynamic>()
            : null,
        moodTop: (j['mood_top'] is List ? j['mood_top'] as List : const [])
            .whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList(),
        words: (j['words'] is List ? j['words'] as List : const [])
            .whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList(),
      );
}

/// ── providers（失败静默：任何异常 → null，首页当作无数据处理） ────────

final onThisDayProvider = FutureProvider<List<OnThisDayGroup>?>((ref) async {
  ref.watch(sessionScopeProvider);
  try {
    final dio = await ref.watch(dioProvider.future);
    final r = await dio.get('/api/on-this-day');
    return readPayload<List>(r)
        .whereType<Map>()
        .map((e) => OnThisDayGroup.fromJson(e.cast<String, dynamic>()))
        .toList();
  } on DioException {
    return null;
  } catch (_) {
    return null;
  }
});

/// 3.8.6：按指定月-日（`MM-DD`，空/null 为今天）拉取「历史上的那一天」。
final onThisDayForProvider =
    FutureProvider.family<List<OnThisDayGroup>?, String?>((ref, md) async {
  ref.watch(sessionScopeProvider);
  if (md == null || md.isEmpty) {
    return ref.watch(onThisDayProvider.future);
  }
  try {
    final dio = await ref.watch(dioProvider.future);
    final r = await dio.get(
      '/api/on-this-day',
      queryParameters: {'date': md},
    );
    return readPayload<List>(r)
        .whereType<Map>()
        .map((e) => OnThisDayGroup.fromJson(e.cast<String, dynamic>()))
        .toList();
  } on DioException {
    return null;
  } catch (_) {
    return null;
  }
});

final yearbookProvider = FutureProvider<Yearbook?>((ref) async {
  ref.watch(sessionScopeProvider);
  try {
    final dio = await ref.watch(dioProvider.future);
    final r = await dio.get('/api/yearbook');
    return Yearbook.fromJson(readPayload<Map<String, dynamic>>(r));
  } on DioException {
    return null;
  } catch (_) {
    return null;
  }
});

/// 往年今日（排除 is_today 组）：首页卡的显隐判定与预览行都只用往年数据。
List<(OnThisDayGroup, Record)> pastTodayItems(List<OnThisDayGroup> groups) => [
      for (final g in groups)
        if (!g.isToday) for (final it in g.items) (g, it),
    ];

/// ── 卡面公共件 ───────────────────────────────────────────────────────

/// 卡面家族（Apple 分组容器：3.1 第一轮减重——regular 降为 thin 档，
/// 边框 alpha 与阴影随 thin spec 收减，「今年的我们」统计数字区不再压重框；
/// 影响页面：仅首页两卡 OnThisDayCard / YearbookCard，全仓唯二调用方）。
Widget homeCardShell(BuildContext context, {required Widget child, Key? tapKey,
    VoidCallback? onTap}) {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final dark = theme.brightness == Brightness.dark;
  final glass = GlassThemeExtension.of(context);
  final reduceTransparency = glass.effectiveReduceTransparency(context);
  const cardRadius = AppRadius.large;
  final br = BorderRadius.circular(cardRadius);
  final cardGrad = glass.roleSurfaceGradient(context, cs, GlassRole.content);
  return Container(
    decoration: BoxDecoration(
      color: cardGrad == null
          ? glass.roleFillColor(context, cs, GlassRole.content)
          : null,
      gradient: cardGrad,
      borderRadius: br,
      boxShadow: glass.roleShadows(GlassRole.content),
    ),
    foregroundDecoration: reduceTransparency
        ? null
        : BoxDecoration(
            borderRadius: br,
            gradient: glass.topSpecularSheen(GlassTier.thin, isLiquid: false),
          ),
    child: CustomPaint(
      foregroundPainter: LiquidGlassRimPainter(
        borderRadius: br,
        gradient: reduceTransparency
            ? null
            : glass.roleRimGradient(cs, GlassRole.content),
        solidColor: reduceTransparency ? glass.borderColor(cs) : null,
        contrastAlpha: dark
            ? GlassStrokeTokens.outerContrastDarkAlpha
            : GlassStrokeTokens.outerContrastLightAlpha,
        strokeWidth: GlassStrokeTokens.cardRimWidth,
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(
          cardRadius - GlassStrokeTokens.borderWidth,
        ),
        child: InkWell(
          key: tapKey,
          borderRadius: BorderRadius.circular(
            cardRadius - GlassStrokeTokens.borderWidth,
          ),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(Spacing.cardPad),
            child: child,
          ),
        ),
      ),
    ),
  );
}

/// 卡头一行：AppleIconBadge 圆角色底矢量图标 + 标题 + 右 chevron。
Widget cardHeader(
  BuildContext context,
  IconData icon,
  AppleIconTone tone,
  String title,
) {
  final theme = Theme.of(context);
  return Row(children: [
    AppleIconBadge(icon: icon, tone: tone, size: 28),
    const SizedBox(width: 10),
    Expanded(
      child: Text(title, style: AppType.title(theme)),
    ),
    Icon(AppIcons.chevronRight,
        size: 20, color: theme.colorScheme.outline),
  ]);
}

/// ── 第 1 项：历史上的今天卡 ──────────────────────────────────────────

class OnThisDayCard extends ConsumerWidget {
  const OnThisDayCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groups = ref.watch(onThisDayProvider).value;
    final previews = groups == null
        ? const <(OnThisDayGroup, Record)>[]
        : pastTodayItems(groups);
    final top = previews.take(2).toList(); // 年份近的在上（响应已倒序）
    return homeCardShell(
      context,
      tapKey: const Key('home-card-otd'),
      onTap: () => context.push('/on-this-day'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min, children: [
        cardHeader(context, Icons.history_rounded, AppleIconTone.amber, '那年今日'),
        const SizedBox(height: 10),
        if (top.isEmpty) const Text('今天还没有往年的记录，点开看看。'),
        for (var i = 0; i < top.length; i++) ...[
          _OtdPreviewRow(year: top[i].$1.year, record: top[i].$2),
          if (i < top.length - 1) const SizedBox(height: 8),
        ],
      ]),
    );
  }
}

class _OtdPreviewRow extends StatelessWidget {
  const _OtdPreviewRow({required this.year, required this.record});

  final int year;
  final Record record;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final images = record.media
        .whereType<Map>()
        .map((m) => ChatMedia.fromJson(m.cast<String, dynamic>()))
        .where((m) => m.mime.startsWith('image/'))
        .toList();
    // 摘要口径（A1 Web 呈现）：文字类取正文第一行（title||content）单行截断；
    // 纯图记录 40×40 缩略图 +「📷 照片」（主人卡面定案）。
    final text = (record.body['title'] ?? record.body['content'] ?? '')
        .toString();
    return Row(children: [
      Container(
        padding: const EdgeInsets.symmetric(horizontal: Spacing.sm, vertical: 3),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest
              .withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(AppRadius.pill),
        ),
        child: Text('$year 年的今天', style: theme.textTheme.labelSmall),
      ),
      const SizedBox(width: 8),
      Expanded(
        child: images.isNotEmpty
            ? Row(children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: MediaImageView(mid: images.first.id),
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.photo_camera_rounded,
                    size: 14, color: theme.colorScheme.outline),
                const SizedBox(width: 4),
                Text('照片', style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant)),
              ])
            : Text(
                text.isEmpty ? (kindLabel[record.kind] ?? '一份回忆') : text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall),
      ),
    ]);
  }
}

/// ── 第 2 项：今年的我们卡 ────────────────────────────────────────────

class YearbookCard extends ConsumerWidget {
  const YearbookCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final yb = ref.watch(yearbookProvider).value;
    // 加载未完成先不渲染（无假卡闪烁）；数据到位后恒渲染（全零也显示）。
    if (yb == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return homeCardShell(
      context,
      tapKey: const Key('home-card-yearbook'),
      onTap: () => context.push('/yearbook'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min, children: [
        cardHeader(context, Icons.auto_stories_rounded, AppleIconTone.indigo, '今年的我们'),
        const SizedBox(height: 12),
        Row(children: [
          // 四格等宽均分（yang 改判口径）：条记录/张照片/天心情/个心愿。
          _stat(theme, '${yb.total}', '条记录'),
          _stat(theme, '${yb.photos}', '张照片'),
          _stat(theme, '${yb.moodDays}', '天心情'),
          _stat(theme, '${yb.wishesDone}', '个心愿'),
        ]),
      ]),
    );
  }

  Widget _stat(ThemeData theme, String num, String label) => Expanded(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(num,
              style: AppType.numeric(
                theme,
                base: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.3,
                ),
              )),
          const SizedBox(height: 2),
          Text(label, style: AppType.caption(theme)),
        ]),
      );
}
