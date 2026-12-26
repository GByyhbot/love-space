/// 相册页（2.9.8 统一 CustomScrollView + Sliver 虚拟化布局重构）：
/// · PageHeading(embedded: true) 随页滚出，配合 ShellPage 滚动渐显顶栏标题；
/// · 吸顶控制条（52dp，纯高不透明底色）：视图分段器 + 3/4 列密度切换 + 地图胶囊入口；
/// · 按相册分类：横滑封面卡（112dp）+ 精选副栏 + SliverGrid + 触底 loadMore 解 60 张截断；
/// · 按时间：无排序开关、固定按拍摄时间分月（SliverMainAxisGroup + 吸顶月头 + 底部快跳选择单）；
/// · 2.9.6 直传照片长按软删进回收站 + 2.9.8 首访提示条 + 长按微缩高亮与触觉反馈。
library;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/album/album_data.dart';
import '../../core/album/album_lock_service.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/local_video_poster.dart'
    show LocalVideoPosterCache, extractAndCacheRemoteVideoPoster;
import '../../core/sse/sse_client.dart';
import 'album_viewer_page.dart' show albumHeroRectTween;
import '../../core/theme/app_icons.dart';
import '../../core/theme/glass_tokens.dart' show GlassStrokeTokens;
import '../../core/theme/motion.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/error_view.dart';
import '../../core/ui/glass_dialog.dart';
import '../../core/ui/liquid_glass_menu.dart';
import '../../core/ui/hold_to_confirm.dart' show HoldToConfirmButton;
import '../../core/ui/page_heading.dart';
import '../../core/ui/selection_sheet.dart';
import '../../core/ui/stagger_in.dart' show StaggerIn;
import '../../core/ui/skeleton_sweep.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../chat/video_player_page.dart';
import '../settings/settings_state.dart' show spaceAppearanceProvider;
import '../settings/settings_widgets.dart'
    show SettingsSegmented, filledFieldDecoration, showFormSheet;
import '../timeline/photo_upload_sheet.dart';
import 'album_controller.dart';
import 'album_privacy_gate.dart';
import 'album_rendering.dart';
import 'album_cover_tile.dart';
import 'album_lock_sheets.dart';

const String _kLongPressHintPrefKey = 'album_longpress_hint_dismissed';
const double _kControlsHeaderHeight = 56;
const double _kMonthHeaderHeight = 38;
const double _kHintBarHeight = 36;
const double _kPickBannerHeight = 48;

/// 网格缩略图边长（兼容旧签名，委托至 albumGridCellSize）。
double albumCellSize(double screenWidth) => albumGridCellSize(screenWidth);

class AlbumPage extends ConsumerStatefulWidget {
  const AlbumPage({super.key, required this.active});
  final bool active;

  @override
  ConsumerState<AlbumPage> createState() => _AlbumPageState();
}

class _AlbumPageState extends ConsumerState<AlbumPage> {
  final ScrollController _gridScroll = ScrollController();
  final GlobalKey _headingKey = GlobalKey();
  bool _hintDismissed = true;
  String? _activeLongPressId;

  @override
  void initState() {
    super.initState();
    _gridScroll.addListener(_onGridScroll);
    Future.microtask(() {
      final ctrl = ref.read(albumControllerProvider.notifier);
      ctrl.bootstrap();
      ctrl.initGridColumns();
      ref.read(albumLockProvider.notifier).refreshStatus();
    });
    _loadHintPref();
  }

  @override
  void dispose() {
    _gridScroll.removeListener(_onGridScroll);
    _gridScroll.dispose();
    super.dispose();
  }

