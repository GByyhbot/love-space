/// 生理期主页（条目 8 · 段 8-B · 全面视觉与交互优化）。
///
/// 主页顺序保持清晰递进：
/// `headBar → hero → warnBlock → entry(数据分析入口卡) → top(整月日历) →
///  log(当天记录) → symBlock(症状统计) → hist(历史卡)`。
/// · **数据分析入口**：点击 `context.push('/period/analysis')` 进独立二级页。
/// · **提醒不做**（D3 定案）：本页不碰通知渠道 / 提醒 UI。
/// · **所有数字与着色只消费 [period_engine.dart] + 纯展示层
///   [period_meta.dart] / [period_grid.dart]**；日期只用引擎
///   [dayNum] / [dayStr] / [spaceTodayIso]，不用本机时区 `DateTime.now()`
///   直接取日历日。
/// · 经期四动作全程**不出现 `end` 键**，只走日历交互（无 FAB、无整段手填表单）。
library;

import '../shell/glass_page_scaffold.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/api/api_client.dart' as api;
import '../../core/sse/sse_client.dart';
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart' show ApplePageBackground;
import '../../core/ui/glass_dialog.dart';
import '../../core/ui/hold_to_confirm.dart' show HoldToConfirmButton;
import '../../core/ui/liquid_glass.dart';
import '../../core/ui/liquid_glass_menu.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../personal/personal_controller.dart';
import 'period_actions.dart';
import 'period_colors.dart';
import '../../core/ui/error_view.dart';
import 'period_controller.dart';
import 'period_engine.dart';
import 'period_grid.dart';
import 'period_meta.dart';
import 'period_rows.dart';
import 'period_sheets.dart';

/// 生理期页。
class PeriodPage extends ConsumerStatefulWidget {
  const PeriodPage({super.key});

  @override
  ConsumerState<PeriodPage> createState() => _PeriodPageState();
}

