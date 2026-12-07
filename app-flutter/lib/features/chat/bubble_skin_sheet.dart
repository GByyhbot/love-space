/// 气泡皮肤弹层（段三 · Step 9，对齐 Web bubblePicker；2.4.6 改按人）：
/// GET /api/bubbles 分组 tab（第 N 组）+ 网格分批渲染（BP_PAGE=90，滚到底续载）
/// + 预览行（左右两侧各自实际皮肤）+ 字色深/浅 + 作者互换 + 恢复默认。
/// 保存走按人端点 PUT /api/profile 的 bubble_skin/bubble_fg/bubble_swap
/// 三键（yang 2026-11-18 定案「各发各的」+ AskUserQuestion 拍板按人三键）——
/// 只换你发出的气泡，对方的由对方设置；硬性护栏：不得再走 PUT /api/space
/// 写空间字段（空间级 chat_bubble* 仅作渲染回退基底与 Web 数据源）。
/// 文案对照 Web：字色「气泡图有深有浅，按这张图选」；互换「气泡的装饰朝哪边，
/// 看着别扭就勾一下」；空素材「服务器上还没有气泡素材…」；计数「共 N 张 · 这一组 N 张」。
library;

import '../settings/settings_widgets.dart'
    show GlassActionBar, settingsSelectionBorder;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart';
import '../../core/cache/low_freq_cache.dart';
import '../../core/chat/chat_bubbles.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/chat_state.dart';
import '../auth/auth_state.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/jelly_switch.dart' show JellySwitch;
import 'chat_toast.dart' show ChatToastTone, chatToastProvider;
import 'skin_bubble.dart';
import '../../core/theme/tokens.dart';

Future<void> showBubbleSkinSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: false,
    shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.xl))),
    builder: (_) => const BubbleSkinSheet(),
  );
}

/// 气泡皮肤面板本体（2.4.0 设置拆分段公开化）：聊天页右上角 sheet 与
/// 设置独立页（chat_bubble_page）共用**同一组件与同一数据源**（GET
/// /api/bubbles 素材 + PUT /api/space 的 chat_bubble* 三键），任何一处
/// 修改另一处即时一致，绝不复制第二套实现。
/// [embedded] = true 时作为设置页内嵌面板：不渲染关闭钮、外层不固定
/// 68% 高（由页面 Scaffold 的有界 body 撑满），其余 UI 与保存链逐位一致。
class BubbleSkinSheet extends ConsumerStatefulWidget {
  const BubbleSkinSheet({super.key, this.embedded = false});

  final bool embedded;

  @override
  ConsumerState<BubbleSkinSheet> createState() => _BubbleSkinSheetState();
}

class _BubbleSkinSheetState extends ConsumerState<BubbleSkinSheet> {
  List<BubbleGroup> _groups = const [];
  String _pack = '';
  String _pick = '';
  String _fg = 'dark';
  bool _swap = true;
  ChatBubbleMode _mode = ChatBubbleMode.native;
  int _shown = 0; // 本组当前可见数（分批）
  bool _loading = true;
  bool _saving = false;
  final _gridController = ScrollController();

  @override
  void initState() {
    super.initState();
    final me = ref.read(authProvider.notifier).me;
    // 2.4.6 各发各的：面板读写的是「我的」按人皮肤三键（/api/me 的
    // me.user.bubble*）；空间级 chat_bubble* 只作渲染回退基底，不再从
    // 这里写入。fg/swap 初始值：按人未设时回退空间级现值。
    final spaceSkin = ChatSkin.fromSpace(me?.spaceRaw ?? const {});
    final user = me?.user;
    _pick = user?.bubbleSkin ?? '';
    _fg = (user == null || user.bubbleFg.isEmpty) ? spaceSkin.fg : user.bubbleFg;
    _swap = user?.bubbleSwap ?? spaceSkin.swap;
    _pack = _pick.split('/').first;
    final userId = user?.id ?? '';
    final overrideMode = ref.read(chatBubbleModeMapProvider)[userId];
    final resolvedSkin = ChatSkin.fromAuthor(
      skin: _pick,
      fg: _fg,
      swap: _swap,
      fallback: spaceSkin,
    );
    _mode = resolveMyBubbleMode(
      localOverride: overrideMode,
      resolvedSkin: resolvedSkin,
    );
    if (userId.isNotEmpty && overrideMode == null) {
      loadChatBubbleMode(userId, onLoaded: (m) {
        if (!mounted) return;
        ref.read(chatBubbleModeMapProvider.notifier).state = {
          ...ref.read(chatBubbleModeMapProvider),
          userId: m,
        };
        setState(() => _mode = m);
      });
    }
    _gridController.addListener(_onGridScroll);
    _load();
  }