  Future<void> _loadHintPref() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final dismissed = prefs.getBool(_kLongPressHintPrefKey) ?? false;
      if (mounted && !dismissed) {
        setState(() => _hintDismissed = false);
      }
    } catch (_) {
      // 持久化不可用时保持隐藏
    }
  }

  Future<void> _dismissHint() async {
    if (!_hintDismissed && mounted) {
      setState(() => _hintDismissed = true);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kLongPressHintPrefKey, true);
    } catch (_) {
      // 写入失败不影响当前会话关闭
    }
  }

  void _onGridScroll() {
    if (!_gridScroll.hasClients) return;
    final pos = _gridScroll.position;
    if (pos.extentAfter > 300) return;
    final st = ref.read(albumControllerProvider);
    if (st.hasMore &&
        (st.nextCursor?.isNotEmpty ?? false) &&
        !st.loadingMore &&
        st.loadMoreError == null) {
      ref.read(albumControllerProvider.notifier).loadMore();
    }
  }

  /// 查看器翻页 → 网格在后台预滚动到该照片，保证返回时 Hero 落点在视口内。
  void _scrollToViewerIndex(int viewerIndex) {
    if (!_gridScroll.hasClients) return;
    final st = ref.read(albumControllerProvider);
    if (viewerIndex < 0 || viewerIndex >= st.photos.length || st.items.isEmpty) {
      return;
    }
    final gridIndex = st.items.indexOf(st.photos[viewerIndex]);
    if (gridIndex < 0) return;
    final cols = st.gridColumns;
    final spacing = cols == 4 ? 3.0 : 4.0;
    final cell = albumGridCellSize(
      MediaQuery.sizeOf(context).width,
      columns: cols,
      spacing: spacing,
    );
    final offset = albumGridScrollOffset(
      gridIndex,
      columns: cols,
      cellSize: cell,
      spacing: spacing,
      viewportHeight: _gridScroll.position.viewportDimension,
      maxScrollExtent: _gridScroll.position.maxScrollExtent,
    );
    _gridScroll.jumpTo(offset);
  }

  double _measureHeadingHeight() {
    final ctx = _headingKey.currentContext;
    final box = ctx?.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize) return box.size.height;
    return 74.0;
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(albumControllerProvider);
    final lockState = ref.watch(albumLockProvider);
    AlbumInfo? currentAlbum;
    if (st.selectedAlbum.isNotEmpty) {
      for (final a in st.albums) {
        if (a.id == st.selectedAlbum) {
          currentAlbum = a;
          break;
        }
      }
    }
    final showUnlockedBar = currentAlbum != null &&
        currentAlbum.isLocked &&
        lockState.isUnlocked(currentAlbum.lockMode);
    ref.listen(sseEventsProvider, (prev, next) {
      final ev = next.value;
      if (widget.active && (ev?.other == true || ev?.refresh == true)) {
        ref.read(albumControllerProvider.notifier).resetOnSseOther();
      }
    });
    ref.listen(albumViewerIndexProvider, (prev, next) {
      if (widget.active && st.view == AlbumView.byAlbum) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToViewerIndex(next);
        });
      }
    });

    final topInset = ShellChromeScope.topInsetOf(context);
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final picking = st.coverPickAlbum.isNotEmpty;
    final showHint = !_hintDismissed && !picking && st.items.isNotEmpty && !st.skeleton;

    return SafeArea(
      top: topInset == 0,
      bottom: false,
      child: PopScope(
        canPop: !picking,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) {
            ref.read(albumControllerProvider.notifier).cancelCoverPick();
          }
        },
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: Padding(
            padding: EdgeInsets.only(top: topInset),
            child: st.skeleton
                ? SkeletonSweep(child: _skeleton(context, st, bottomPad))
                : RefreshIndicator(
                    color: cs.primary,
                    backgroundColor: theme.brightness == Brightness.dark
                        ? cs.surfaceContainerHigh
                        : cs.surface,
                    onRefresh: () =>
                        ref.read(albumControllerProvider.notifier).load(),
                    child: CustomScrollView(
                      controller: _gridScroll,
                      physics: const AlwaysScrollableScrollPhysics(),
                      slivers: [
                        SliverToBoxAdapter(
                          child: Padding(
                            key: _headingKey,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: PageHeading(
                              chapter: JournalChapter.album,
                              title: '把喜欢的瞬间，装进口袋',
                              subtitle: '每一张照片，都是我们走过的日子。',
                              embedded: true,
                              trailing: _uploadAction(context, st),
                            ),
                          ),
                        ),
                        SliverPersistentHeader(
                          pinned: true,
                          delegate: _PinnedControlsDelegate(
                            view: st.view,
                            gridColumns: st.gridColumns,
                            selectedAlbum: st.selectedAlbum,
                            surfaceColor: Colors.transparent,
                            dividerColor: Colors.transparent,
                            onViewChanged: (v) => ref
                                .read(albumControllerProvider.notifier)
                                .setView(v),
                            onToggleDensity: () => ref
                                .read(albumControllerProvider.notifier)
                                .toggleGridColumns(),
                            onOpenMap: () => context.push('/album/map',
                                extra: {'album': st.selectedAlbum}),
                          ),
                        ),
                        if (st.loading && !st.skeleton)
                          SliverToBoxAdapter(
                            child: LinearProgressIndicator(
                              minHeight: 2,
                              color: cs.primary,
                              backgroundColor:
                                  cs.primary.withValues(alpha: 0.12),
                            ),
                          ),
                        if (st.error != null && st.items.isNotEmpty)
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              child: RefreshErrorRow(
                                detail: st.error!,
                                onRetry: () => ref.read(albumControllerProvider.notifier).load(),
                              ),
                            ),
                          ),
                        if (picking)
                          SliverToBoxAdapter(
                            child: _pickBanner(context, st),
                          ),
                        if (showUnlockedBar)
                          SliverToBoxAdapter(
                            child: _unlockedLockBanner(context, currentAlbum),
                          ),
                        if (showHint)
                          SliverToBoxAdapter(
                            child: _longPressHint(context),
                          ),
                        if (st.view == AlbumView.byAlbum)
                          ..._byAlbumSlivers(context, st, bottomPad)
                        else
                          ..._byTimeSlivers(
                            context,
                            st,
                            bottomPad,
                            showHint: showHint,
                            picking: picking,
                          ),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _uploadAction(BuildContext context, AlbumState st) {
    final cs = Theme.of(context).colorScheme;
    return IconButton.filled(
      key: const Key('album-upload-entry'),
      tooltip: '上传照片',
      constraints: const BoxConstraints(
        minWidth: AppTouch.minTarget,
        minHeight: AppTouch.minTarget,
      ),
      icon: Icon(Icons.add_a_photo_rounded, color: cs.onPrimary),
      onPressed: () => _openUpload(context, st.selectedAlbum),
    );
  }

  Future<void> _openUpload(BuildContext context, String selectedAlbum) async {
    final uploaded = await showPhotoUploadSheet(
      context,
      initialAlbum: selectedAlbum.isEmpty ? null : selectedAlbum,
    );
    if (uploaded == true && mounted) {
      await ref.read(albumControllerProvider.notifier).load();
    }
  }

  Widget _longPressHint(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      key: const Key('album-longpress-hint'),
      height: _kHintBarHeight,
      padding: const EdgeInsets.only(left: 16, right: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        border: Border(
          bottom: BorderSide(
              color: cs.outlineVariant.withValues(alpha: 0.35), width: 0.5),
        ),
      ),
      child: Row(children: [
        Icon(Icons.touch_app_outlined, size: 15, color: cs.primary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '长按照片可删除，点开大图也可管理',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall
                ?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(AppTouch.minTarget, 32),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: _dismissHint,
          child: const Text('知道了'),
        ),
      ]),
    );
  }

  /// 相册入口：横向滚动封面卡（112dp 高，82dp 宽）+ 新建相册卡。
  Widget _albumCoverRow(BuildContext context, AlbumState st) {
    final theme = Theme.of(context);
    final base = ref.watch(chatBaseProvider).value ?? '';
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    final lockState = ref.watch(albumLockProvider);
    final controller = ref.read(albumControllerProvider.notifier);
    final cards = <Widget>[
      _allPhotosCard(
          theme, st.selectedAlbum.isEmpty, () => controller.selectAlbum('')),
    ];
    for (final a in st.albums) {
      final lockedHidden = a.isLocked && !lockState.isUnlocked(a.lockMode);
      cards.add(_albumCoverCard(
        theme,
        album: a,
        base: base,
        headers: headers,
        selected: st.selectedAlbum == a.id,
        lockedHidden: lockedHidden,
        onTap: () => _selectAlbumWithLockCheck(context, a),
        onAction: (action) => _handleAlbumMenuAction(context, a, action),
      ));
    }
    cards.add(_createCard(theme, () => _showCreateAlbumDialog(context)));
    return SizedBox(
      height: 112,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
        scrollDirection: Axis.horizontal,
        itemCount: cards.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (_, i) => cards[i],
      ),
    );
  }

  Future<void> _selectAlbumWithLockCheck(
      BuildContext context, AlbumInfo album) async {
    if (album.isLocked) {
      final ok = await ensureAlbumLockUnlocked(
        context,
        ref,
        scope: album.lockMode,
        albumTitle: album.title,
      );
      if (!ok || !mounted) return;
    }
    await ref.read(albumControllerProvider.notifier).selectAlbum(album.id);
  }

  Widget _unlockedLockBanner(BuildContext context, AlbumInfo album) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      key: const Key('album-unlocked-banner'),
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.45),
        border: Border(
          bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
        ),
      ),
      child: Row(children: [
        Icon(
          album.isPersonal ? Icons.lock_person_rounded : Icons.lock_open_rounded,
          size: 16,
          color: cs.primary,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '已解锁 · ${album.lockMode.scopeTitle}（照片已从全部照片隐藏）',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(44, 32),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () => showAlbumLockSettingsSheet(
            context,
            ref,
            scope: album.lockMode,
            onLocked: () =>
                ref.read(albumControllerProvider.notifier).selectAlbum(''),
          ),
          child: const Text('安全设置'),
        ),
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(44, 32),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          onPressed: () {
            ref.read(albumLockProvider.notifier).lockScope(album.lockMode);
            ref.read(albumControllerProvider.notifier).selectAlbum('');
            ref.read(chatToastProvider.notifier).show(
                '已上锁「${album.title}」',
                tone: ChatToastTone.info);
          },
          child: const Text('上锁'),
        ),
      ]),
    );
  }

  Widget _allPhotosCard(ThemeData theme, bool selected, VoidCallback onTap) {
    final cs = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: 82,
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          color: selected
              ? cs.primaryContainer.withValues(alpha: 0.40)
              : (theme.brightness == Brightness.dark
                  ? Colors.white.withValues(alpha: 0.14)
                  : Colors.white.withValues(alpha: 0.46)),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
              color: selected
                  ? cs.primary
                  : Colors.white.withValues(
                      alpha: theme.brightness == Brightness.dark ? 0.28 : 0.76),
              width: selected ? 1.5 : GlassStrokeTokens.cardRimWidth),
          boxShadow: appleCardShadows(theme.brightness == Brightness.dark),
        ),
        child: Column(children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: selected
                    ? cs.primary.withValues(alpha: 0.08)
                    : cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Center(
                child: Icon(AppIcons.photo,
                    size: 24, color: selected ? cs.primary : cs.outline),
              ),
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Text('全部照片',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: selected ? cs.primary : cs.outline)),
        ]),
      ),
    );
  }

  List<SelectionOption<String>> _albumMenuOptions(AlbumInfo album) => [
        if (!album.isLocked) ...const [
          SelectionOption(value: 'lock_shared', label: '设为共享加密相册'),
          SelectionOption(value: 'lock_personal', label: '设为个人私密相册'),
        ] else ...[
          const SelectionOption(value: 'lock_settings', label: '密码与指纹/人脸设置'),
          const SelectionOption(value: 'unlock_off', label: '取消加密（转为普通相册）'),
        ],
        const SelectionOption(value: 'cover', label: '设为封面'),
        const SelectionOption(value: 'rename', label: '改名'),
        const SelectionOption(value: 'delete', label: '删除'),
      ];

  Future<void> _handleAlbumMenuAction(
    BuildContext context,
    AlbumInfo album,
    String action,
  ) async {
    final ctrl = ref.read(albumControllerProvider.notifier);
    if (action == 'cover') {
      if (album.isLocked) {
        final ok = await ensureAlbumLockUnlocked(
          context,
          ref,
          scope: album.lockMode,
          albumTitle: album.title,
        );
        if (!ok || !mounted) return;
      }
      await ctrl.startCoverPick(album.id);
    } else if (action == 'rename') {
      await _showRenameDialog(context, album);
    } else if (action == 'delete') {
      if (album.isLocked) {
        final ok = await ensureAlbumLockUnlocked(
          context,
          ref,
          scope: album.lockMode,
          albumTitle: album.title,
        );
        if (!ok || !mounted) return;
      }
      if (!context.mounted) return;
      await _showDeleteConfirm(context, album);
    } else if (action == 'lock_shared' || action == 'lock_personal') {
      final mode = action == 'lock_shared'
          ? AlbumLockMode.shared
          : AlbumLockMode.personal;
      final ok = await ensureAlbumLockUnlocked(
        context,
        ref,
        scope: mode,
        albumTitle: album.title,
      );
      if (!ok || !mounted) return;
      final err = await ctrl.setAlbumLockMode(album.id, mode);
      if (!mounted) return;
      ref.read(chatToastProvider.notifier).show(
          err == null ? '已设为${mode.scopeTitle}' : '设置失败：$err',
          tone: err == null ? ChatToastTone.success : ChatToastTone.error);
    } else if (action == 'lock_settings') {
      await showAlbumLockSettingsSheet(
        context,
        ref,
        scope: album.lockMode,
        onLocked: () {
          if (ref.read(albumControllerProvider).selectedAlbum == album.id) {
            ctrl.selectAlbum('');
          }
        },
      );
    } else if (action == 'unlock_off') {
      final ok = await ensureAlbumLockUnlocked(
        context,
        ref,
        scope: album.lockMode,
        albumTitle: album.title,
        forceVerify: true,
      );
      if (!ok || !mounted) return;
      final err = await ctrl.setAlbumLockMode(album.id, AlbumLockMode.none);
      if (!mounted) return;
      ref.read(chatToastProvider.notifier).show(
          err == null ? '已取消加密，转为普通相册' : '操作失败：$err',
          tone: err == null ? ChatToastTone.success : ChatToastTone.error);
    }
  }

  void _openAlbumMenu(BuildContext context, AlbumInfo album) async {
    final chosen = await showSelectionSheet<String>(
      context: context,
      title: album.title,
      selected: '',
      options: _albumMenuOptions(album),
    );
    if (!context.mounted || chosen == null) return;
    await _handleAlbumMenuAction(context, album, chosen);
  }

  Widget _albumCoverCard(
    ThemeData theme, {
    required AlbumInfo album,
    required String base,
    required Map<String, String>? headers,
    required bool selected,
    required bool lockedHidden,
    required VoidCallback onTap,
    required ValueChanged<String> onAction,
  }) {
    final cs = theme.colorScheme;
    final coverPlaceholder = Container(
      color: album.isLocked
          ? cs.primaryContainer.withValues(alpha: 0.45)
          : cs.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(
        lockedHidden
            ? (album.isPersonal ? Icons.lock_person_rounded : Icons.lock_rounded)
            : Icons.photo_album_rounded,
        size: 24,
        color: lockedHidden ? cs.primary : cs.outline,
      ),
    );
    return InkWell(
      onTap: onTap,
      onLongPress: () => _openAlbumMenu(context, album),
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: 82,
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          color: selected
              ? cs.primaryContainer.withValues(alpha: 0.35)
              : cs.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
              color: selected ? cs.primary : cs.outlineVariant,
              width: selected ? 1.5 : 1),
        ),
        child: Column(children: [
          Expanded(
            child: Stack(children: [
              AlbumCoverTile(
                base: base,
                headers: headers,
                coverMid: lockedHidden ? '' : album.cover,
                slot: 'album_cover_${album.id}',
                placeholder: coverPlaceholder,
                borderRadius: 14,
              ),
              if (album.isLocked)
                Positioned(
                  top: 4,
                  left: 4,
                  child: Container(
                    key: Key('album-lock-badge-${album.id}'),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Icon(
                      lockedHidden
                          ? (album.isPersonal
                              ? Icons.lock_person_rounded
                              : Icons.lock_rounded)
                          : Icons.lock_open_rounded,
                      size: 11,
                      color: Colors.white,
                    ),
                  ),
                ),
              Positioned(
                top: 4,
                right: 4,
                child: Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.45),
                    shape: BoxShape.circle,
                  ),
                  child: LiquidGlassPopupMenuButton<String>(
                    tooltip: '更多',
                    padding: EdgeInsets.zero,
                    iconSize: 16,
                    constraints: const BoxConstraints(),
                    icon: const Icon(Icons.more_horiz_rounded,
                        size: 15, color: Colors.white),
                    itemBuilder: (_) => [
                      for (final opt in _albumMenuOptions(album))
                        LiquidGlassMenuItem(
                          value: opt.value,
                          label: opt.label,
                          icon: switch (opt.value) {
                            'lock_shared' => Icons.lock_outline_rounded,
                            'lock_personal' => Icons.enhanced_encryption_outlined,
                            'lock_settings' => Icons.fingerprint_rounded,
                            'unlock_off' => Icons.lock_open_rounded,
                            'cover' => Icons.photo_outlined,
                            'rename' => Icons.drive_file_rename_outline_rounded,
                            'delete' => Icons.delete_outline_rounded,
                            _ => null,
                          },
                          destructive: opt.value == 'delete',
                        ),
                    ],
                    onSelected: onAction,
                  ),
                ),
              ),
            ]),
          ),
          const SizedBox(height: Spacing.xs),
          Text(album.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: selected ? cs.primary : cs.outline)),
        ]),
      ),
    );
  }

  Widget _createCard(ThemeData theme, VoidCallback onTap) {
    final cs = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: 82,
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.outlineVariant, style: BorderStyle.solid),
        ),
        child: Column(children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Center(
                child: Icon(AppIcons.add, size: 24, color: cs.primary),
              ),
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Text('新建相册',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(color: cs.primary)),
        ]),
      ),
    );
  }

  Widget _selectedAlbumBar(BuildContext context, AlbumState st) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final ctrl = ref.read(albumControllerProvider.notifier);
    final title = ctrl.albumTitle(st.selectedAlbum);
    final count = st.total > 0 ? st.total : st.items.length;
    AlbumInfo? current;
    for (final a in st.albums) {
      if (a.id == st.selectedAlbum) {
        current = a;
        break;
      }
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 36),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(children: [
          Flexible(
            child: Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium
                    ?.copyWith(fontWeight: FontWeight.w600)),
          ),
          const SizedBox(width: 6),
          Text('$count 项',
              style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
          const Spacer(),
          if (current != null)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => _openAlbumMenu(context, current!),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Text('管理',
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600)),
              ),
            ),
        ]),
      ),
    );
  }