class _PeriodPageState extends ConsumerState<PeriodPage> {
  /// 选中日期。**切月不丢**（翻月用 [shiftMonth] 把选中日夹到目标月）。null = 今天。
  String? _selectedDay;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(periodControllerProvider.notifier).bootstrap());
  }

  /// 按阶段名返回方案 B 语义主色。
  Color _phaseColor(BuildContext context, String? phase) {
    switch (phase) {
      case 'period':
        return periodStageColor(context);
      case 'follicular':
        return follicularStageColor(context);
      case 'fertile':
        return fertileStageColor(context);
      case 'luteal':
        return lutealStageColor(context);
      default:
        return periodStageColor(context);
    }
  }

  /// 经期主色调实心按钮样式（玫瑰粉语义色，替代突兀的深蓝）。
  ButtonStyle _periodPrimaryButtonStyle(BuildContext context,
      {EdgeInsetsGeometry? padding, double minHeight = 46}) {
    final pc = periodStageColor(context);
    final fg = periodOnStageColor(context);
    return FilledButton.styleFrom(
      backgroundColor: pc,
      foregroundColor: fg,
      disabledBackgroundColor: pc.withValues(alpha: 0.45),
      disabledForegroundColor: fg.withValues(alpha: 0.8),
      minimumSize: Size(0, minHeight),
      padding: padding ?? const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.medium),
      ),
      elevation: 0,
      textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
    );
  }

  /// 经期次级描边/柔底按钮样式。
  ButtonStyle _periodSecondaryButtonStyle(BuildContext context,
      {EdgeInsetsGeometry? padding, double minHeight = 46}) {
    final pc = periodStageColor(context);
    final soft = periodSoftColor(context);
    final ink = periodInkColor(context);
    return OutlinedButton.styleFrom(
      backgroundColor: soft.withValues(alpha: 0.55),
      foregroundColor: ink,
      side: BorderSide(color: pc.withValues(alpha: 0.45), width: 1.2),
      minimumSize: Size(0, minHeight),
      padding: padding ?? const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.medium),
      ),
      textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
    );
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(periodControllerProvider);
    // 对方写记录 → 服务端 bump_shared → SSE other/refresh → 重拉。
    ref.listen(sseEventsProvider, (prev, next) {
      final ev = next.value;
      if (ev?.other == true || ev?.refresh == true) {
        ref.read(periodControllerProvider.notifier).load();
      }
    });

    // 空间时区（默认 Asia/Shanghai）日历日，不是设备本机时区。
    final utcNow = DateTime.now().toUtc();
    final today = spaceTodayIso(utcNow);
    final nowTime = nowTimeOf(utcNow);
    // 统一构造（含 updated）：防止漏传 updated 导致待确认无法定稿。
    final rows = periodRowsOf(st.records);
    final d = periodData(rows, today: today);
    final selected = _selectedDay ?? today;
    final grid = buildPeriodMonthGrid(
      year: int.parse(selected.substring(0, 4)),
      month: int.parse(selected.substring(5, 7)),
      d: d,
      records: rows,
      today: today,
      picked: selected,
    );
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final uid = ref.watch(personalCurrentUserProvider);

    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '生理期',
      body: RefreshIndicator(
        edgeOffset: glassPageTopInset(context),
        color: periodStageColor(context),
        onRefresh: () => ref.read(periodControllerProvider.notifier).load(),
        child: ListView(
          padding: EdgeInsets.fromLTRB(Spacing.pagePad,
              glassPageTopInset(context) + Spacing.md, Spacing.pagePad, Spacing.pageBottom),
          children: [
            if (st.error != null && st.records.isEmpty)
              AppErrorView(
                detail: st.error!,
                onRetry: () => ref.read(periodControllerProvider.notifier).load(),
              )
            else ...[
              if (st.error != null)
                RefreshErrorRow(
                  detail: st.error!,
                  onRetry: () => ref.read(periodControllerProvider.notifier).load(),
                ),
              // headBar 副标题
              Text(periodHeadingSub,
                  style:
                      theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
              const SizedBox(height: Spacing.md),
              // hero 状态卡
              _heroCard(context, d, rows, today, utcNow),
              // warnBlock（踩线才提示，正常时整块不存在）
              _warnBlock(context, d),
              // entry：数据分析入口卡
              const SizedBox(height: Spacing.md),
              _analysisEntry(context),
              const SizedBox(height: Spacing.md),
              // top：整月日历
              _calendarCard(context, grid, today, selected),
              const SizedBox(height: Spacing.md),
              // log：当天（选中日）记录卡
              _logCard(context, d, rows, selected, today, nowTime),
              // symBlock：症状统计
              _symptomBlock(context, d, rows),
              // hist：一次月经一张卡
              ..._historyCards(context, d, rows, today, uid),
            ],
          ],
        ),
      ),
      ),
    );
  }

  // ── hero 状态卡 ───────────────────────────────────────────────────────

  Widget _heroCard(BuildContext context, PeriodData d, List<PeriodRow> rows,
      String today, DateTime utcNow) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (d.items.isEmpty) {
      return LiquidGlassCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: periodSoftColor(context),
                borderRadius: BorderRadius.circular(12),
              ),
              alignment: Alignment.center,
              child: Icon(Icons.water_drop_rounded,
                  color: periodStageColor(context), size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(periodEmptyTitle,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700)),
                  const SizedBox(height: 2),
                  Text('记下第一天，周期预测和日历就会亮起来',
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: cs.onSurfaceVariant)),
                ],
              ),
            ),
          ]),
          const SizedBox(height: 12),
          Text(
            '点击下方按钮把这次的第一天记下来，也可以在下方日历点选历史日期补录；两个人看到的是同一份周期。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const Key('period-hero-start'),
              style: _periodPrimaryButtonStyle(context),
              onPressed: _busy
                  ? null
                  : () => _runAction(
                        () => planStart(d, today, clientId: api.newClientId()),
                        '今天来了',
                      ),
              icon: const Icon(Icons.water_drop_rounded, size: 18),
              label: const Text('今天来了'),
            ),
          ),
        ]),
      );
    }

    final dayIn = dayInCycleActual(d);
    final cyc = d.cycle < 1 ? 1 : d.cycle;
    final ph = todayPhase(d, today: today);
    final phaseColor = _phaseColor(context, ph?.phase);
    final fert = fertilityOf(d, today);
    final segs = accuratePhaseSegments(d);
    final cursor = phaseCursorActual(d);
    final dayRows = periodDayRowsOf(rows);
    final isOverdue = d.overdueDays > 0;
    final titleText =
        isOverdue ? '预计已推迟 ${d.overdueDays} 天' : heroTitle(d, today);
    final tipText = isOverdue ? '如果还没来，放轻松多休息；来了随时点下方记录' : heroTip(d, today);

    return LiquidGlassCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // 顶部双栏：左状态信息 + 右阶段环形进度
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 问候 + 阶段状态小胶囊
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(greetWord(utcNow),
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant)),
                      if (ph != null)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: phaseColor.withValues(alpha: 0.22),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                          ),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: phaseColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              '${phaseCard[ph.phase] ?? ph.phase}'
                              '${ph.pending ? ' · 待确认' : ph.predicted ? ' · 预测' : ''}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: ph.phase == 'period'
                                    ? periodInkColor(context)
                                    : ph.phase == 'fertile'
                                        ? fertileInkColor(context)
                                        : phaseColor,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ]),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(titleText,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        height: 1.2,
                      )),
                  const SizedBox(height: 4),
                  Text(tipText,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.4,
                      )),
                  if (fert != null) ...[
                    const SizedBox(height: 10),
                    _fertilityBadgeRow(context, fert),
                  ],
                ]),
          ),
          const SizedBox(width: 12),
          Column(children: [
            Semantics(
              label: '周期第 $dayIn 天，共 $cyc 天',
              child: _CycleRing(
                dayIn: dayIn,
                cycleDays: cyc,
                percent: heroPercentActual(d),
                accent: isOverdue ? cs.error : phaseColor,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              isOverdue ? '已超期 ${d.overdueDays} 天' : '周期第 $dayIn 天',
              style: tabularStyle(theme.textTheme.labelSmall?.copyWith(
                color: isOverdue ? cs.error : cs.outline,
                fontWeight: isOverdue ? FontWeight.w600 : FontWeight.w500,
              )),
            ),
          ]),
        ]),

        // 下次预计 + 校准依据柔底信息条
        const SizedBox(height: 14),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(AppRadius.small),
          ),
          child: Row(children: [
            Icon(
              isOverdue
                  ? Icons.schedule_rounded
                  : Icons.event_available_rounded,
              size: 18,
              color: isOverdue ? cs.error : periodStageColor(context),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    heroNextLine(d),
                    style: tabularStyle(theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurface,
                      fontWeight: FontWeight.w600,
                    )),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _predictionBasis(d),
                    key: const Key('period-prediction-basis'),
                    style: tabularStyle(theme.textTheme.labelSmall
                        ?.copyWith(color: cs.onSurfaceVariant)),
                  ),
                ],
              ),
            ),
          ]),
        ),

        // 待确认提示条（修正方向文案：操作按钮在下方）
        if (d.pending != null) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: periodSoftColor(context).withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(AppRadius.small),
              border: Border.all(
                  color: periodStageColor(context).withValues(alpha: 0.65)),
            ),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.info_outline_rounded,
                  size: 16, color: periodStageColor(context)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '经期第 ${d.pending!.days} 天（待确认）：走了就点下方「月经走了」，还在就点「还在经期」',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: periodInkColor(context),
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
              ),
            ]),
          ),
        ],

        // 升级版四阶段进度条（分段胶囊 + 悬浮圆点游标 + 清晰四列标签）
        const SizedBox(height: 14),
        _phaseBar(context, segs, cursor, ph?.phase),

        // Hero 卡内主操作按钮
        const SizedBox(height: 14),
        _heroActions(context, d, today),

        // 三联统计微底色分格
        const SizedBox(height: 14),
        Row(children: [
          _heroStat(context, '平均周期', '${d.cycle}', '天'),
          const SizedBox(width: 8),
          _heroStat(context, '平均经期', '${d.length}', '天'),
          const SizedBox(width: 8),
          _heroStat(context, '记录天数', '${dayRows.length}', '天'),
        ]),
      ]),
    );
  }

  Widget _fertilityBadgeRow(BuildContext context, List<String> fert) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final level = fert[0];
    final badgeColor = level == '高'
        ? fertileStageColor(context)
        : level == '中'
            ? follicularStageColor(context)
            : cs.outline;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Wrap(
        spacing: 6,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: badgeColor.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              '受孕概率 $level',
              style: theme.textTheme.labelSmall?.copyWith(
                color: badgeColor,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Text(fert[1],
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
      const SizedBox(height: 3),
      Text(fertilityNote,
          style: theme.textTheme.labelSmall?.copyWith(
            color: cs.outline.withValues(alpha: 0.85),
            fontSize: 10.5,
          )),
    ]);
  }

  /// 预测依据一句话：超期 > 0 样本 > 默认估算。
  String _predictionBasis(PeriodData d) {
    if (d.overdueDays > 0) return '预计已推迟 ${d.overdueDays} 天';
    if (d.predictionSampleCount <= 0) return '默认估算 · 周期 ${d.cycle} 天';
    final spread = d.cycleSpread == null ? '' : '（±${d.cycleSpread} 天）';
    return '基于近 ${d.predictionSampleCount} 次校准 · 周期 ${d.cycle} 天$spread';
  }

  /// Hero 卡内主操作（玫瑰粉语义色 + 图标 + 准确反馈文案）。
  Widget _heroActions(BuildContext context, PeriodData d, String today) {
    final inPeriod = d.inWindow || d.pending != null;
    if (!inPeriod) {
      return SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const Key('period-hero-start'),
          style: _periodPrimaryButtonStyle(context),
          onPressed: _busy
              ? null
              : () => _runAction(
                    () => planStart(d, today, clientId: api.newClientId()),
                    '今天来了',
                  ),
          icon: const Icon(Icons.water_drop_rounded, size: 18),
          label: const Text('今天来了'),
        ),
      );
    }
    final days = d.pending != null
        ? d.pending!.days
        : (d.dayOfPeriod > 0 ? d.dayOfPeriod : 1);
    return Row(children: [
      Expanded(
        child: FilledButton.icon(
          key: const Key('period-hero-end'),
          style: _periodPrimaryButtonStyle(context),
          onPressed: _busy
              ? null
              : () {
                  final plan = planEnd(d, today);
                  // 首日删除走 plan.message（「已撤掉这次经期」），非首日截到昨天报真实天数
                  final okMsg = plan.kind == PeriodWriteKind.delete
                      ? plan.message
                      : '已结束本次经期（共 ${math.max(1, days - 1)} 天）';
                  _runActionWithMessage(() => plan, okMsg);
                },
          icon: const Icon(Icons.check_circle_outline_rounded, size: 18),
          label: const Text('月经走了'),
        ),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: OutlinedButton.icon(
          key: const Key('period-hero-more'),
          style: _periodSecondaryButtonStyle(context),
          onPressed: _busy
              ? null
              : () => _runAction(() => planMore(d, today), '还在经期'),
          icon: const Icon(Icons.water_drop_outlined, size: 17),
          label: const Text('还在经期'),
        ),
      ),
    ]);
  }

  Widget _heroStat(
      BuildContext context, String label, String value, String unit) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(AppRadius.small),
        ),
        child: Column(children: [
          Text(label,
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
          const SizedBox(height: 3),
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                value,
                style: tabularStyle(theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                )),
              ),
              const SizedBox(width: 2),
              Text(unit,
                  style:
                      theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
            ],
          ),
        ]),
      ),
    );
  }

  /// 升级版四阶段进度条：
  /// 上方 12dp 精致分段胶囊 + 带白环的圆点游标（绝不遮挡文字）；
  /// 下方整齐阶段标签行（当前阶段高亮，小屏也绝不挤压变形）。
  Widget _phaseBar(BuildContext context, List<PhaseSegment> segs, double cursor,
      String? current) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final colors = <String, Color>{
      'period': periodStageColor(context),
      'follicular': follicularStageColor(context),
      'fertile': fertileStageColor(context),
      'luteal': lutealStageColor(context),
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      LayoutBuilder(builder: (ctx, constraints) {
        final width = constraints.maxWidth;
        const dotSize = 14.0;
        final centerX = (cursor / 100 * width).clamp(dotSize / 2, width - dotSize / 2);
        return SizedBox(
          height: 20,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.centerLeft,
            children: [
              Row(children: [
                for (var i = 0; i < segs.length; i++)
                  Expanded(
                    flex: segs[i].days,
                    child: Container(
                      height: 12,
                      margin: EdgeInsets.only(
                          right: i == segs.length - 1 ? 0 : 2.5),
                      decoration: BoxDecoration(
                        color: (colors[segs[i].phase] ?? Colors.grey)
                            .withValues(
                                alpha: segs[i].phase == current ? 1.0 : 0.72),
                        borderRadius: BorderRadius.horizontal(
                          left: Radius.circular(i == 0 ? 6 : 3),
                          right: Radius.circular(
                              i == segs.length - 1 ? 6 : 3),
                        ),
                      ),
                    ),
                  ),
              ]),
              Positioned(
                left: centerX - dotSize / 2,
                child: Container(
                  width: dotSize,
                  height: dotSize,
                  decoration: BoxDecoration(
                    color: _phaseColor(ctx, current),
                    shape: BoxShape.circle,
                    border: Border.all(color: cs.surface, width: 2.5),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.22),
                        blurRadius: 4,
                        offset: const Offset(0, 1),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      }),
      const SizedBox(height: 8),
      Row(children: [
        for (final s in segs)
          Expanded(
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 4),
              decoration: BoxDecoration(
                color: s.phase == current
                    ? (colors[s.phase] ?? Colors.grey).withValues(alpha: 0.22)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: colors[s.phase] ?? Colors.grey,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        s.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10.5,
                          fontWeight: s.phase == current
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: s.phase == current
                              ? cs.onSurface
                              : cs.outline,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 1),
                Text(
                  '${s.days}天',
                  style: tabularStyle(theme.textTheme.labelSmall?.copyWith(
                    fontSize: 10.5,
                    color: s.phase == current
                        ? (colors[s.phase] ?? cs.onSurface)
                        : cs.outline,
                    fontWeight: s.phase == current
                        ? FontWeight.w700
                        : FontWeight.normal,
                  )),
                ),
              ]),
            ),
          ),
      ]),
    ]);
  }

  // ── warnBlock ─────────────────────────────────────────────────────────

  Widget _warnBlock(BuildContext context, PeriodData d) {
    final warns = periodWarnings(d);
    if (warns.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: LiquidGlassCard(
        tint: cs.errorContainer.withValues(alpha: 0.35),
        borderColor: cs.error.withValues(alpha: 0.35),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(Icons.warning_amber_rounded, size: 18, color: cs.error),
                const SizedBox(width: 6),
                Text(warnBlockTitle,
                    style: theme.textTheme.titleSmall?.copyWith(
                        color: cs.error, fontWeight: FontWeight.w700)),
              ]),
              const SizedBox(height: Spacing.gap),
              for (final w in warns)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('· ', style: TextStyle(color: cs.onSurface)),
                        Expanded(
                            child: Text(w, style: theme.textTheme.bodySmall)),
                      ]),
                ),
              const SizedBox(height: 4),
              Text(warnBlockNote,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: cs.onSurfaceVariant)),
            ]),
      ),
    );
  }

  // ── entry：数据分析入口卡 ────────────────────────────────────────────

  Widget _analysisEntry(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pc = periodStageColor(context);
    return LiquidGlassCard(
      key: const Key('period-analysis-entry'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      onTap: () => context.push('/period/analysis'),
      child: Row(children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: periodSoftColor(context),
            borderRadius: BorderRadius.circular(12),
          ),
          alignment: Alignment.center,
          child: Icon(Icons.insights_rounded, color: pc, size: 22),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('数据分析',
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text('周期、流量、痛经、体温的变化',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant)),
              ]),
        ),
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: Icon(Icons.chevron_right_rounded,
              size: 18, color: cs.onSurfaceVariant),
        ),
      ]),
    );
  }

  // ── top：整月日历 ─────────────────────────────────────────────────────

  Widget _calendarCard(BuildContext context, PeriodMonthGridData grid,
      String today, String selected) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pc = periodStageColor(context);
    final isTodaySelected = selected == today;
    return LiquidGlassCard(
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragEnd: (details) {
          final vx = details.primaryVelocity ?? 0;
          if (vx > 240) {
            _shiftMonth(-1, selected);
          } else if (vx < -240) {
            _shiftMonth(1, selected);
          }
        },
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // 月份栏：月份 + ‹ / 今天 / ›
          Row(children: [
            Expanded(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(
                  child: Text('${grid.month} 月',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: tabularStyle(theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700))),
                ),
                const SizedBox(width: 6),
                Text('${grid.year} 年',
                    maxLines: 1,
                    style: tabularStyle(theme.textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant))),
              ]),
            ),
            IconButton(
              tooltip: '上个月',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.chevron_left_rounded, size: 24),
              onPressed: () => _shiftMonth(-1, selected),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: isTodaySelected ? cs.outline : periodInkColor(context),
                backgroundColor: isTodaySelected
                    ? Colors.transparent
                    : periodSoftColor(context),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
              ),
              onPressed: () => setState(() => _selectedDay = today),
              child: const Text('今天',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            ),
            IconButton(
              tooltip: '下个月',
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.chevron_right_rounded, size: 24),
              onPressed: () => _shiftMonth(1, selected),
            ),
          ]),
          const SizedBox(height: 8),
          // 星期行
          Row(children: [
            for (var i = 0; i < 7; i++)
              Expanded(
                child: Center(
                  child: Text(
                      const ['日', '一', '二', '三', '四', '五', '六'][i],
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: (i == 0 || i == 6)
                            ? pc.withValues(alpha: 0.85)
                            : cs.outline,
                      )),
                ),
              ),
          ]),
          const SizedBox(height: 6),
          // 整月网格（按周切 Row，44dp 舒适触控高度）
          _calendarRows(context, grid),
          const SizedBox(height: 10),
          // 一行紧凑四态图例（FittedBox 保证 360dp 绝不换行溢出）
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                key: const Key('period-legend'),
                children: [
                  _legendChip(context, cs, _LegendKind.actual, '实记'),
                  const SizedBox(width: 12),
                  _legendChip(context, cs, _LegendKind.pending, '待确认'),
                  const SizedBox(width: 12),
                  _legendChip(context, cs, _LegendKind.predicted, '预测'),
                  const SizedBox(width: 12),
                  _legendChip(context, cs, _LegendKind.fertile, '排卵易孕'),
                ],
              ),
            ),
          ),
        ]),
      ),
    );
  }

  /// 把 [PeriodMonthGridData] 铺成 7 列的行（周日起），无嵌套 viewport。
  Widget _calendarRows(BuildContext context, PeriodMonthGridData grid) {
    const cellHeight = 44.0;
    final cells = <Widget>[
      for (var i = 0; i < grid.lead; i++)
        const Expanded(child: SizedBox(height: cellHeight)),
      for (final cell in grid.cells)
        Expanded(
          child: SizedBox(
            height: cellHeight,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: _dayCell(context, cell),
            ),
          ),
        ),
    ];
    while (cells.length % 7 != 0) {
      cells.add(const Expanded(child: SizedBox(height: cellHeight)));
    }
    final rows = <Widget>[];
    for (var i = 0; i < cells.length; i += 7) {
      rows.add(Row(children: cells.sublist(i, i + 7)));
    }
    return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
  }

  /// 一行紧凑图例的单项（四态各一种形状，与日历格子同源同色）。
  Widget _legendChip(
      BuildContext context, ColorScheme cs, _LegendKind kind, String label) {
    final theme = Theme.of(context);
    final pc = periodStageColor(context);
    final fc = fertileStageColor(context);
    Widget swatch;
    switch (kind) {
      case _LegendKind.actual:
        swatch = Container(
          width: 11,
          height: 11,
          decoration: BoxDecoration(
              color: pc, borderRadius: BorderRadius.circular(3.5)),
        );
        break;
      case _LegendKind.pending:
        swatch = Container(
          width: 11,
          height: 11,
          decoration: BoxDecoration(
            color: pc.withValues(alpha: 0.34),
            borderRadius: BorderRadius.circular(3.5),
          ),
          child: CustomPaint(
            painter: _DashedBorderPainter(
                color: pc, radius: 3.5, dash: 2.5, gap: 1.8, strokeWidth: 1.4),
          ),
        );
        break;
      case _LegendKind.predicted:
        swatch = Container(
          width: 11,
          height: 11,
          decoration: BoxDecoration(
            color: pc.withValues(alpha: 0.28),
            borderRadius: BorderRadius.circular(3.5),
          ),
          child: CustomPaint(
            painter: _DashedBorderPainter(
                color: pc.withValues(alpha: 0.72),
                radius: 3.5,
                dash: 1.2,
                gap: 2.2,
                strokeWidth: 1.1),
          ),
        );
        break;
      case _LegendKind.fertile:
        swatch = Container(
          width: 11,
          height: 11,
          decoration: BoxDecoration(
            color: fc.withValues(alpha: 0.40),
            shape: BoxShape.circle,
            border: Border.all(color: fc, width: 2.0),
          ),
        );
        break;
    }
    return Row(mainAxisSize: MainAxisSize.min, children: [
      swatch,
      const SizedBox(width: 5),
      Text(label,
          style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
    ]);
  }

  Widget _dayCell(BuildContext context, PeriodDayCell cell) {
    final cs = Theme.of(context).colorScheme;
    final pc = periodStageColor(context);
    final base = _cellColor(cell, cs);
    final showDashed =
        cell.pending || (cell.predicted && cell.phase == 'period');
    final isSolidFill = cell.ovu ||
        (cell.phase == 'period' && !cell.pending && !cell.predicted);

    return Tooltip(
      message: cell.tip,
      child: Semantics(
        label: cell.ariaLabel,
        button: true,
        child: InkWell(
          key: Key('period-day-${cell.iso}'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => setState(() => _selectedDay = cell.iso),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            decoration: BoxDecoration(
              color: base,
              borderRadius: BorderRadius.circular(10),
              border: cell.picked
                  ? Border.all(
                      color: isSolidFill ? cs.onSurface : pc,
                      width: 2.4,
                    )
                  : showDashed
                      ? null
                      : cell.isToday
                          ? Border.all(
                              color: cs.onSurface.withValues(alpha: 0.8),
                              width: 1.6,
                            )
                          : null,
            ),
            child: Stack(alignment: Alignment.center, children: [
              if (showDashed && !cell.picked)
                Positioned.fill(
                  child: CustomPaint(
                    painter: _DashedBorderPainter(
                      color: cell.pending ? pc : pc.withValues(alpha: 0.72),
                      radius: 10,
                      dash: cell.predicted ? 1.5 : 3.0,
                      gap: cell.predicted ? 2.8 : 2.2,
                      strokeWidth: cell.pending ? 1.6 : 1.1,
                    ),
                  ),
                ),
              Text(
                '${cell.day}',
                style: tabularStyle(Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(
                      fontSize: 13.5,
                      fontWeight: (cell.isToday ||
                              cell.picked ||
                              (cell.phase == 'period' && !cell.predicted) ||
                              cell.ovu)
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: _cellText(cell, cs),
                    )),
              ),
              // 排卵日顶角小白点（与实心排卵紫形成清晰高对比）
              if (cell.ovu)
                const Positioned(
                  top: 3,
                  right: 4,
                  child: SizedBox(
                    width: 5,
                    height: 5,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
              // 今日底部小横杠（清晰区分今日与选中日）
              if (cell.isToday)
                Positioned(
                  bottom: 3,
                  child: Container(
                    width: 12,
                    height: 2,
                    decoration: BoxDecoration(
                      color: isSolidFill
                          ? Colors.white.withValues(alpha: 0.92)
                          : pc,
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
                ),
              // 有日记录：右下角小圆点
              if (cell.hasLog)
                Positioned(
                  bottom: 3.5,
                  right: 4.5,
                  child: Container(
                    width: 4.5,
                    height: 4.5,
                    decoration: BoxDecoration(
                      color: isSolidFill
                          ? Colors.white.withValues(alpha: 0.92)
                          : cs.onSurface.withValues(alpha: 0.6),
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }

  /// 清晰饱满的日历四阶段配色层次：
  /// 实记经期与排卵日高饱和实心凸显；待确认/预测/其余阶段显色鲜明易辨识。
  Color _cellColor(PeriodDayCell cell, ColorScheme cs) {
    if (cell.phase == null) {
      return cs.surfaceContainerHighest.withValues(alpha: 0.42);
    }
    if (cell.ovu) return fertileStageColor(context).withValues(alpha: 0.95);
    switch (cell.phase) {
      case 'period':
        if (cell.pending) return periodStageColor(context).withValues(alpha: 0.34);
        if (cell.predicted) return periodStageColor(context).withValues(alpha: 0.28);
        return periodStageColor(context);
      case 'fertile':
        return fertileStageColor(context)
            .withValues(alpha: cell.predicted ? 0.26 : 0.42);
      case 'follicular':
        return follicularStageColor(context)
            .withValues(alpha: cell.predicted ? 0.22 : 0.36);
      case 'luteal':
        return lutealStageColor(context)
            .withValues(alpha: cell.predicted ? 0.22 : 0.38);
      default:
        return cs.surfaceContainerHighest.withValues(alpha: 0.42);
    }
  }

  Color _cellText(PeriodDayCell cell, ColorScheme cs) {
    if (cell.ovu) return fertileOnStageColor(context);
    if (cell.phase == 'period') {
      if (cell.pending || cell.predicted) return periodInkColor(context);
      return periodOnStageColor(context);
    }
    if (cell.phase == 'fertile') return fertileInkColor(context);
    if (cell.phase == 'follicular') return follicularInkColor(context);
    if (cell.phase == 'luteal') return lutealInkColor(context);
    return cs.onSurface;
  }

  /// 翻月夹到目标月最后一天；**选中日期状态保留**（只挪日期）。
  void _shiftMonth(int delta, String selected) {
    setState(() => _selectedDay = shiftMonth(selected, delta));
  }

  // ── log：当天记录卡 ───────────────────────────────────────────────────

  Widget _logCard(BuildContext context, PeriodData d, List<PeriodRow> rows,
      String day, String today, String nowTime) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final log = periodDayLogOf(rows, day);
    final n = dayNum(day);
    final todayN = dayNum(today);
    final hit = periodEpisodeOf(d, n);
    final on = hit != null;
    final dayPhase = cyclePhases(d)[day];

    final dateLabel = '${int.parse(day.substring(5, 7))} 月 '
        '${int.parse(day.substring(8, 10))} 日';
    final isToday = day == today;
    final isFuture = n > todayN;
    final head = isToday
        ? '$dateLabel · 今天'
        : isFuture
            ? '$dateLabel · 未来预测'
            : '$dateLabel · 历史记录';

    final stageColor = _phaseColor(context, dayPhase?.phase);
    final stageLabel = on
        ? '经期第 ${n - hit.ep.start + 1} 天${hit.pending ? '（待确认）' : ''}'
        : dayPhase != null
            ? '${phaseNames[dayPhase.phase] ?? dayPhase.phase}'
                '${dayPhase.ovu ? ' · 排卵日' : ''}'
                '${dayPhase.predicted ? '（预测）' : ''}'
            : '记下这一天，周期会更准';

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: LiquidGlassCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(head,
                        style: theme.textTheme.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w700)),
                    const SizedBox(height: 3),
                    Text(stageLabel,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: on ? periodInkColor(context) : cs.outline,
                          fontWeight: on ? FontWeight.w600 : FontWeight.normal,
                        )),
                  ]),
            ),
            if (dayPhase != null)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: stageColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.pill),
                ),
                child: Text(
                  phaseCard[dayPhase.phase] ?? dayPhase.phase,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: dayPhase.phase == 'period'
                        ? periodInkColor(context)
                        : dayPhase.phase == 'fertile'
                            ? fertileInkColor(context)
                            : stageColor,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
          ]),
          const SizedBox(height: 12),
          // 经期快捷操作条（未来日期不允许误补录）
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: on
                  ? periodSoftColor(context).withValues(alpha: 0.55)
                  : cs.surfaceContainerHighest.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(AppRadius.small),
            ),
            child: Row(children: [
              Icon(
                Icons.water_drop_rounded,
                size: 18,
                color: periodStageColor(context),
              ),
              const SizedBox(width: 8),
              Text('经期',
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(fontWeight: FontWeight.w600)),
              const SizedBox(width: 8),
              Expanded(
                child: isFuture && !on
                    ? Text(
                        '未来日期暂不支持记录经期',
                        textAlign: TextAlign.right,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      )
                    : Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          if (on) ...[
                            OutlinedButton(
                              key: const Key('period-log-end'),
                              style: _periodSecondaryButtonStyle(context,
                                  minHeight: 38,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 6)),
                              onPressed: _busy
                                  ? null
                                  : () => _runAction(
                                      () => planEnd(d, day), '月经走了'),
                              child: const Text('月经走了'),
                            ),
                            if (isToday)
                              FilledButton(
                                key: const Key('period-log-more'),
                                style: _periodPrimaryButtonStyle(context,
                                    minHeight: 38,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 14, vertical: 6)),
                                onPressed: _busy
                                    ? null
                                    : () => _runAction(
                                        () => planMore(d, day), '月经又来了'),
                                child: const Text('月经又来了'),
                              )
                            else
                              TextButton(
                                key: const Key('period-log-more'),
                                style: TextButton.styleFrom(
                                  foregroundColor: periodInkColor(context),
                                  minimumSize: const Size(0, 38),
                                ),
                                onPressed: _busy
                                    ? null
                                    : () => _runAction(
                                        () => planMore(d, day), '月经又来了'),
                                child: const Text('月经又来了'),
                              ),
                          ] else if (isToday)
                            FilledButton.icon(
                              key: const Key('period-log-start'),
                              style: _periodPrimaryButtonStyle(context,
                                  minHeight: 38,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 6)),
                              onPressed: _busy
                                  ? null
                                  : () => _runAction(
                                      () => planStart(d, day,
                                          clientId: api.newClientId()),
                                      '月经来了'),
                              icon: const Icon(Icons.water_drop_rounded,
                                  size: 16),
                              label: const Text('月经来了'),
                            )
                          else
                            OutlinedButton.icon(
                              key: const Key('period-log-start'),
                              style: _periodSecondaryButtonStyle(context,
                                  minHeight: 38,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 6)),
                              onPressed: _busy
                                  ? null
                                  : () => _runAction(
                                      () => planStart(d, day,
                                          clientId: api.newClientId()),
                                      '月经来了'),
                              icon: const Icon(Icons.add_rounded, size: 16),
                              label: const Text('补录月经来了'),
                            ),
                        ],
                      ),
              ),
            ]),
          ),
          const SizedBox(height: 12),
          // 9 字段快捷磁贴网格（3 列，大幅压缩纵向高度且已填态一目了然）
          _logFieldGrid(context, log, day, today, nowTime),
          const SizedBox(height: 10),
          // 日记通栏卡片
          _diaryTile(context, _contentPreview(log), day, today, nowTime),
        ]),
      ),
    );
  }

  /// 3×3 紧凑日记录网格（不嵌套滚动 viewport，按行排布）。
  Widget _logFieldGrid(BuildContext context, Map<String, dynamic> log,
      String day, String today, String nowTime) {
    final rows = <Widget>[];
    for (var i = 0; i < periodLogFields.length; i += 3) {
      final slice = periodLogFields.sublist(
          i, math.min(i + 3, periodLogFields.length));
      rows.add(
        Padding(
          padding: EdgeInsets.only(bottom: i + 3 < periodLogFields.length ? 8 : 0),
          child: Row(children: [
            for (var j = 0; j < 3; j++) ...[
              if (j > 0) const SizedBox(width: 8),
              Expanded(
                child: j < slice.length
                    ? _logFieldTile(
                        context,
                        slice[j][0],
                        slice[j][1],
                        slice[j][2],
                        periodValueText(slice[j][0], log),
                        day,
                        today,
                        nowTime,
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ]),
        ),
      );
    }
    return Column(children: rows);
  }

  Widget _logFieldTile(BuildContext context, String key, String name,
      String icon, String value, String day, String today, String nowTime) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pc = periodStageColor(context);
    final filled = value.isNotEmpty;
    return Material(
      color: filled
          ? periodSoftColor(context).withValues(alpha: 0.72)
          : cs.surfaceContainerHighest.withValues(alpha: 0.42),
      borderRadius: BorderRadius.circular(AppRadius.small),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.small),
        onTap: () => showPeriodLogSheet(context,
            field: key, day: day, today: today, nowTime: nowTime),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.small),
            border: Border.all(
              color: filled
                  ? pc.withValues(alpha: 0.45)
                  : cs.outlineVariant.withValues(alpha: 0.35),
              width: filled ? 1.2 : 0.8,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Text(icon, style: const TextStyle(fontSize: 15)),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: filled ? periodInkColor(context) : cs.onSurface,
                    ),
                  ),
                ),
                Icon(
                  filled ? Icons.check_circle_rounded : Icons.add_rounded,
                  size: 14,
                  color: filled ? pc : cs.outline.withValues(alpha: 0.7),
                ),
              ]),
              const SizedBox(height: 5),
              Text(
                filled ? value : '点击记录',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: filled
                      ? periodInkColor(context)
                      : cs.outline.withValues(alpha: 0.75),
                  fontWeight: filled ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _diaryTile(BuildContext context, String value, String day,
      String today, String nowTime) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pc = periodStageColor(context);
    final filled = value.isNotEmpty;
    return Material(
      color: filled
          ? periodSoftColor(context).withValues(alpha: 0.55)
          : cs.surfaceContainerHighest.withValues(alpha: 0.42),
      borderRadius: BorderRadius.circular(AppRadius.small),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.small),
        onTap: () => showPeriodLogSheet(context,
            field: periodDiaryKey, day: day, today: today, nowTime: nowTime),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.small),
            border: Border.all(
              color: filled
                  ? pc.withValues(alpha: 0.4)
                  : cs.outlineVariant.withValues(alpha: 0.35),
            ),
          ),
          child: Row(children: [
            const Text(periodDiaryIcon, style: TextStyle(fontSize: 16)),
            const SizedBox(width: 8),
            Text(periodDiaryName,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                filled ? value : '写一句今天的小感受…',
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: filled ? periodInkColor(context) : cs.outline,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              filled ? Icons.chevron_right_rounded : Icons.add_circle_outline,
              size: 16,
              color: filled ? pc : cs.outline,
            ),
          ]),
        ),
      ),
    );
  }

  String _contentPreview(Map<String, dynamic> log) {
    final s = (log['content'] ?? '').toString();
    return s.length > 24 ? s.substring(0, 24) : s;
  }

  Future<void> _runAction(
      PeriodWritePlan Function() build, String actionName) async {
    if (_busy) return;
    setState(() => _busy = true);
    final plan = build();
    final err = await ref
        .read(periodControllerProvider.notifier)
        .executePlan(plan);
    if (!mounted) return;
    setState(() => _busy = false);
    if (err != null) {
      ref
          .read(chatToastProvider.notifier)
          .show('操作失败：$err', tone: ChatToastTone.error);
    } else {
      ref.read(chatToastProvider.notifier).show(plan.message);
    }
  }

  /// 与 [_runAction] 同一条错误通道，成功文案由调用方给（不许静默刷新）。
  Future<void> _runActionWithMessage(
      PeriodWritePlan Function() build, String okMessage) async {
    if (_busy) return;
    setState(() => _busy = true);
    final plan = build();
    final err =
        await ref.read(periodControllerProvider.notifier).executePlan(plan);
    if (!mounted) return;
    setState(() => _busy = false);
    if (err != null) {
      ref
          .read(chatToastProvider.notifier)
          .show('操作失败：$err', tone: ChatToastTone.error);
    } else {
      ref.read(chatToastProvider.notifier).show(okMessage);
    }
  }

  // ── symBlock：症状统计 ────────────────────────────────────────────────

  Widget _symptomBlock(
      BuildContext context, PeriodData d, List<PeriodRow> rows) {
    final summary = symptomSummary(d, rows);
    if (summary.items.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pc = periodStageColor(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: LiquidGlassCard(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('常出现的症状',
              style: theme.textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          for (final s in summary.items)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(children: [
                SizedBox(
                    width: 84,
                    child: Text(s.name, style: theme.textTheme.bodySmall)),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: LinearProgressIndicator(
                      value: (s.count / summary.total).clamp(0.0, 1.0),
                      minHeight: 8,
                      color: pc,
                      backgroundColor: periodSoftColor(context),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 36,
                  child: Text('${s.count} 次',
                      textAlign: TextAlign.right,
                      style: tabularStyle(theme.textTheme.labelSmall
                          ?.copyWith(fontWeight: FontWeight.w600))),
                ),
              ]),
            ),
          const SizedBox(height: 2),
          Text(summary.note,
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }

  // ── hist：一次月经一张卡 ──────────────────────────────────────────────

  List<Widget> _historyCards(BuildContext context, PeriodData d,
      List<PeriodRow> rows, String today, String uid) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pc = periodStageColor(context);
    final soft = periodSoftColor(context);
    final ink = periodInkColor(context);
    final out = <Widget>[];
    for (final ep in d.episodes.reversed) {
      final startIso = dayStr(ep.start);
      final endIso = dayStr(ep.end);
      final details = episodeDetailDays(ep, rows);
      final author = ep.frags.first.author;
      final authorLabel = author == uid ? '我' : 'TA';
      final chips = episodeSymptoms(ep);
      final words = episodeWords(ep);
      final subtitle = <String>[
        '${endIso.substring(5)} 结束',
        if (details > 0) '记了 $details 天细节',
        if (ep.frags.length > 1) '分 ${ep.frags.length} 段记的',
        '$authorLabel 记录',
      ].join(' · ');

      out.add(Padding(
        padding: const EdgeInsets.only(top: 12),
        child: LiquidGlassCard(
          padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  CircleAvatar(
                      radius: 16,
                      backgroundColor: soft,
                      foregroundColor: ink,
                      child: Text(authorLabel,
                          style: theme.textTheme.labelSmall
                              ?.copyWith(fontWeight: FontWeight.w700))),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(children: [
                            Text(
                              '${int.parse(startIso.substring(5, 7))} 月 '
                              '${int.parse(startIso.substring(8, 10))} 日开始',
                              style: theme.textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: pc.withValues(alpha: 0.14),
                                borderRadius:
                                    BorderRadius.circular(AppRadius.pill),
                              ),
                              child: Text(
                                '共 ${ep.length} 天',
                                style: tabularStyle(
                                    theme.textTheme.labelSmall?.copyWith(
                                  color: ink,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 11,
                                )),
                              ),
                            ),
                          ]),
                          const SizedBox(height: 3),
                          Text(subtitle,
                              style: tabularStyle(theme.textTheme.labelSmall
                                  ?.copyWith(color: cs.onSurfaceVariant))),
                        ]),
                  ),
                  LiquidGlassPopupMenuButton<String>(
                    tooltip: '更多操作',
                    itemBuilder: (_) => const [
                      LiquidGlassMenuItem(
                        value: 'delete',
                        label: '删除这次',
                        icon: Icons.delete_outline_rounded,
                        destructive: true,
                      ),
                    ],
                    onSelected: (v) {
                      if (v == 'delete') _confirmDeleteEpisode(ep);
                    },
                  ),
                ]),
                if (chips.isNotEmpty) ...[
                  const SizedBox(height: Spacing.gap),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final s in chips)
                        Chip(
                            label: Text(s, style: theme.textTheme.labelSmall),
                            visualDensity: VisualDensity.compact),
                    ],
                  ),
                ],
                if (words.isNotEmpty) ...[
                  const SizedBox(height: Spacing.gap),
                  Text(words, style: theme.textTheme.bodySmall),
                ],
              ]),
        ),
      ));
    }
    return out;
  }

  Future<void> _confirmDeleteEpisode(PeriodEpisode ep) async {
    final ids = deleteEpisodeIds(ep);
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dctx) => GlassDialog(
        title: const Text(periodDeleteEpisodeTitle),
        content: Text(periodDeleteEpisodeText(ids.length)),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(dctx).pop(false),
              child: const Text('取消')),
          HoldToConfirmButton(onConfirm: () => Navigator.of(dctx).pop(true)),
        ],
      ),
    );
    if (confirmed != true) return;
    final err = await ref
        .read(periodControllerProvider.notifier)
        .deleteEpisode(ids);
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(
        err == null ? '已删除，可在个人角落 · 回收站恢复' : '删除失败：$err',
        tone: err == null ? ChatToastTone.info : ChatToastTone.error);
  }
}

