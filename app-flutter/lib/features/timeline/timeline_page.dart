/// 时光页（条目 4 · 段一）：heading 双行文案 + 「记录此刻」入口 + 筛选区
/// （q 防抖搜索/作者/日期/类型 + 激活 chips + 清除筛选）+ post 卡片无限滚动
/// （61/60 游标分页、只追加按 id 去重）+ 首屏骨架错开浮现 + 空态两套 +
/// SSE other 激活时 reset 重拉（chat 事件不搅动本页）。
/// 文案与交互对照 Web timelinePage:860 / recordCard:851 / loadTimeline:282。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../../core/ui/direct_date_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/timeline/timeline_data.dart';
import '../../core/sse/sse_client.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/page_heading.dart';
import '../../core/ui/selection_sheet.dart';
import '../auth/auth_state.dart';
import 'post_card.dart';
import 'memories_page.dart';
import 'timeline_controller.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/glass_tokens.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/glass_theme.dart' show GlassThemeExtension, MotionPolicyX;
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/stagger_in.dart' show StaggerIn;
import '../../core/ui/skeleton_sweep.dart';
import '../shell/shell_nav_state.dart' show timelineSearchFocusedProvider;

class TimelinePage extends ConsumerStatefulWidget {
  const TimelinePage({
    super.key,
    required this.active,
    this.dockHidden = false,
  });
  final bool active; // 当前 tab 是否为时光（SSE other 只在激活时 reset 重拉）
  final bool dockHidden;

  @override
  ConsumerState<TimelinePage> createState() => _TimelinePageState();
}

class _TimelinePageState extends ConsumerState<TimelinePage> {
  final _scroll = ScrollController();
  final _qController = TextEditingController();
  final _qFocus = FocusNode();
  Timer? _qDebounce;
  String? _refreshedTopId;

  Future<void> _refresh() async {
    final before = ref.read(timelineControllerProvider).posts;
    final previousTop = before.isEmpty ? null : before.first.id;
    await ref.read(timelineControllerProvider.notifier).load(reset: true);
    if (!mounted) return;
    final after = ref.read(timelineControllerProvider).posts;
    final nextTop = after.isEmpty ? null : after.first.id;
    setState(() => _refreshedTopId = nextTop != previousTop ? nextTop : null);
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    // 焦点和 Android 键盘可见性独立，壳层结合两者判断 Dock 状态。
    _qFocus.addListener(_onSearchFocusChanged);
    Future.microtask(() async {
      if (!mounted) return;
      final me = ref.read(authProvider.notifier).me;
      await ref.read(timelineControllerProvider.notifier).bootstrap(me?.user.id ?? '');
    });
  }

  void _onSearchFocusChanged() {
    if (!mounted) return;
    ref.read(timelineSearchFocusedProvider.notifier).state =
        widget.active && _qFocus.hasFocus;
  }