/// 相册缩略图圆角（4 列 12dp、3 列 14dp），与查看器大图圆角同心衔接。
double albumThumbRadius(int cols) => cols == 4 ? 12.0 : 14.0;

  List<Widget> _byAlbumSlivers(
      BuildContext context, AlbumState st, double bottomPad) {
    final cols = st.gridColumns;
    final spacing = cols == 4 ? 3.0 : 4.0;
    final radius = albumThumbRadius(cols);
    final picking = st.coverPickAlbum.isNotEmpty;
    final items = st.items;
    final photoIndex = ref.watch(albumPhotoIndexProvider);
    final decodeWidth = albumDecodeWidth(MediaQuery.sizeOf(context).width,
        MediaQuery.devicePixelRatioOf(context), cols);
    final motion = ref.watch(spaceAppearanceProvider).motion;

    return [
      SliverToBoxAdapter(child: _albumCoverRow(context, st)),
      if (st.selectedAlbum.isNotEmpty)
        SliverToBoxAdapter(child: _selectedAlbumBar(context, st)),
      if (items.isEmpty && st.loading)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        )
      else if (items.isEmpty)
        SliverFillRemaining(
          hasScrollBody: false,
          child: _empty(
            context,
            filtered: st.selectedAlbum.isNotEmpty,
            error: st.error,
          ),
        )
      else ...[
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              mainAxisSpacing: spacing,
              crossAxisSpacing: spacing,
            ),
            delegate: SliverChildBuilderDelegate(
              (_, i) => RepaintBoundary(
                child: StaggerIn(
                  index: i,
                  enable: motion,
                  child: _Thumb(
                    item: items[i],
                    photoIndexOf: photoIndex[items[i]] ?? -1,
                    photosOnly: st.photos,
                    decodeWidth: decodeWidth,
                    coverPicking: picking,
                    radius: radius,
                    activeLongPress: _activeLongPressId == items[i].id,
                    onLongPress: (ctx, it) => _handlePhotoLongPress(ctx, it),
                  ),
                ),
              ),
              childCount: items.length,
            ),
          ),
        ),
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (ctx, _) => _paginationFooter(ctx, st),
            childCount: 1,
          ),
        ),
      ],
      SliverToBoxAdapter(
        child: SizedBox(height: Spacing.pageBottom + bottomPad),
      ),
    ];
  }

  List<Widget> _byTimeSlivers(
    BuildContext context,
    AlbumState st,
    double bottomPad, {
    required bool showHint,
    required bool picking,
  }) {
    final items = st.items;
    final cols = st.gridColumns;
    final spacing = cols == 4 ? 3.0 : 4.0;
    final radius = albumThumbRadius(cols);
    final groups = ref.watch(albumMonthsProvider);
    final photoIndex = ref.watch(albumPhotoIndexProvider);
    final decodeWidth = albumDecodeWidth(MediaQuery.sizeOf(context).width,
        MediaQuery.devicePixelRatioOf(context), cols);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final headerBg = cs.surface.withValues(alpha: 0.96);
    final screenWidth = MediaQuery.sizeOf(context).width;

    Future<void> jumpMonth(int currentIndex) async {
      final picked = await showSelectionSheet<int>(
        context: context,
        title: '跳到月份',
        selected: currentIndex,
        options: [
          for (var i = 0; i < groups.length; i++)
            SelectionOption(
              value: i,
              label: '${groups[i].label}（${groups[i].photos.length} 张）',
            ),
        ],
      );
      if (picked == null || !mounted || !_gridScroll.hasClients) return;
      final cell = albumGridCellSize(
        screenWidth,
        columns: cols,
        spacing: spacing,
      );
      final headerOffset = _measureHeadingHeight() +
          (picking ? _kPickBannerHeight : 0.0) +
          (showHint ? _kHintBarHeight : 0.0);
      final raw = monthGroupJumpOffset(
        groups,
        picked,
        columns: cols,
        cellSize: cell,
        spacing: spacing,
        headerHeight: _kMonthHeaderHeight,
        headerOffset: headerOffset,
      );
      final target = raw.clamp(0.0, _gridScroll.position.maxScrollExtent);
      await _gridScroll.animateTo(
        target,
        duration: Motion.base,
        curve: Motion.springCurve,
      );
    }

    return [
      if (items.isEmpty && st.loading)
        const SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        )
      else if (items.isEmpty)
        SliverFillRemaining(
          hasScrollBody: false,
          child: _empty(
            context,
            filtered: st.selectedAlbum.isNotEmpty,
            error: st.error,
          ),
        )
      else ...[
        for (var gi = 0; gi < groups.length; gi++)
          SliverMainAxisGroup(
            slivers: [
              SliverPersistentHeader(
                pinned: true,
                delegate: _MonthHeaderDelegate(
                  group: groups[gi],
                  backgroundColor: headerBg,
                  primaryColor: cs.primary,
                  outlineColor: cs.outline,
                  showJumpHint: groups.length >= 3,
                  onTap: groups.length >= 2 ? () => jumpMonth(gi) : null,
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(12, 0, 12, spacing),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: spacing,
                    crossAxisSpacing: spacing,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (_, i) {
                      final p = groups[gi].photos[i];
                      return RepaintBoundary(
                        child: _Thumb(
                          item: p,
                          photoIndexOf: photoIndex[p] ?? -1,
                          photosOnly: st.photos,
                          decodeWidth: decodeWidth,
                          coverPicking: picking,
                          radius: radius,
                          activeLongPress: _activeLongPressId == p.id,
                          onLongPress: (ctx, it) =>
                              _handlePhotoLongPress(ctx, it),
                        ),
                      );
                    },
                    childCount: groups[gi].photos.length,
                  ),
                ),
              ),
            ],
          ),
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (ctx, _) => _paginationFooter(ctx, st),
            childCount: 1,
          ),
        ),
      ],
      SliverToBoxAdapter(
        child: SizedBox(height: Spacing.pageBottom + bottomPad),
      ),
    ];
  }

  Widget _paginationFooter(BuildContext context, AlbumState st) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (st.hasMore &&
        (st.nextCursor?.isNotEmpty ?? false) &&
        !st.loadingMore &&
        st.loadMoreError == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_gridScroll.hasClients) return;
        final pos = _gridScroll.position;
        if (pos.hasContentDimensions &&
            (pos.maxScrollExtent <= 0 || pos.extentAfter <= 300)) {
          ref.read(albumControllerProvider.notifier).loadMore();
        }
      });
    }
    if (st.loadMoreError != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Flexible(
            child: Text(
              st.loadMoreError!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: () =>
                ref.read(albumControllerProvider.notifier).loadMore(),
            child: const Text('重试'),
          ),
        ]),
      );
    }
    if (st.loadingMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
          ),
          const SizedBox(width: 8),
          Text('加载更多照片…',
              style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
        ]),
      );
    }
    if (st.hasMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Center(
          child: TextButton(
            onPressed: () =>
                ref.read(albumControllerProvider.notifier).loadMore(),
            child: const Text('加载更多照片'),
          ),
        ),
      );
    }
    final total = st.total > 0 ? st.total : st.items.length;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: Text('共 $total 张照片',
            style: theme.textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
      ),
    );
  }

  Future<void> _handlePhotoLongPress(
      BuildContext context, PhotoItem item) async {
    final st = ref.read(albumControllerProvider);
    if (st.coverPickAlbum.isNotEmpty || item.recordId.isEmpty) {
      return;
    }
    HapticFeedback.mediumImpact();
    _dismissHint();
    if (mounted) setState(() => _activeLongPressId = item.id);
    try {
      await _confirmDeleteAlbumItem(context, item);
    } finally {
      if (mounted) setState(() => _activeLongPressId = null);
    }
  }

  /// 确认并软删相册直传照片或视频（限 album_only=true 且作者本人）。
  Future<bool> _confirmDeleteAlbumItem(
      BuildContext context, PhotoItem item) async {
    final myUserId = ref.read(albumCurrentUserIdProvider);
    final meta = await ref
        .read(albumControllerProvider.notifier)
        .ensureRecordMeta(item.recordId);
    if (!context.mounted) return false;
    if (!canDeleteAlbumPhoto(meta, myUserId)) return false;
    final kindLabel = item.isVideo ? '视频' : '照片';
    final msg = meta!.mediaCount > 1
        ? '这个$kindLabel与同批直传的共 ${meta.mediaCount} 项将进入回收站，回收站不会自动删除，可随时恢复。'
        : '删除后会进入回收站，回收站不会自动删除，可随时恢复。';
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dctx) => GlassDialog(
        title: Text('删除$kindLabel'),
        content: Text(msg),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: const Text('取消'),
          ),
          HoldToConfirmButton(onConfirm: () => Navigator.of(dctx).pop(true)),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return false;
    final err = await ref
        .read(albumControllerProvider.notifier)
        .deleteAlbumOnlyPhoto(item.recordId);
    if (!context.mounted) return false;
    ref.read(chatToastProvider.notifier).show(
        err ?? '已移入回收站（可在回收站随时恢复）',
        tone: err == null ? ChatToastTone.success : ChatToastTone.error);
    return err == null;
  }

  /// 新建相册弹层（可取消）：标题必填，可选普通 / 共享加密 / 个人私密，确认走 createAlbum。
  Future<void> _showCreateAlbumDialog(BuildContext context) async {
    final ctrl = TextEditingController();
    final formKey = GlobalKey<FormState>();
    var lockMode = AlbumLockMode.none;
    final submitted = await showFormSheet(
      context,
      title: '新建相册',
      saveLabel: '创建',
      cancelLabel: '取消',
      disposables: [ctrl],
      builder: (_) => StatefulBuilder(
        builder: (sctx, setLocal) {
          final theme = Theme.of(sctx);
          final cs = theme.colorScheme;
          return Form(
            key: formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('相册名称', style: theme.textTheme.labelSmall),
                const SizedBox(height: 6),
                TextFormField(
                  controller: ctrl,
                  autofocus: true,
                  maxLength: 100,
                  decoration: filledFieldDecoration(counterText: ''),
                  validator: (v) =>
                      (v ?? '').trim().isEmpty ? '相册名称不能为空' : null,
                ),
                const SizedBox(height: Spacing.md),
                Text('相册类型', style: theme.textTheme.labelSmall),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final m in AlbumLockMode.values)
                      ChoiceChip(
                        key: Key('create-album-mode-${m.wire}'),
                        label: Text(m.label),
                        selected: lockMode == m,
                        onSelected: (_) => setLocal(() => lockMode = m),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  switch (lockMode) {
                    AlbumLockMode.none => '公开可见，照片会同步展示在「全部照片」和照片地图。',
                    AlbumLockMode.shared =>
                      '双方可见入口，共用一套加密密码（可开本机指纹/人脸），照片隐藏于全部照片与地图。',
                    AlbumLockMode.personal =>
                      '仅自己可见入口与照片，伴侣看不到，使用个人独立密码（可开本机指纹/人脸）。',
                  },
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          );
        },
      ),
      onSave: (closeOk, _) {},
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final title = ctrl.text.trim();
        if (title.isEmpty) return false;
        if (lockMode.isLocked) {
          final lockCtrl = ref.read(albumLockProvider.notifier);
          if (!ref.read(albumLockProvider).loaded) {
            await lockCtrl.refreshStatus();
          }
          if (!context.mounted) return false;
          if (!ref.read(albumLockProvider).isConfigured(lockMode)) {
            final setOk = await showSetAlbumLockPasswordSheet(
              context,
              ref,
              scope: lockMode,
              isChange: false,
            );
            if (!setOk || !mounted) return false;
          }
        }
        final err = await ref
            .read(albumControllerProvider.notifier)
            .createAlbum(title, lockMode: lockMode);
        if (!mounted) return false;
        ref.read(chatToastProvider.notifier).show(
            err == null ? '已新建相册' : '新建失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
    if (submitted != true) return;
  }

  /// 相册改名弹层（可取消）：预填原标题，确认走 renameAlbum（回填铁律）。
  Future<void> _showRenameDialog(BuildContext context, AlbumInfo album) async {
    final ctrl = TextEditingController(text: album.title);
    final formKey = GlobalKey<FormState>();
    final submitted = await showFormSheet(
      context,
      title: '相册改名',
      saveLabel: '保存',
      cancelLabel: '取消',
      disposables: [ctrl],
      builder: (_) => Form(
        key: formKey,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('相册名称', style: Theme.of(context).textTheme.labelSmall),
          const SizedBox(height: 6),
          TextFormField(
            controller: ctrl,
            autofocus: true,
            maxLength: 100,
            decoration: filledFieldDecoration(counterText: ''),
            validator: (v) =>
                (v ?? '').trim().isEmpty ? '相册名称不能为空' : null,
          ),
        ]),
      ),
      onSave: (closeOk, _) {},
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final title = ctrl.text.trim();
        if (title.isEmpty) return false;
        final err = await ref
            .read(albumControllerProvider.notifier)
            .renameAlbum(album.id, title);
        if (!mounted) return false;
        ref.read(chatToastProvider.notifier).show(
            err == null ? '已保存' : '改名失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
    if (submitted != true) return;
  }

  /// 删除相册确认弹层（可取消，软删，服务端自动清归属）。
  Future<void> _showDeleteConfirm(BuildContext context, AlbumInfo album) async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dctx) => GlassDialog(
        title: const Text('删除相册'),
        content: Text(album.isPersonal
            ? '确定删除「${album.title}」吗？\n\n相册和其中的照片、视频及动态会一起移入回收站。恢复时请先恢复私密相册，再逐条恢复内容。'
            : '确定删除「${album.title}」吗？\n\n照片和视频将保留在全部照片里，恢复相册不会自动还原归类。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: const Text('取消'),
          ),
          HoldToConfirmButton(onConfirm: () => Navigator.of(dctx).pop(true)),
        ],
      ),
    );
    if (confirmed != true) return;
    final err = await ref
        .read(albumControllerProvider.notifier)
        .deleteAlbum(album.id);
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(
        err == null ? '已删除相册' : '删除失败：$err',
        tone: err == null ? ChatToastTone.success : ChatToastTone.error);
  }

  /// 选图态横幅：明示「点一张设为封面」，取消即退出（返回手势同效）。
  Widget _pickBanner(BuildContext context, AlbumState st) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.primaryContainer,
      child: SizedBox(
        height: _kPickBannerHeight,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
          child: Row(children: [
            Expanded(
              child: Text('点一张设为封面',
                  style: theme.textTheme.labelLarge
                      ?.copyWith(color: theme.colorScheme.onPrimaryContainer)),
            ),
            TextButton(
              onPressed: () =>
                  ref.read(albumControllerProvider.notifier).cancelCoverPick(),
              child: const Text('取消'),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _empty(BuildContext context,
      {required bool filtered, String? error}) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final st = ref.read(albumControllerProvider);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          CircleAvatar(
            radius: 34,
            backgroundColor: error != null ? cs.errorContainer : cs.primaryContainer,
            child: Icon(
              error != null ? Icons.cloud_off_rounded : Icons.photo_library_outlined,
              size: 32,
              color: error != null ? cs.onErrorContainer : cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(height: Spacing.md),
          Text(
            error != null
                ? '照片暂时没拉下来'
                : (filtered ? '这个相册还没有照片' : '还没有照片，先去记录第一刻吧'),
            style: AppType.title(theme),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: Spacing.gap),
          Text(
            error ??
                (filtered ? '可以上传照片进来，或先看看全部照片。' : '传几张照片，把喜欢的瞬间存进这里。'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: error != null ? cs.error : cs.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: Spacing.lg),
          if (error != null)
            FilledButton.tonal(
              onPressed: () =>
                  ref.read(albumControllerProvider.notifier).load(),
              child: const Text('重新加载'),
            )
          else if (filtered)
            Wrap(spacing: 10, runSpacing: 8, alignment: WrapAlignment.center, children: [
              FilledButton.tonal(
                onPressed: () => _openUpload(context, st.selectedAlbum),
                child: const Text('上传到本相册'),
              ),
              OutlinedButton(
                onPressed: () => ref
                    .read(albumControllerProvider.notifier)
                    .selectAlbum(''),
                child: const Text('查看全部照片'),
              ),
            ])
          else
            FilledButton.tonal(
              onPressed: () => _openUpload(context, ''),
              child: const Text('上传照片'),
            ),
        ]),
      ),
    );
  }

  Widget _skeleton(BuildContext context, AlbumState st, double bottomPad) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final fill = cs.surfaceContainerHighest;
    final cols = st.gridColumns;
    final spacing = cols == 4 ? 3.0 : 4.0;
    final radius = albumThumbRadius(cols);
    return CustomScrollView(
      physics: const NeverScrollableScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: PageHeading(
              chapter: JournalChapter.album,
              title: '把喜欢的瞬间，装进口袋',
              subtitle: '每一张照片，都是我们走过的日子。',
              embedded: true,
              trailing: _uploadAction(context, st),
            ),
          ),
        ),
        SliverPersistentHeader(
          pinned: true,
          delegate: _PinnedControlsDelegate(
            view: st.view,
            gridColumns: cols,
            selectedAlbum: st.selectedAlbum,
            surfaceColor: cs.surface.withValues(alpha: 0.96),
            dividerColor: cs.outlineVariant.withValues(alpha: 0.5),
            onViewChanged: (v) =>
                ref.read(albumControllerProvider.notifier).setView(v),
            onToggleDensity: () =>
                ref.read(albumControllerProvider.notifier).toggleGridColumns(),
            onOpenMap: () => context.push('/album/map',
                extra: {'album': st.selectedAlbum}),
          ),
        ),
        if (st.view == AlbumView.byAlbum) ...[
          SliverToBoxAdapter(
            child: SizedBox(
              height: 112,
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                scrollDirection: Axis.horizontal,
                itemCount: 3,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (_, _) => Container(
                  width: 82,
                  decoration: BoxDecoration(
                    color: fill,
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: cols,
                mainAxisSpacing: spacing,
                crossAxisSpacing: spacing,
              ),
              delegate: SliverChildBuilderDelegate(
                (_, _) => Container(
                  decoration: BoxDecoration(
                    color: fill,
                    borderRadius: BorderRadius.circular(radius),
                  ),
                ),
                childCount: 9,
              ),
            ),
          ),
        ] else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            sliver: SliverList(
              delegate: SliverChildListDelegate([
                for (var g = 0; g < 2; g++) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Container(
                      width: 110,
                      height: 16,
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                  ),
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: 6,
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: cols,
                      mainAxisSpacing: spacing,
                      crossAxisSpacing: spacing,
                    ),
                    itemBuilder: (_, _) => Container(
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(radius),
                      ),
                    ),
                  ),
                ],
              ]),
            ),
          ),
        SliverToBoxAdapter(
          child: SizedBox(height: Spacing.pageBottom + bottomPad),
        ),
      ],
    );
  }
}