/// 升级版阶段环形进度：弧线颜色随当前阶段动态匹配，中心双层展示「天数 / 总周期」。
class _CycleRing extends StatelessWidget {
  const _CycleRing({
    required this.dayIn,
    required this.cycleDays,
    required this.percent,
    required this.accent,
  });

  final int dayIn;
  final int cycleDays;
  final int percent;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return SizedBox(
      width: 82,
      height: 82,
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(end: (percent / 100).clamp(0.0, 1.0)),
        duration: const Duration(milliseconds: 420),
        curve: Curves.easeOutCubic,
        builder: (context, fraction, child) => CustomPaint(
          painter: _RingPainter(
            track: accent.withValues(alpha: 0.24),
            fill: accent,
            fraction: fraction,
          ),
          child: child,
        ),
        child: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text('$dayIn',
                style: tabularStyle(theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  height: 1.05,
                  color: cs.onSurface,
                ))),
            Text('/ $cycleDays天',
                style: tabularStyle(theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10,
                  color: cs.outline,
                ))),
          ]),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  const _RingPainter({
    required this.track,
    required this.fill,
    required this.fraction,
  });

  final Color track;
  final Color fill;
  final double fraction;

  @override
  void paint(Canvas canvas, Size size) {
    final r = math.min(size.width, size.height) / 2 - 6;
    final center = Offset(size.width / 2, size.height / 2);
    final trackPaint = Paint()
      ..color = track
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8.5;
    final fillPaint = Paint()
      ..color = fill
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8.5
      ..strokeCap = StrokeCap.round;
    canvas.drawCircle(center, r, trackPaint);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: r),
      -math.pi / 2,
      2 * math.pi * fraction,
      false,
      fillPaint,
    );
  }

  @override
  bool shouldRepaint(_RingPainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.track != track ||
      oldDelegate.fill != fill;
}

/// 虚线/点状边框（服务生理期日历的「待确认 / 预测」两态）。
class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({
    required this.color,
    required this.radius,
    required this.dash,
    required this.gap,
    required this.strokeWidth,
  });

  final Color color;
  final double radius;
  final double dash;
  final double gap;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    for (final metric in path.computeMetrics()) {
      var d = 0.0;
      while (d < metric.length) {
        final next = d + dash;
        canvas.drawPath(
          metric.extractPath(d, next > metric.length ? metric.length : next),
          paint,
        );
        d = next + gap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter old) =>
      old.color != color ||
      old.dash != dash ||
      old.gap != gap ||
      old.strokeWidth != strokeWidth ||
      old.radius != radius;
}

/// 图例四态（与日历格子四态一一对应）。
enum _LegendKind { actual, pending, predicted, fertile }