  @override
  void didUpdateWidget(covariant TimelinePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // IndexedStack 保留搜索框，切离时光时主动释放焦点并兜底复位。
    if (oldWidget.active && !widget.active) {
      _qFocus.unfocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.active) {
          ref.read(timelineSearchFocusedProvider.notifier).state = false;
        }
      });
    }
  }

  @override
  void dispose() {
    _qFocus.removeListener(_onSearchFocusChanged);
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    _qDebounce?.cancel();
    _qController.dispose();
    _qFocus.dispose();
    super.dispose();
  }

  /// 近底部（约一屏）预取下一页（对齐 Web rootMargin 100%）
  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.extentAfter < _scroll.position.viewportDimension) {
      ref.read(timelineControllerProvider.notifier).prefetch();
    }
  }

  void _onQueryChanged(String v) {
    _qDebounce?.cancel();
    _qDebounce = Timer(const Duration(milliseconds: 480), () {
      if (!mounted) return;
      ref
          .read(timelineControllerProvider.notifier)
          .setFilter(TimelineFilter(
            q: v.trim(),
            author: ref.read(timelineControllerProvider).filter.author,
            date: ref.read(timelineControllerProvider).filter.date,
            media: ref.read(timelineControllerProvider).filter.media,
          ));
    });
  }

  @override
  Widget build(BuildContext context) {
    final me = ref.watch(authProvider.notifier).me;
    // SSE other 且时光 tab 激活 → reset 重拉（chat 事件不搅动本页）
    ref.listen(sseEventsProvider, (prev, next) {
      final ev = next.value;
      if (widget.active && (ev?.other == true || ev?.refresh == true)) {
        ref.read(timelineControllerProvider.notifier).resetOnSseOther();
      }
    });
    if (me == null) {
      return const Center(child: CircularProgressIndicator());
    }

    final chat = ref.watch(timelineControllerProvider);

    // 3.1 第一轮 P0：搜索态 Dock 已收起 → 列表底部占位同步回收（由 88 收到
    // 常规呼吸留白），使结果区多出完整可滚动空间；关键词与滚动位置不受影响。
    final topInset = ShellChromeScope.topInsetOf(context);
    return SafeArea(
      top: topInset == 0,
      bottom: false,
      child: Padding(
        padding: EdgeInsets.only(top: topInset),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // 2.4.1 第 9 项：标题行统一引用共享 PageHeading 组件（同字号/间距
        // 共享常量）；第 7 项：删除「记录此刻」按钮（发布统一走 Dock 上滑
        // 抽屉，功能不受影响）。
        PageHeading(
          title: '时光慢慢，爱意满满',
          subtitle: '那些一起走过的日子，都在这里。',
          trailing: IconButton.filledTonal(
            key: const Key('timeline-memories'),
            tooltip: '我们的回忆',
            icon: const Icon(Icons.auto_stories_outlined),
            onPressed: () {
              _qFocus.unfocus();
              Navigator.of(context, rootNavigator: true).push(
                MaterialPageRoute<void>(builder: (_) => const MemoriesPage()),
              );
            },
          ),
        ),
        _buildFilters(context, me, chat),
        Expanded(
          child: _buildList(context, me, chat, dockHidden: widget.dockHidden),
        ),
      ]),
      ),
    );
  }

  // ── 筛选区（q 防抖 + 筛选盒 + chips + 清除）─────────────────────────

  Widget _buildFilters(BuildContext context, MeData me, TimelineState chat) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final f = chat.filter;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // 2.3.4：筛选控件高 46 档（Web 桌面常开 input+select 高 46，
        // style.css:591-600/:1422）——contentPadding/minimumSize 设自然高，
        // 不用固定高容器（Dropdown 在固定高 Row 内约束冲突）。
        // 2.4.1 第 7 项③：搜索框圆角 14、Apple 风格柔和填底与细边。
        TextField(
          controller: _qController,
          focusNode: _qFocus,
          onChanged: _onQueryChanged,
          decoration: InputDecoration(
            hintText: '搜索我们的故事…',
            prefixIcon: const Icon(AppIcons.search),
            suffixIcon: _qController.text.isNotEmpty
                ? IconButton(
                    tooltip: '清空搜索',
                    onPressed: () {
                      _qController.clear();
                      _onQueryChanged('');
                      setState(() {});
                    },
                    icon: const Icon(Icons.close_rounded, size: 18),
                  )
                : null,
            isDense: true,
            filled: true,
            fillColor: GlassThemeExtension.of(context)
                    .effectiveReduceTransparency(context)
                ? (theme.brightness == Brightness.dark
                    ? cs.surfaceContainerHigh
                    : cs.surface)
                : (theme.brightness == Brightness.dark
                    ? Colors.white.withValues(alpha: 0.14)
                    : Colors.white.withValues(alpha: 0.56)),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(
                color: GlassThemeExtension.of(context)
                        .effectiveReduceTransparency(context)
                    ? cs.outlineVariant
                    : Colors.white.withValues(
                        alpha: theme.brightness == Brightness.dark ? 0.28 : 0.78,
                      ),
                width: GlassStrokeTokens.cardRimWidth,
              ),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(
                color: GlassThemeExtension.of(context)
                        .effectiveReduceTransparency(context)
                    ? cs.outlineVariant
                    : Colors.white.withValues(
                        alpha: theme.brightness == Brightness.dark ? 0.28 : 0.78,
                      ),
                width: GlassStrokeTokens.cardRimWidth,
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(
                color: cs.primary,
                width: 1.5,
              ),
            ),
          ),
        ),
        const SizedBox(height: Spacing.gap),
        // 2.4.1 第 7 项②：一行三颗等高胶囊 [范围][类型][日期]——圆角 99、
        // 淡底、1px 边；当前生效的筛选胶囊带主题色描边。范围/类型点开底部
        // 选择单（通则 B 共享组件），筛选逻辑与选项集合不变；日期胶囊行为
        // 不变（系统日期选择器）。
        // 2.4.10 附录 B ③：指示底色滑动跟随——三槽等分，激活槽滑入浅主题
        // 底色（AnimatedAlign 220ms ease-out），切换时平滑滑动。
        Stack(children: [
          if (_activeFilterSlot(f) >= 0)
            Positioned.fill(
              child: AnimatedAlign(
                duration: Motion.base,
                curve: Motion.springCurve,
                alignment: Alignment(_activeFilterSlot(f) - 1.0, 0),
                child: FractionallySizedBox(
                  widthFactor: 1 / 3,
                  child: Container(
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                    ),
                  ),
                ),
              ),
            ),
          Row(children: [
          Expanded(
            child: _filterCapsule(
              context,
              key: const Key('timeline-filter-author'),
              label: f.author.isEmpty
                  ? '范围'
                  : (me.byId(f.author)?.name ?? '范围'),
              active: f.author.isNotEmpty,
              onTap: () async {
                final picked = await showSelectionSheet<String>(
                  context: context,
                  title: '范围',
                  selected: f.author.isEmpty ? '' : f.author,
                  options: [
                    const SelectionOption(value: '', label: '两个人的时光'),
                    for (final u in me.users)
                      SelectionOption(value: u.id, label: u.name),
                  ],
                );
                if (picked != null) {
                  ref.read(timelineControllerProvider.notifier).setFilter(
                      f.copyWith(author: picked));
                }
              },
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _filterCapsule(
              context,
              key: const Key('timeline-filter-media'),
              label: f.media.isEmpty
                  ? '类型'
                  : (const {
                      'image': '照片',
                      'video': '视频',
                      'audio': '语音',
                    }[f.media] ?? '类型'),
              active: f.media.isNotEmpty,
              onTap: () async {
                final picked = await showSelectionSheet<String>(
                  context: context,
                  title: '类型',
                  selected: f.media.isEmpty ? '' : f.media,
                  options: const [
                    SelectionOption(value: '', label: '所有记录'),
                    SelectionOption(value: 'image', label: '照片'),
                    SelectionOption(value: 'video', label: '视频'),
                    SelectionOption(value: 'audio', label: '语音'),
                  ],
                );
                if (picked != null) {
                  ref.read(timelineControllerProvider.notifier).setFilter(
                      f.copyWith(media: picked));
                }
              },
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _filterCapsule(
              context,
              key: const Key('timeline-filter-date'),
              label: f.date.isEmpty ? '日期' : f.date,
              active: f.date.isNotEmpty,
              onTap: () async {
                final d = await showDirectDatePicker(
                    context: context,
                    initialDate:
                        DateTime.tryParse(f.date) ?? DateTime.now(),
                    firstDate: DateTime(2000),
                    lastDate: DateTime.now().add(const Duration(days: 365)));
                if (d != null) {
                  ref.read(timelineControllerProvider.notifier).setFilter(
                      f.copyWith(date: _fmt(d)));
                }
              },
            ),
          ),
          ]),
        ]),
        if (f.isActive) ...[
          const SizedBox(height: Spacing.gap),
          Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
            if (f.q.isNotEmpty) _chip(theme, '“${f.q}”'),
            if (f.author.isNotEmpty)
              _chip(theme, me.byId(f.author)?.name ?? '作者'),
            if (f.date.isNotEmpty) _chip(theme, f.date),
            if (f.media.isNotEmpty)
              _chip(theme, const {'image': '照片', 'video': '视频', 'audio': '语音'}[f.media] ?? f.media),
            ActionChip(
              label: Text('清除筛选（${f.activeCount}）',
                  style: theme.textTheme.labelSmall),
              onPressed: () {
                _qController.clear();
                ref.read(timelineControllerProvider.notifier).clearFilters();
              },
            ),
          ]),
        ],
      ]),
    );
  }

  /// 2.4.10 附录 B ③：当前激活筛选槽位（0 范围 / 1 类型 / 2 日期；
  /// 多个同时激活取第一个，指示块跟随其滑动）。
  int _activeFilterSlot(dynamic f) {
    if (f.author.isNotEmpty) return 0;
    if (f.media.isNotEmpty) return 1;
    if (f.date.isNotEmpty) return 2;
    return -1;
  }

  /// 2.4.1 第 7 项②：筛选胶囊（圆角 99、淡底、1px 边；生效筛选主题色描边）。
  Widget _filterCapsule(
    BuildContext context, {
    required Key key,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final glass = GlassThemeExtension.of(context);
    final reduced = glass.effectiveReduceTransparency(context);
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(AppRadius.pill),
      onTap: onTap,
      child: AnimatedContainer(
        duration: context.motionOn ? Motion.medium : Duration.zero,
        curve: Motion.springCurve,
        height: AppTouch.minTarget,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? Color.alphaBlend(cs.primary.withValues(alpha: dark ? .20 : .11), cs.surface)
              : reduced
              ? (dark ? cs.surfaceContainerHigh : cs.surface)
              : (dark
                  ? Colors.white.withValues(alpha: 0.14)
                  : Colors.white.withValues(alpha: 0.48)),
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(
            color: active
                ? cs.primary
                : (reduced
                    ? cs.outlineVariant
                    : Colors.white.withValues(alpha: dark ? 0.28 : 0.76)),
            width: active ? 1.5 : GlassStrokeTokens.cardRimWidth,
          ),
          boxShadow: reduced
              ? null
              : <BoxShadow>[
                  BoxShadow(
                    blurStyle: BlurStyle.outer,
                    color: Colors.black.withValues(alpha: dark ? 0.20 : 0.055),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                      color: active ? cs.primary : cs.onSurfaceVariant,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    )),
          ),
          const SizedBox(width: 4),
          Icon(Icons.expand_more_rounded,
              size: 16,
              color: active ? cs.primary : cs.onSurfaceVariant),
        ]),
        ),
      ),
    );
  }

  // 2.3.4：已激活筛选 chip 对齐 Web `.tabs button.active` 选中态（style.css:337）
  // ——soft 底 + primary 1px 描边 + primary-dark 字 + 600。
  Widget _chip(ThemeData theme, String label) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: theme.colorScheme.primaryContainer.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: theme.colorScheme.primary),
        ),
        child: Text(label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.w600,
            )),
      );

  // ── 列表（骨架/空态两套/无限滚动/末尾提示）─────────────────────────

  Widget _buildList(BuildContext context, MeData me, TimelineState chat,
      {bool dockHidden = false}) {
    if (chat.skeleton) return SkeletonSweep(child: _skeletonList(context));
    if (chat.posts.isEmpty) {
      // 空态两套（文案逐字对齐 Web timelinePage empty(...)）；
      // 首拉失败 → 统一可重试错误态（G14 收编：原页内 Text 散形态）。
      final filtered = chat.filter.isActive;
      final theme = Theme.of(context);
      if (chat.error != null) {
        return Center(
          child: AppErrorView(
            detail: chat.error!,
            onRetry: () => ref
                .read(timelineControllerProvider.notifier)
                .load(reset: true),
          ),
        );
      }
      return Center(
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(Icons.auto_stories_rounded, size: 44, color: theme.colorScheme.outline),
          const SizedBox(height: Spacing.md),
          Text(filtered ? '没有符合条件的记录' : '这一页，留给新的故事',
              style: AppType.title(theme)),
          const SizedBox(height: Spacing.gap),
          Text(
              filtered ? '换个条件，或清除筛选再试试。' : '可以发照片、文字、视频，或者留下一段声音。',
              style: AppType.caption(theme)),
        ]),
      );
    }
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return RefreshIndicator(
      color: cs.primary,
      backgroundColor:
          theme.brightness == Brightness.dark ? cs.surfaceContainerHigh : cs.surface,
      displacement: 60,
      onRefresh: _refresh,
      child: ListView.builder(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        scrollCacheExtent: const ScrollCacheExtent.pixels(600),
        // 2.8.4 缺陷二：底部留出 Dock（6+14+2+46+6 ≈ 74）+ 常规页边距，
        // 使最后一条能完整滚到 Dock 上沿之上，不再被悬浮栏盖住。
        // 3.1 第一轮 P0：搜索态 Dock 收起时占位同步回收（88 → 常规呼吸留白），
        // 结果区充分利用屏幕；键盘收起恢复 Dock 后留白回到 88，列表位置不跳。
        padding: EdgeInsets.only(
          bottom: (dockHidden ? Spacing.xxl : Spacing.pageBottom) +
              MediaQuery.paddingOf(context).bottom,
        ),
        // 🔴 G19 附带修复（原逻辑缺陷）：原 itemCount 只在 hasMore 或
        // loading&&!hasMore 时留尾槽，而「没有更多了」页脚要求
        // !hasMore && posts.isNotEmpty —— 恰好不占任何槽位 → 页脚在
        // 正常到底态永远不可达（真机从不出现）。补齐槽位还原页脚意图：
        // hasMore → 加载更多 spinner；!hasMore 且有内容 → 页脚。
        itemCount: chat.posts.length +
            ((chat.hasMore || chat.posts.isNotEmpty) ? 1 : 0),
        itemBuilder: (context, i) {
          if (i < chat.posts.length) {
            final record = chat.posts[i];
            Widget item = PostCard(
              key: ValueKey(record.id),
              record: record,
              me: me,
            );
            final highlight = context.motionOn &&
                i == 0 &&
                record.id == _refreshedTopId;
            if (highlight) {
              item = TweenAnimationBuilder<double>(
                tween: Tween(begin: 0.13, end: 0),
                duration: const Duration(milliseconds: 540),
                builder: (context, opacity, child) => DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: opacity),
                    borderRadius: BorderRadius.circular(AppRadius.lg),
                  ),
                  child: child,
                ),
                child: item,
              );
            }
            // 2.4.10 附录 B ③：筛选结果错峰淡入——仅在筛选激活时挂载 StaggerIn，
            // 常规滚动免去每张卡片创建 StaggerIn + AnimationController 的开销。
            if (chat.filter.isActive) {
              final epoch =
                  '${chat.filter.author}|${chat.filter.media}|${chat.filter.date}|${chat.filter.q}';
              item = StaggerIn(
                key: ValueKey('stg-$epoch-${record.id}'),
                index: i,
                enable: true,
                child: item,
              );
            }
            return item;
          }
          if (chat.error != null) {
            return TextButton(
              onPressed: () => ref.read(timelineControllerProvider.notifier)
                  .load(reset: chat.retryReset),
              child: Text(chat.retryReset ? '刷新失败，点此重试' : '加载更多失败，点此重试'),
            );
          }
          if (!chat.hasMore && chat.posts.isNotEmpty) {
            // G19（必改）：原 Colors.grey 未走主题、夜间不可控；
            // outline 与 2.1 基线「辅助文字 = outline」同源。
            final cs = Theme.of(context).colorScheme;
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Center(child: Text('没有更多了',
                  style: TextStyle(color: cs.outline))),
            );
          }
          return const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: SizedBox(
                width: 20, height: 20,
                child: CircularProgressIndicator(strokeWidth: 2))),
          );
        },
      ),
    );
  }

  /// 首屏骨架 3 卡（形状对齐 Web timelineSkeletonCards：34px 头像、名字/日期
  /// 两行、标题条 42%、正文条 100%/68%、16:10 媒体块）
  Widget _skeletonList(BuildContext context) {
    final theme = Theme.of(context);
    final lineColor = theme.colorScheme.surfaceContainerHighest;
    Widget line(double w, double h) => Container(
          width: w, height: h,
          decoration: BoxDecoration(color: lineColor, borderRadius: BorderRadius.circular(4)),
        );
    Widget card() => Container(
          margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          padding: const EdgeInsets.all(Spacing.cardPad),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(AppRadius.lg),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(width: 34, height: 34,
                  decoration: BoxDecoration(color: lineColor, shape: BoxShape.circle)),
              const SizedBox(width: 10),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                line(86, 15),
                const SizedBox(height: 4),
                line(112, 11),
              ]),
            ]),
            const SizedBox(height: 12),
            line(120, 15),
            const SizedBox(height: Spacing.gap),
            line(double.infinity, 14),
            const SizedBox(height: Spacing.gap),
            line(double.infinity, 14),
            const SizedBox(height: Spacing.gap),
            line(200, 14),
            const SizedBox(height: 10),
            AspectRatio(aspectRatio: 16 / 10,
                child: Container(
                    decoration: BoxDecoration(
                        color: lineColor, borderRadius: BorderRadius.circular(AppRadius.sm)))),
          ]),
        );
    return ListView(
      padding: EdgeInsets.zero,
      physics: const NeverScrollableScrollPhysics(),
      children: [card(), card(), card()],
    );
  }

  String _fmt(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
}