  @override
  void dispose() {
    _gridController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final dio = await ref.read(dioProvider.future);
      final groups = await fetchBubbleGroups(dio);
      if (!mounted) return;
      setState(() {
        _groups = groups;
        _loading = false;
        if (groups.isNotEmpty) {
          if (!groups.any((g) => g.id == _pack)) _pack = groups.first.id;
          final g = _groups.firstWhere((x) => x.id == _pack);
          _shown = nextBubbleVisible(g.items.length, 0);
        }
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// 滚动到底续载（对齐 Web grid.onscroll：距底 180px 内 grow 一批）
  void _onGridScroll() {
    final g = _currentGroup;
    if (g == null || !_gridController.hasClients) return;
    final pos = _gridController.position;
    if (pos.pixels + pos.viewportDimension > pos.maxScrollExtent - 180) {
      final next = nextBubbleVisible(g.items.length, _shown);
      if (next != _shown) setState(() => _shown = next);
    }
  }

  BubbleGroup? get _currentGroup {
    for (final g in _groups) {
      if (g.id == _pack) return g;
    }
    return null;
  }

  void _switchPack(String id) {
    if (id == _pack) return;
    final g = _groups.firstWhere((x) => x.id == id);
    setState(() { _pack = id; _shown = nextBubbleVisible(g.items.length, 0); });
    if (_gridController.hasClients) _gridController.jumpTo(0);
  }

  /// 2.4.6 各发各的：保存走按人端点 PUT /api/profile（服务端强制只能改
  /// 自己，X-Love-Space: 1 由 dio 拦截器统一附加）；name/avatar 必填取现值。
  /// [clear]=true：bubble_skin 传空串，服务端把三键整体清空（恢复未设置，
  /// 渲染回退空间级）；硬性护栏：不得再走 PUT /api/space 写空间字段。
  // 2.4.10：改返 Future<bool> 供三连变驱动（pop 归 onSuccess；clear 路径
  // 走普通按钮不经 morph——恢复未设置是低风险操作，无需三连）。
  Future<bool> _save(
    ChatSkin skin, {
    bool clear = false,
    ChatBubbleMode? targetMode,
    bool popOnSuccess = false,
  }) async {
    if (_saving) return false;
    final me = ref.read(authProvider.notifier).me;
    if (me == null) return false;
    final nextMode = targetMode ??
        (clear ? ChatBubbleMode.none : ChatBubbleMode.skin);
    setState(() => _saving = true);
    try {
      final dio = await ref.read(dioProvider.future);
      final r = await dio.put('/api/profile', data: {
        'name': me.user.name,
        'avatar': me.user.avatar,
        ...(clear
            ? {'bubble_skin': ''}
            : {
                'bubble_skin': skin.skin,
                'bubble_fg': skin.fg,
                'bubble_swap': skin.swap,
              }),
      });
      // 段 A：validateAppStatus 放行 4xx——失败原文呈现，不 reload、不 pop
      // （照 wallpaper_sheet._save 同款结构，只补显式判）
      final err = writeResponseError(r);
      if (err != null) {
        if (mounted) {
          ref.read(chatToastProvider.notifier).show(err,
              tone: ChatToastTone.error);
        }
        return false;
      }
      ref.read(chatBubbleModeMapProvider.notifier).state = {
        ...ref.read(chatBubbleModeMapProvider),
        me.user.id: nextMode,
      };
      // ignore: discarded_futures
      saveChatBubbleMode(me.user.id, nextMode);
      await ref.read(authProvider.notifier).reload();
      ref.read(chatUiTickProvider.notifier).state++;
      if (mounted) {
        setState(() {
          _mode = nextMode;
          if (clear) _pick = '';
        });
        if (clear) {
          ref.read(chatToastProvider.notifier).show(
                nextMode == ChatBubbleMode.none
                    ? '已设为不使用气泡'
                    : '已切换为默认气泡',
                tone: ChatToastTone.success,
              );
          if (popOnSuccess && !widget.embedded) {
            Navigator.of(context).pop();
          }
        }
      }
      return true;
    } catch (e) {
      if (mounted) {
        ref.read(chatToastProvider.notifier).show(errorDetail(e),
            tone: ChatToastTone.error);
      }
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final base = ref.watch(chatBaseProvider).value;
    final total = _groups.fold<int>(0, (n, g) => n + g.count);
    final Widget body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.embedded)
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 4),
            child: Center(
              child: Container(
                width: 38,
                height: 4.5,
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.22),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
          ),
        // 头部：标题 + 副标题 + 关闭圆钮
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '聊天气泡',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '只换你发出的气泡，对方的由对方设置',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (!widget.embedded)
                AppleSheetCloseButton(
                  onPressed: () => Navigator.of(context).pop(),
                ),
            ],
          ),
        ),
        // 三档样式分段器（与 App 分段器口径一致：圆角 14 槽位 + 选中卡描边阴影）
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: _buildModeSegmented(theme, cs),
        ),
        // 中段主体可滚动，确保任意屏高零溢出，同时顶栏三档与底栏操作恒固定
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
              // 实时预览卡片（分组卡片口径：浅底圆角 16 + 细描边）
              _previewRow(theme, base),
              const SizedBox(height: 10),
              // 皮肤素材卡片区（组胶囊 tab + 4 列清爽网格）
              Container(
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.65),
                    width: 0.8,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 32,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: _groups.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(width: 6),
                                itemBuilder: (_, i) {
                                  final active = _groups[i].id == _pack;
                                  return InkWell(
                                    borderRadius: BorderRadius.circular(99),
                                    onTap: () => _switchPack(_groups[i].id),
                                    child: AnimatedContainer(
                                      duration:
                                          const Duration(milliseconds: 160),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                      ),
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: active
                                            ? cs.primary
                                            : cs.surfaceContainerHighest
                                                  .withValues(alpha: 0.7),
                                        borderRadius: BorderRadius.circular(99),
                                      ),
                                      child: Text(
                                        '第 ${i + 1} 组 · ${_groups[i].count}',
                                        style: theme.textTheme.labelMedium
                                            ?.copyWith(
                                              fontWeight: active
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                              color: active
                                                  ? cs.onPrimary
                                                  : cs.onSurfaceVariant,
                                            ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                          if (_groups.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Text(
                              '共 $total 张',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: cs.outline,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    Divider(
                      height: 1,
                      color: cs.outlineVariant.withValues(alpha: 0.55),
                    ),
                    SizedBox(
                      height: 216,
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 180),
                        opacity: _mode == ChatBubbleMode.skin ? 1.0 : 0.55,
                        child: _grid(theme, base),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              // 皮肤细节调节卡（字色分段 + 左右互换果冻开关）
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.65),
                    width: 0.8,
                  ),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Text(
                          '字色',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 10),
                        _fgPill(theme, cs, value: 'dark', label: '深色字'),
                        const SizedBox(width: 6),
                        _fgPill(theme, cs, value: 'light', label: '浅色字'),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '按气泡深浅选',
                            textAlign: TextAlign.right,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: cs.outline,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Divider(
                      height: 14,
                      color: cs.outlineVariant.withValues(alpha: 0.5),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '左右互换',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                '气泡装饰朝向不顺眼就切一下',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: cs.outline,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        JellySwitch(
                          value: _swap,
                          onChanged: (v) => setState(() => _swap = v),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
            ),
          ),
        ),
        // 底部统一操作栏（App 统一玻璃操作栏口径）
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          child: GlassActionBar(
            staticOnly: true,
            safeAreaBottom: false,
            cancelLabel: '不用皮肤',
            onCancel: _saving
                ? null
                : () => _save(
                      const ChatSkin(),
                      clear: true,
                      targetMode: ChatBubbleMode.none,
                      popOnSuccess: !widget.embedded,
                    ),
            saveLabel: '使用这个',
            onSave: () {},
            morphOnSave: _pick.isEmpty
                ? () async => false
                : () => _save(
                      ChatSkin(skin: _pick, fg: _fg, swap: _swap),
                      targetMode: ChatBubbleMode.skin,
                    ),
            onMorphSuccess: () => Navigator.of(context).pop(),
          ),
        ),
      ],
    );
    if (widget.embedded) return body;
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.80,
      child: body,
    );
  }

  Widget _buildModeSegmented(ThemeData theme, ColorScheme cs) {
    Widget seg({
      required Key key,
      required ChatBubbleMode mode,
      required IconData icon,
      required String label,
      required VoidCallback? onTap,
    }) {
      final selected = _mode == mode;
      return Expanded(
        child: GestureDetector(
          key: key,
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            decoration: BoxDecoration(
              color: selected ? cs.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(11),
              border: settingsSelectionBorder(cs, selected: selected),
              boxShadow: selected
                  ? [
                      BoxShadow(
                        blurRadius: 6,
                        offset: const Offset(0, 1),
                        color: Colors.black.withValues(alpha: 0.08),
                      ),
                    ]
                  : null,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 15,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? cs.primary : cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          seg(
            key: const Key('bubble-mode-none'),
            mode: ChatBubbleMode.none,
            icon: Icons.text_fields_rounded,
            label: '不使用气泡',
            onTap: _saving
                ? null
                : () => _save(
                      const ChatSkin(),
                      clear: true,
                      targetMode: ChatBubbleMode.none,
                    ),
          ),
          const SizedBox(width: 4),
          seg(
            key: const Key('bubble-mode-native'),
            mode: ChatBubbleMode.native,
            icon: Icons.chat_bubble_outline_rounded,
            label: '默认气泡',
            onTap: _saving
                ? null
                : () => _save(
                      const ChatSkin(),
                      clear: true,
                      targetMode: ChatBubbleMode.native,
                    ),
          ),
          const SizedBox(width: 4),
          seg(
            key: const Key('bubble-mode-skin'),
            mode: ChatBubbleMode.skin,
            icon: Icons.auto_awesome_rounded,
            label: '自定义皮肤',
            onTap: () => setState(() => _mode = ChatBubbleMode.skin),
          ),
        ],
      ),
    );
  }

  Widget _fgPill(
    ThemeData theme,
    ColorScheme cs, {
    required String value,
    required String label,
  }) {
    final selected = _fg == value;
    return InkWell(
      borderRadius: BorderRadius.circular(99),
      onTap: () => setState(() => _fg = value),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: selected
              ? cs.primaryContainer
              : cs.surfaceContainerHighest.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(99),
          border: settingsSelectionBorder(cs, selected: selected),
        ),
        child: Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? cs.onPrimaryContainer : cs.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  Widget _grid(ThemeData theme, String? base) {
    final cs = theme.colorScheme;
    if (_loading) return const Center(child: CircularProgressIndicator());
    final g = _currentGroup;
    if (g == null || g.items.isEmpty) {
      // 空素材文案对照 Web
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            '服务器上还没有气泡素材。把图放进数据卷的 bubbles/ 目录，按包分文件夹即可。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(color: cs.outline),
          ),
        ),
      );
    }
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    return GridView.builder(
      controller: _gridController,
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 4,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
      ),
      itemCount: _shown,
      itemBuilder: (context, i) {
        final name = g.items[i];
        final skinName = '${g.id}/$name';
        final selected = _mode == ChatBubbleMode.skin && _pick == skinName;
        return InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() {
            _pick = skinName;
            _mode = ChatBubbleMode.skin;
          }),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            decoration: BoxDecoration(
              color: selected
                  ? cs.primaryContainer.withValues(alpha: 0.38)
                  : cs.surface.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(12),
              border: settingsSelectionBorder(cs, selected: selected),
            ),
            padding: const EdgeInsets.all(4),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (base != null)
                  CachedNetworkImage(
                    imageUrl: bubbleSkinUrl(base, skinName),
                    fit: BoxFit.contain,
                    httpHeaders: headers,
                    cacheManager: LowFreqCacheManager.instance,
                    placeholder: (_, _) => const SizedBox(),
                    errorWidget: (_, _, _) => const SizedBox(),
                  ),
                if (selected)
                  Positioned(
                    right: 2,
                    top: 2,
                    child: Container(
                      width: 16,
                      height: 16,
                      decoration: BoxDecoration(
                        color: cs.primary,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.check_rounded,
                        size: 11,
                        color: cs.onPrimary,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 预览卡片（分组卡片容器 + 左右对比预览，保证「预览=实际」）。
  Widget _previewRow(ThemeData theme, String? base) {
    final cs = theme.colorScheme;
    final me = ref.read(authProvider.notifier).me;
    final spaceSkin = ChatSkin.fromSpace(me?.spaceRaw ?? const {});
    final partner =
        me?.users.where((u) => u.id != me.user.id).firstOrNull;
    final peerSkin = partner == null
        ? spaceSkin
        : ChatSkin.fromAuthor(
            skin: partner.bubbleSkin,
            fg: partner.bubbleFg,
            swap: partner.bubbleSwap,
            fallback: spaceSkin,
          );
    final pickSkin = _mode == ChatBubbleMode.skin
        ? ChatSkin(skin: _pick, fg: _fg, swap: _swap)
        : const ChatSkin();
    return Container(
      key: const Key('bubble-preview-card'),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.65),
          width: 0.8,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '效果预览',
                style: theme.textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              Text(
                _mode == ChatBubbleMode.none
                    ? '当前：不使用气泡'
                    : _mode == ChatBubbleMode.native
                        ? '当前：默认气泡'
                        : (_pick.isEmpty ? '请选择下方皮肤' : '当前：自定义皮肤'),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: cs.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (base == null)
            Center(
              child: Text(
                _mode == ChatBubbleMode.none
                    ? '无气泡纯文字'
                    : '未选择皮肤（使用默认气泡）',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.outline),
              ),
            )
          else
            Row(
              children: [
                Expanded(
                  child: _skinBubble(
                    theme,
                    base,
                    peerSkin,
                    mode: peerSkin.enabled
                        ? ChatBubbleMode.skin
                        : ChatBubbleMode.native,
                    mine: false,
                    label: peerSkin.enabled ? '这是对方说的' : '对方（默认气泡）',
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _skinBubble(
                    theme,
                    base,
                    pickSkin,
                    mode: _mode,
                    mine: true,
                    label: _mode == ChatBubbleMode.none
                        ? '无气泡纯文字'
                        : '我们的小气泡',
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _skinBubble(ThemeData theme, String base, ChatSkin skin,
      {required ChatBubbleMode mode, required bool mine, required String label}) {
    if (mode == ChatBubbleMode.none) {
      return Container(
        height: 62,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Text(label,
            maxLines: 2,
            textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: noBubbleTextStyle(
              theme,
              immersive: false,
              darkBackdrop: theme.brightness == Brightness.dark,
            )),
      );
    }
    if (!skin.enabled || mode == ChatBubbleMode.native) {
      final st = defaultChatBubbleStyle(
        theme,
        mine: mine,
        immersive: false,
        darkBackdrop: theme.brightness == Brightness.dark,
      );
      return Container(
        height: 62,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: st.background,
          border: Border.all(color: st.borderColor, width: 1),
          boxShadow: st.shadows,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Text(label,
            maxLines: 2, textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: st.textColor)),
      );
    }
    return SkinBubble(
      url: bubbleSkinUrl(base, skin.authorMessageUrl),
      fgLight: skin.fg == 'light',
      child: SizedBox(
        height: 24,
        child: Align(
          alignment: Alignment.center,
          child: Text(label,
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: skinTextStyle(theme.textTheme.bodySmall,
                  fgLight: skin.fg == 'light')),
        ),
      ),
    );
  }
}