class _PinnedControlsDelegate extends SliverPersistentHeaderDelegate {
  const _PinnedControlsDelegate({
    required this.view,
    required this.gridColumns,
    required this.selectedAlbum,
    required this.surfaceColor,
    required this.dividerColor,
    required this.onViewChanged,
    required this.onToggleDensity,
    required this.onOpenMap,
  });

  final AlbumView view;
  final int gridColumns;
  final String selectedAlbum;
  final Color surfaceColor;
  final Color dividerColor;
  final ValueChanged<AlbumView> onViewChanged;
  final VoidCallback onToggleDensity;
  final VoidCallback onOpenMap;

  @override
  double get minExtent => _kControlsHeaderHeight;

  @override
  double get maxExtent => _kControlsHeaderHeight;

  @override
  Widget build(
      BuildContext context, double shrinkOffset, bool overlapsContent) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final pinnedBg = overlapsContent
        ? appleCanvasColor(theme).withValues(alpha: dark ? 0.86 : 0.88)
        : surfaceColor;
    return Container(
      height: _kControlsHeaderHeight,
      decoration: BoxDecoration(
        color: pinnedBg,
        border: overlapsContent
            ? Border(
                bottom: BorderSide(
                  color: dividerColor == Colors.transparent
                      ? cs.outlineVariant.withValues(alpha: 0.35)
                      : dividerColor,
                  width: 0.5,
                ),
              )
            : null,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(children: [
        Expanded(
          child: SettingsSegmented<AlbumView>(
            segments: const [
              (AlbumView.byAlbum, '按相册分类'),
              (AlbumView.byTime, '按时间'),
            ],
            selected: view,
            onChanged: onViewChanged,
          ),
        ),
        const SizedBox(width: 8),
        // 3.1 第一轮（相册①）：辅操作统一控件尺寸——列数切换钮与右侧地图
        // 胶囊同构（36dp 高 pill + 44dp 最小触控约束），主操作留给视图分段器。
        Semantics(
          button: true,
          label: gridColumns == 3 ? '切到 4 列' : '切到 3 列',
          child: InkWell(
            key: const Key('album-grid-density'),
            borderRadius: BorderRadius.circular(AppRadius.pill),
            onTap: onToggleDensity,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: AppTouch.minTarget,
                minHeight: AppTouch.minTarget,
              ),
              child: Center(
                child: Container(
                  height: 36,
                  width: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: theme.brightness == Brightness.dark
                        ? Colors.white.withValues(alpha: 0.14)
                        : Colors.white.withValues(alpha: 0.46),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    border: Border.all(
                      color: Colors.white.withValues(
                        alpha:
                            theme.brightness == Brightness.dark ? 0.28 : 0.76,
                      ),
                      width: GlassStrokeTokens.cardRimWidth,
                    ),
                  ),
                  child: Icon(
                    gridColumns == 3
                        ? Icons.grid_view_rounded
                        : Icons.apps_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        Semantics(
          button: true,
          label: '照片地图',
          child: InkWell(
            key: const Key('album-map-entry'),
            borderRadius: BorderRadius.circular(AppRadius.pill),
            onTap: onOpenMap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minWidth: AppTouch.minTarget,
                minHeight: AppTouch.minTarget,
              ),
              child: Center(
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.42),
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                    border: Border.all(
                      color: Colors.white.withValues(
                        alpha:
                            theme.brightness == Brightness.dark ? 0.28 : 0.76,
                      ),
                      width: GlassStrokeTokens.cardRimWidth,
                    ),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.map_outlined, size: 18, color: cs.primary),
                    const SizedBox(width: 4),
                    Text(
                      '地图',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ]),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  @override
  bool shouldRebuild(_PinnedControlsDelegate oldDelegate) =>
      oldDelegate.view != view ||
      oldDelegate.gridColumns != gridColumns ||
      oldDelegate.selectedAlbum != selectedAlbum ||
      oldDelegate.surfaceColor != surfaceColor;
}

class _MonthHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _MonthHeaderDelegate({
    required this.group,
    required this.backgroundColor,
    required this.primaryColor,
    required this.outlineColor,
    required this.showJumpHint,
    this.onTap,
  });

  final PhotoMonthGroup group;
  final Color backgroundColor;
  final Color primaryColor;
  final Color outlineColor;
  final bool showJumpHint;
  final VoidCallback? onTap;

  @override
  double get minExtent => _kMonthHeaderHeight;

  @override
  double get maxExtent => _kMonthHeaderHeight;

  @override
  Widget build(
      BuildContext context, double shrinkOffset, bool overlapsContent) {
    final theme = Theme.of(context);
    return Material(
      color: backgroundColor,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: _kMonthHeaderHeight,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(children: [
            Container(width: 3, height: 14, color: primaryColor),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                group.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall?.copyWith(
                  color: primaryColor,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              '${group.photos.length} 张',
              style:
                  theme.textTheme.labelSmall?.copyWith(color: outlineColor),
            ),
            if (showJumpHint)
              Padding(
                padding: const EdgeInsets.only(left: 2),
                child: Icon(Icons.unfold_more_rounded,
                    size: 14, color: primaryColor),
              ),
          ]),
        ),
      ),
    );
  }

  @override
  bool shouldRebuild(_MonthHeaderDelegate oldDelegate) =>
      oldDelegate.group.key != group.key ||
      oldDelegate.group.photos.length != group.photos.length ||
      oldDelegate.showJumpHint != showJumpHint ||
      oldDelegate.backgroundColor != backgroundColor;
}

class _Thumb extends ConsumerWidget {
  const _Thumb({
    required this.item,
    required this.decodeWidth,
    required this.photoIndexOf,
    required this.photosOnly,
    required this.coverPicking,
    required this.radius,
    required this.activeLongPress,
    required this.onLongPress,
  });

  final PhotoItem item;
  final int decodeWidth;
  final int photoIndexOf;
  final List<PhotoItem> photosOnly;
  final bool coverPicking;
  final double radius;
  final bool activeLongPress;
  final void Function(BuildContext context, PhotoItem item) onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final base = ref.watch(chatBaseProvider).value ?? '';
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    if (item.isVideo) {
      return _VideoThumb(
        decodeWidth: decodeWidth,
        item: item,
        base: base,
        headers: headers,
        coverPicking: coverPicking,
        radius: radius,
        activeLongPress: activeLongPress,
        onLongPress: onLongPress,
      );
    }
    final cs = Theme.of(context).colorScheme;
    return AnimatedScale(
      scale: activeLongPress ? 0.94 : 1.0,
      duration: Motion.fast,
      child: Hero(
        tag: albumHeroTag(item.id),
        createRectTween: albumHeroRectTween,
        child: GestureDetector(
          onLongPress: coverPicking ? null : () => onLongPress(context, item),
          onTap: () async {
            if (coverPicking) {
              final toast = ref.read(chatToastProvider.notifier);
              final err = await ref
                  .read(albumControllerProvider.notifier)
                  .pickCover(item.id);
              if (!context.mounted) return;
              toast.show(err == null ? '已设为封面' : '设置失败：$err',
                  tone: err == null ? ChatToastTone.success : ChatToastTone.error);
              return;
            }
            ref.read(albumViewerIndexProvider.notifier).state =
                photoIndexOf.clamp(0, photosOnly.length - 1);
            final albumId = ref.read(albumControllerProvider).selectedAlbum;
            await context.push('/album/viewer', extra: {
              'photos': photosOnly,
              'index': photoIndexOf.clamp(0, photosOnly.length - 1),
              'albumId': albumId,
              'thumbnailRadius': radius,
            });
          },
          child: ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: Stack(fit: StackFit.expand, children: [
              CachedNetworkImage(
                imageUrl: mediaUrl(base, item.id),
                httpHeaders: headers,
                memCacheWidth: decodeWidth,
                fit: BoxFit.cover,
                width: double.infinity,
                height: double.infinity,
                fadeInDuration: Motion.base,
                placeholder: (_, _) =>
                    Container(color: cs.surfaceContainerHighest),
                errorWidget: (_, _, _) => Container(
                  color: cs.surfaceContainerHighest,
                  alignment: Alignment.center,
                  child: Icon(Icons.broken_image_outlined,
                      size: 22, color: cs.outline),
                ),
              ),
              if (activeLongPress) ...[
                DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(radius),
                    border: Border.all(color: cs.primary, width: 2),
                  ),
                ),
                Positioned(
                  top: 6,
                  right: 6,
                  child: Icon(Icons.check_circle_rounded,
                      size: 20, color: cs.primary),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

class _VideoThumb extends ConsumerWidget {
  const _VideoThumb({
    required this.item,
    required this.decodeWidth,
    required this.base,
    required this.headers,
    required this.coverPicking,
    required this.radius,
    required this.activeLongPress,
    required this.onLongPress,
  });

  final PhotoItem item;
  final int decodeWidth;
  final String base;
  final Map<String, String>? headers;
  final bool coverPicking;
  final double radius;
  final bool activeLongPress;
  final void Function(BuildContext context, PhotoItem item) onLongPress;

  Widget _fallback() {
    final localBytes = LocalVideoPosterCache.get(item.id);
    if (localBytes != null) {
      return Image.memory(
        localBytes,
        cacheWidth: decodeWidth,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
      );
    }
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[Color(0xFF28282D), Color(0xFF151518)],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isTest =
        WidgetsBinding.instance.runtimeType.toString().contains('Test');
    final cs = Theme.of(context).colorScheme;
    return AnimatedScale(
      scale: activeLongPress ? 0.94 : 1.0,
      duration: Motion.fast,
      child: GestureDetector(
        onLongPress: coverPicking ? null : () => onLongPress(context, item),
        onTap: coverPicking
            ? null
            : () => Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (pctx) => AlbumPrivacyGate(
                    albumId: item.album,
                    child: VideoPlayerPage(
                      mid: item.id,
                      canDelete: item.recordId.isEmpty
                          ? null
                          : () async {
                              final myUserId =
                                  ref.read(albumCurrentUserIdProvider);
                              final meta = await ref
                                  .read(albumControllerProvider.notifier)
                                  .ensureRecordMeta(item.recordId);
                              return canDeleteAlbumPhoto(meta, myUserId);
                            },
                      onDelete: item.recordId.isEmpty
                          ? null
                          : () async {
                              final meta = ref
                                  .read(albumControllerProvider)
                                  .recordMeta[item.recordId];
                              final msg = (meta?.mediaCount ?? 1) > 1
                                  ? '这个视频与同批直传的共 ${meta!.mediaCount} 项将进入回收站，回收站不会自动删除，可随时恢复。'
                                  : '删除后会进入回收站，回收站不会自动删除，可随时恢复。';
                              final confirmed = await showGlassDialog<bool>(
                                context: pctx,
                                builder: (dctx) => GlassDialog(
                                  title: const Text('删除视频'),
                                  content: Text(msg),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.of(dctx).pop(false),
                                      child: const Text('取消'),
                                    ),
                                    HoldToConfirmButton(
                                      onConfirm: () =>
                                          Navigator.of(dctx).pop(true),
                                    ),
                                  ],
                                ),
                              );
                              if (confirmed != true || !pctx.mounted) {
                                return false;
                              }
                              final err = await ref
                                  .read(albumControllerProvider.notifier)
                                  .deleteAlbumOnlyPhoto(item.recordId);
                              if (!pctx.mounted) return false;
                              ref.read(chatToastProvider.notifier).show(
                                  err ?? '已移入回收站（可在回收站随时恢复）',
                                  tone: err == null
                                      ? ChatToastTone.success
                                      : ChatToastTone.error);
                              return err == null;
                            },
                    ),
                  ),
                )),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(radius),
          child: Stack(fit: StackFit.expand, children: [
            ValueListenableBuilder<int>(
              valueListenable: LocalVideoPosterCache.revision,
              builder: (_, _, _) {
                final localBytes = LocalVideoPosterCache.get(item.id);
                if (localBytes != null) {
                  return Image.memory(
                    localBytes,
                    cacheWidth: decodeWidth,
                    fit: BoxFit.cover,
                    width: double.infinity,
                    height: double.infinity,
                    gaplessPlayback: true,
                  );
                }
                if (base.isEmpty || headers == null) {
                  return _fallback();
                }
                return CachedNetworkImage(
                  imageUrl: mediaUrl(base, item.id, preview: false, poster: true),
                  httpHeaders: headers,
                  memCacheWidth: decodeWidth,
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                  fadeInDuration: Motion.base,
                  placeholder: (_, _) => _fallback(),
                  errorWidget: (_, _, _) {
                    if (!isTest && base.isNotEmpty && headers != null) {
                      extractAndCacheRemoteVideoPoster(
                        mid: item.id,
                        videoUrl: mediaUrl(base, item.id, preview: true),
                        headers: headers!,
                      );
                    }
                    return _fallback();
                  },
                );
              },
            ),
            Center(
              child: Container(
                padding: const EdgeInsets.all(6),
                decoration: const BoxDecoration(
                    color: Colors.black45, shape: BoxShape.circle),
                child: const Icon(Icons.play_arrow_rounded,
                    color: Colors.white, size: 24),
              ),
            ),
            if (activeLongPress) ...[
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(radius),
                  border: Border.all(color: cs.primary, width: 2),
                ),
              ),
              Positioned(
                top: 6,
                right: 6,
                child: Icon(Icons.check_circle_rounded,
                    size: 20, color: cs.primary),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}
