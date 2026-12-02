/// 相册页（条目 5 · 段 A 页与网格 + 段 B 查看器联动 + 段 C 增删改封面 + 段 D 视频专项）：
/// heading + 两视图 + 分类封面卡 + 3 列网格（preview=true + Cookie 头 +
/// 占位色渐显）+ 空态两套 + 骨架 + SSE other 重拉。
/// 段 B：缩略图 Hero tag ↔ 查看器双向；查看器翻页时通过 albumViewerIndexProvider
/// 通知本页**预滚动**到当前查看那张，保证返回时 Hero 落点正确（不闪黑/不跳图）。
/// 段 D：视频瓦片（?poster=true 首帧 + ▶ 角标）与照片同网格统一日期排序；
/// 视频点击走 VideoPlayerPage 全屏播放（不进照片查看器数据集，翻页仍只走照片）；
/// 选图态设封面（相册卡「⋯」→ 设为封面 → 点一张即设；返回/取消/换相册不误设）。
/// 顶部通知由 App 根部全局 ChatToastHost 统一承载（本页不再单独挂宿主）。
library;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/album/album_data.dart';
import '../../core/chat/chat_media.dart';
import '../../core/sse/sse_client.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../settings/settings_state.dart' show spaceAppearanceProvider;
import '../../core/ui/hold_to_confirm.dart' show HoldToConfirmButton;
import '../../core/ui/stagger_in.dart' show StaggerIn;
import '../chat/video_player_page.dart';
import 'album_controller.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/page_heading.dart';
import '../settings/settings_widgets.dart'
    show SettingsSegmented, filledFieldDecoration, showFormSheet;
import 'album_cover_tile.dart';
import '../timeline/composer_sheet.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/tokens.dart';
import '../../core/theme/typography.dart';

/// 网格缩略图尺寸（3 列）：cell = (屏宽 - 左右 32 - 两道 8) / 3
double albumCellSize(double screenWidth) => (screenWidth - 32 - 16) / 3;

class AlbumPage extends ConsumerStatefulWidget {
  const AlbumPage({super.key, required this.active});
  final bool active; // 当前 tab 是否为相册（SSE other 只在激活时重拉）

  @override
  ConsumerState<AlbumPage> createState() => _AlbumPageState();
}

class _AlbumPageState extends ConsumerState<AlbumPage> {
  final ScrollController _gridScroll = ScrollController();

  @override
  void initState() {
    super.initState();
    Future.microtask(() =>
        ref.read(albumControllerProvider.notifier).bootstrap());
  }

  @override
  void dispose() {
    _gridScroll.dispose();
    super.dispose();
  }

  /// 段 B：查看器翻页 → 网格在后台预滚动到该照片（无动画，避免与 Hero 打架）。
  /// 只在 3 列网格视图且滚动控制器已挂载时生效；按时间视图用 ensureVisible 的
  /// 等价偏移（列表分组高度不固定，采用行偏移近似，误差 ≤ 一行）。
  /// D 段：查看器索引按**仅照片**列表计（视频不进查看器数据集），先映射回
  /// 网格展示列表（items，含视频）里的位置再算行偏移。
  void _scrollToViewerIndex(int viewerIndex) {
    if (!_gridScroll.hasClients) return;
    final st = ref.read(albumControllerProvider);
    if (viewerIndex < 0 || viewerIndex >= st.photos.length || st.items.isEmpty) {
      return;
    }
    final gridIndex = st.items.indexOf(st.photos[viewerIndex]);
    if (gridIndex < 0) return;
    final cell = albumCellSize(MediaQuery.sizeOf(context).width);
    final offset = albumGridScrollOffset(
      gridIndex,
      cellSize: cell,
      spacing: 8,
      viewportHeight: _gridScroll.position.viewportDimension,
      maxScrollExtent: _gridScroll.position.maxScrollExtent,
    );
    _gridScroll.jumpTo(offset);
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(albumControllerProvider);
    // SSE other 且相册 tab 激活 → reset 重拉（对方上传/删除照片后刷出）
    ref.listen(sseEventsProvider, (prev, next) {
      final ev = next.value;
      if (widget.active && (ev?.other == true || ev?.refresh == true)) {
        ref.read(albumControllerProvider.notifier).resetOnSseOther();
      }
    });
    // 查看器翻页索引 → 预滚动（查看器仍打开时就对齐，pop 时 Hero 目标已在视口）
    ref.listen(albumViewerIndexProvider, (prev, next) {
      if (widget.active && st.view == AlbumView.byAlbum) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _scrollToViewerIndex(next);
        });
      }
    });

    final topInset = ShellChromeScope.topInsetOf(context);
    return SafeArea(
      top: topInset == 0,
      // D 段选图态：系统返回手势/返回键 = 取消选图（不误设封面），再按才退出 App
      child: PopScope(
        canPop: st.coverPickAlbum.isEmpty,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) {
            ref.read(albumControllerProvider.notifier).cancelCoverPick();
          }
        },
        child: Scaffold(
          backgroundColor: Colors.transparent,
          floatingActionButton: FloatingActionButton(
            tooltip: '上传照片',
            onPressed: () => _openUpload(context, st.selectedAlbum),
            child: const Icon(Icons.add_a_photo_rounded),
          ),
          body: Padding(
            padding: EdgeInsets.only(top: topInset),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _heading(context),
              _viewTabs(context, st),
              if (st.view == AlbumView.byTime) _sortBar(context, st),
              if (st.view == AlbumView.byAlbum) _albumCoverRow(context, st),
              Expanded(child: _body(context, st)),
            ]),
          ),
        ),
      ),
    );
  }

  /// 上传照片：FAB 打开官方 composer，预填当前相册（全部照片视图不预填）。
  /// 复用时光段二 composer 全链路：本地暂存 / client_id 幂等 / 顶部通知。
  void _openUpload(BuildContext context, String selectedAlbum) {
    showComposerSheet(context, initialAlbum: selectedAlbum);
  }

  Widget _heading(BuildContext context) {
    // 2.4.1 第 8 项①：删除标题行右侧「新建相册」按钮——新建入口转移到
    // 横滑相册条末尾「+ 新建」卡（原 _createCard，流程不变）。
    // 2.4.1 第 9 项：标题行统一引用共享 PageHeading 组件（393 宽一行放下）。
    return PageHeading(
      title: '把喜欢的瞬间，装进口袋',
      subtitle: '每一张照片，都是我们走过的日子。',
    );
  }

  Widget _viewTabs(BuildContext context, AlbumState st) {
    // 2.4.1 第 8 项③：分段器整行拉满（两选项各占 50%），样式同第 2 项
    // 分段器（SettingsSegmented 共用组件）。
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(children: [
        Expanded(
          child: SettingsSegmented<AlbumView>(
            segments: const [
              (AlbumView.byAlbum, '按相册分类'),
              (AlbumView.byTime, '按时间'),
            ],
            selected: st.view,
            onChanged: (v) =>
                ref.read(albumControllerProvider.notifier).setView(v),
          ),
        ),
        const SizedBox(width: 8),
        // 2.9.2 图片地图入口（规格 §3.2：二级页 push，系统返回回相册）
        IconButton(
          key: const Key('album-map-entry'),
          tooltip: '照片地图',
          icon: const Icon(Icons.map_outlined, size: 20),
          onPressed: () => context.push('/album/map',
              extra: {'album': st.selectedAlbum}),
        ),
      ]),
    );
  }

  /// 2.9.2 排序切换条（「按时间」视图内）：上传时间 / 拍摄时间。
  /// 默认 upload 严格按 media.created；taken 按 EXIF 拍摄时间、无时间沉底。
  Widget _sortBar(BuildContext context, AlbumState st) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
      child: Row(children: [
        Text('排序', style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: cs.onSurfaceVariant)),
        const SizedBox(width: 8),
        Expanded(
          child: SettingsSegmented<AlbumSort>(
            segments: const [
              (AlbumSort.upload, '按上传'),
              (AlbumSort.taken, '按拍摄'),
            ],
            selected: st.sort,
            onChanged: (v) =>
                ref.read(albumControllerProvider.notifier).setSort(v),
          ),
        ),
      ]),
    );
  }

  /// 相册入口（段 C）：横向滚动的封面卡网格——「全部照片」卡 + 各相册封面卡
  /// （LowFreqCache 单槽位显示封面，无封面走占位回退）+「+ 新建相册」卡。
  /// 每张相册卡带 ⋯ 菜单（改名/删除）；点卡进入该相册；点「全部照片」回到全部。
  Widget _albumCoverRow(BuildContext context, AlbumState st) {
    final theme = Theme.of(context);
    final base = ref.watch(chatBaseProvider).value ?? '';
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    final controller = ref.read(albumControllerProvider.notifier);
    final cards = <Widget>[
      _allPhotosCard(theme, st.selectedAlbum.isEmpty, () => controller.selectAlbum('')),
    ];
    for (final a in st.albums) {
      cards.add(_albumCoverCard(
        theme,
        album: a,
        base: base,
        headers: headers,
        selected: st.selectedAlbum == a.id,
        onTap: () => controller.selectAlbum(a.id),
        onSetCover: () => controller.startCoverPick(a.id),
        onRename: () => _showRenameDialog(context, a),
        onDelete: () => _showDeleteConfirm(context, a),
      ));
    }
    cards.add(_createCard(theme, () => _showCreateAlbumDialog(context)));
    return SizedBox(
      height: 132,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        scrollDirection: Axis.horizontal,
        itemCount: cards.length,
        separatorBuilder: (_, _) => const SizedBox(width: 10),
        itemBuilder: (_, i) => cards[i],
      ),
    );
  }

  Widget _allPhotosCard(ThemeData theme, bool selected, VoidCallback onTap) {
    final cs = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.card),
      child: Container(
        width: 88,
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          // 2.4.1 第 8 项④：选中态 = 主题色描边 + 淡紫底，禁止整卡实心紫。
          color: selected
              ? cs.primaryContainer.withValues(alpha: 0.35)
              : (theme.brightness == Brightness.dark
                  ? cs.surfaceContainerHigh
                  : cs.surface),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
              color: selected
                  ? cs.primary
                  : cs.outlineVariant.withValues(alpha: 0.5),
              width: selected ? 1.5 : 0.8),
          boxShadow: appleCardShadows(theme.brightness == Brightness.dark),
        ),
        child: Column(children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: selected
                    ? cs.primary.withValues(alpha: 0.08)
                    : cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(13) /* 2.4.1 网格圆角 13 */,
              ),
              child: Center(
                child: Icon(AppIcons.photo,
                    size: 28, color: selected ? cs.primary : cs.outline),
              ),
            ),
          ),
          const SizedBox(height: Spacing.gap),
          Text('全部照片',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                  color: selected ? cs.primary : cs.outline)),
        ]),
      ),
    );
  }

  Widget _albumCoverCard(
    ThemeData theme, {
    required AlbumInfo album,
    required String base,
    required Map<String, String>? headers,
    required bool selected,
    required VoidCallback onTap,
    required VoidCallback onSetCover,
    required VoidCallback onRename,
    required VoidCallback onDelete,
  }) {
    final cs = theme.colorScheme;
    final coverPlaceholder = Container(
      color: cs.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Icon(Icons.photo_album_rounded, size: 28, color: cs.outline),
    );
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.card),
      child: Container(
        width: 88,
        padding: const EdgeInsets.all(6),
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
                coverMid: album.cover,
                slot: 'album_cover_${album.id}',
                placeholder: coverPlaceholder,
                // 2.4.1 第 8 项④：封面圆角 14。
                borderRadius: 14,
              ),
              Positioned(
                top: -4,
                right: -4,
                child: PopupMenuButton<String>(
                  tooltip: '更多',
                  icon: Icon(Icons.more_horiz_rounded, size: 18,
                      color: cs.onSurface.withValues(alpha: 0.7)),
                  padding: EdgeInsets.zero,
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'cover', child: Text('设为封面')),
                    PopupMenuItem(value: 'rename', child: Text('改名')),
                    PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                  onSelected: (v) {
                    if (v == 'cover') {
                      onSetCover();
                    } else if (v == 'rename') {
                      onRename();
                    } else if (v == 'delete') {
                      onDelete();
                    }
                  },
                ),
              ),
            ]),
          ),
          const SizedBox(height: Spacing.gap),
          // 名称在封面下方居中（2.4.1 第 8 项④）。
          Text(album.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(
                  color: selected ? cs.primary : cs.outline)),
        ]),
      ),
    );
  }

  Widget _createCard(ThemeData theme, VoidCallback onTap) {
    final cs = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.card),
      child: Container(
        width: 88,
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(14),
          // 2.4.1 第 8 项②：虚线描边（与相册卡同尺寸同圆角）。
          border: Border.all(
              color: cs.outlineVariant,
              style: BorderStyle.solid),
        ),
        child: Column(children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(13) /* 2.4.1 网格圆角 13 */,
              ),
              child: Center(
                child: Icon(AppIcons.add, size: 28, color: cs.primary),
              ),
            ),
          ),
          const SizedBox(height: Spacing.gap),
          Text('新建相册',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(color: cs.primary)),
        ]),
      ),
    );
  }

  /// 新建相册弹层（可取消）：标题必填，确认走 createAlbum。
  /// 2.4.1 通则 A：底部表单 sheet。
  Future<void> _showCreateAlbumDialog(BuildContext context) async {
    final ctrl = TextEditingController();
    final formKey = GlobalKey<FormState>();
    final submitted = await showFormSheet(
      context,
      title: '新建相册',
      saveLabel: '创建',
      cancelLabel: '取消',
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
      // 2.4.10：保存走三连变。
      asyncSave: () async {
        if (!(formKey.currentState?.validate() ?? false)) return false;
        final title = ctrl.text.trim();
        if (title.isEmpty) return false;
        final err = await ref
            .read(albumControllerProvider.notifier)
            .createAlbum(title);
        if (!mounted) return false;
        ref.read(chatToastProvider.notifier).show(
            err == null ? '已新建相册' : '新建失败：$err',
            tone: err == null ? ChatToastTone.success : ChatToastTone.error);
        return err == null;
      },
    );
    if (submitted != true) return; // 取消/关闭：不动
  }

  /// 相册改名弹层（可取消）：预填原标题，确认走 renameAlbum（回填铁律）。
  /// 2.4.1 通则 A：底部表单 sheet。
  Future<void> _showRenameDialog(BuildContext context, AlbumInfo album) async {
    final ctrl = TextEditingController(text: album.title);
    final formKey = GlobalKey<FormState>();
    final submitted = await showFormSheet(
      context,
      title: '相册改名',
      saveLabel: '保存',
      cancelLabel: '取消',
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
      // 2.4.10：保存走三连变。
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

  /// 删除相册确认弹层（可取消，含 G5 口径）：软删，服务端自动清归属。
  Future<void> _showDeleteConfirm(BuildContext context, AlbumInfo album) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('删除相册'),
        content: Text(
            '确定删除「${album.title}」吗？\n\n照片会保留在全部照片里，但恢复相册不会自动还原照片的归类。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false), // 取消
            child: const Text('取消'),
          ),
          // 2.4.10 第 04 项：删除确认改长按确认。
          HoldToConfirmButton(onConfirm: () => Navigator.of(dctx).pop(true)),
        ],
      ),
    );
    if (confirmed != true) return; // 取消/关闭：不删
    final err = await ref
        .read(albumControllerProvider.notifier)
        .deleteAlbum(album.id);
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(
        err == null ? '已删除相册' : '删除失败：$err',
        tone: err == null ? ChatToastTone.success : ChatToastTone.error);
  }

  Widget _body(BuildContext context, AlbumState st) {
    if (st.skeleton) return _skeleton(context);
    final picking = st.coverPickAlbum.isNotEmpty;
    if (st.items.isEmpty) {
      return _empty(context, filtered: st.selectedAlbum.isNotEmpty, error: st.error);
    }
    final grid = st.view == AlbumView.byAlbum
        ? _albumGrid(context, st)
        : _timeList(context, st);
    if (!picking) return grid;
    return Column(children: [
      _pickBanner(context, st),
      Expanded(child: grid),
    ]);
  }

  /// D 段选图态横幅：明示「点一张设为封面」，取消即退出（返回手势同效）。
  Widget _pickBanner(BuildContext context, AlbumState st) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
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
    );
  }

  Widget _albumGrid(BuildContext context, AlbumState st) {
    final items = st.items;
    // 照片在「仅照片」列表里的位置（查看器数据集索引）；视频为 -1 不进查看器
    final photoIndex = <PhotoItem, int>{
      for (var i = 0; i < st.photos.length; i++) st.photos[i]: i,
    };
    final picking = st.coverPickAlbum.isNotEmpty;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return RefreshIndicator(
      color: cs.primary,
      backgroundColor:
          theme.brightness == Brightness.dark ? cs.surfaceContainerHigh : cs.surface,
      onRefresh: () => ref.read(albumControllerProvider.notifier).load(),
      child: GridView.builder(
        controller: _gridScroll, // 段 B：查看器翻页后预滚动，保证 Hero 落点
        padding: const EdgeInsets.fromLTRB(16, 4, 16, Spacing.pageBottom),
        itemCount: items.length,
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3, mainAxisSpacing: 8, crossAxisSpacing: 8),
        itemBuilder: (_, i) => StaggerIn(
          // 2.4.10 附录 B ①：首屏错峰入场（步进 40ms 封顶 600ms）。
          index: i,
          enable: ref.watch(spaceAppearanceProvider).motion,
          child: _Thumb(
            item: items[i],
            photoIndexOf: photoIndex[items[i]] ?? -1,
            photosOnly: st.photos,
            coverPicking: picking,
          ),
        ),
      ),
    );
  }

  Widget _timeList(BuildContext context, AlbumState st) {
    final items = st.items;
    final groups = groupPhotosByMonth(items, sort: st.sort);
    final photoIndex = <PhotoItem, int>{
      for (var i = 0; i < st.photos.length; i++) st.photos[i]: i,
    };
    final picking = st.coverPickAlbum.isNotEmpty;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return RefreshIndicator(
      color: cs.primary,
      backgroundColor:
          theme.brightness == Brightness.dark ? cs.surfaceContainerHigh : cs.surface,
      onRefresh: () => ref.read(albumControllerProvider.notifier).load(),
      child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, Spacing.pageBottom),
        // 2.9.2：末尾多一行——有下一页时显示加载态并触发 loadMore
        itemCount: groups.length + (st.hasMore || st.loadingMore ? 1 : 0),
        itemBuilder: (_, gi) {
          if (gi >= groups.length) {
            // 触底加载：构建到这一行即请求下一页（游标分页，服务端全序切片）
            WidgetsBinding.instance.addPostFrameCallback((_) {
              ref.read(albumControllerProvider.notifier).loadMore();
            });
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Center(
                child: SizedBox(
                  width: 18, height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
                ),
              ),
            );
          }
          final g = groups[gi];
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // 2.3.4（推广段一重做）：分组头补 3px primary 竖线 + primary-dark
            // 标题（style.css:626 分组头形态；primary-dark = primary 加深映射）。
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(children: [
                Container(
                    width: 3,
                    height: 16,
                    color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 8),
                Text(g.label,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    )),
              ]),
            ),
            for (final row in chunkPhotosForGrid(g.photos))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(children: [
                  for (final p in row)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: AspectRatio(
                          aspectRatio: 1,
                          child: _Thumb(
                              item: p,
                              photoIndexOf: photoIndex[p] ?? -1,
                              photosOnly: st.photos,
                              coverPicking: picking),
                        ),
                      ),
                    ),
                  // 不足 3 张时补齐占位，保证行内等比
                  for (var k = row.length; k < 3; k++)
                    const Expanded(
                        child: Padding(
                            padding: EdgeInsets.only(right: 8),
                            child: SizedBox())),
                ]),
              ),
          ]);
        },
      ),
    );
  }

  Widget _empty(BuildContext context,
      {required bool filtered, String? error}) {
    final theme = Theme.of(context);
    return Center(
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(Icons.photo_library_outlined, size: 44,
            color: theme.colorScheme.outline),
        const SizedBox(height: Spacing.md),
        Text(filtered ? '这个相册还没有照片' : '还没有照片，先去记录第一刻吧',
            style: AppType.title(theme)),
        const SizedBox(height: Spacing.gap),
        Text(filtered ? '换个相册，或看看全部照片。' : '在时光里发一张图，就会收进这里。',
            style: AppType.caption(theme)),
        if (error != null) ...[
          const SizedBox(height: 10),
          Text(error,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.error)),
        ],
      ]),
    );
  }

  Widget _skeleton(BuildContext context) {
    final c = Theme.of(context).colorScheme.surfaceContainerHighest;
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, Spacing.pageBottom),
      itemCount: 9,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3, mainAxisSpacing: 8, crossAxisSpacing: 8),
      itemBuilder: (_, i) => Container(
        decoration: BoxDecoration(
            color: c, borderRadius: BorderRadius.circular(12) /* 2.3.4 照片块圆角 12 */),
      ),
    );
  }
}

/// 网格瓦片（段 D 重构）：照片 = Hero + CachedNetworkImage + context.push
/// 打开甲档查看器；视频 = ?poster=true 首帧 + ▶ 角标，点击 Navigator.push
/// 全屏 VideoPlayerPage（不进查看器数据集、无 Hero）。
/// 选图态（段 D 搭载项）：照片点中即设为封面；视频不可当封面（点按禁用）。
class _Thumb extends ConsumerWidget {
  const _Thumb({
    required this.item,
    required this.photoIndexOf,
    required this.photosOnly,
    required this.coverPicking,
  });
  final PhotoItem item;
  /// 照片在 photosOnly（查看器数据集，仅照片）中的位置；视频为 -1。
  final int photoIndexOf;
  final List<PhotoItem> photosOnly;
  final bool coverPicking;

  Future<void> _handlePhotoLongPress(
      BuildContext context, WidgetRef ref, PhotoItem item) async {
    if (coverPicking || item.isVideo || item.recordId.isEmpty) return;
    final myUserId = ref.read(albumCurrentUserIdProvider);
    final meta = await ref
        .read(albumControllerProvider.notifier)
        .ensureRecordMeta(item.recordId);
    if (!context.mounted) return;
    if (!canDeleteAlbumPhoto(meta, myUserId)) return;
    final msg = meta!.mediaCount > 1
        ? '这张照片与同批直传的共 ${meta.mediaCount} 张照片将进入回收站，回收站不会自动删除，可随时恢复。'
        : '删除后会进入回收站，回收站不会自动删除，可随时恢复。';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: const Text('删除照片'),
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
    if (confirmed != true || !context.mounted) return;
    final err = await ref
        .read(albumControllerProvider.notifier)
        .deleteAlbumOnlyPhoto(item.recordId);
    if (!context.mounted) return;
    ref.read(chatToastProvider.notifier).show(
        err ?? '已移入回收站（可在回收站随时恢复）',
        tone: err == null ? ChatToastTone.success : ChatToastTone.error);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final base = ref.watch(chatBaseProvider).value ?? '';
    final headers = ref.watch(mediaCookieHeadersProvider).value;
    if (item.isVideo) {
      return _VideoThumb(
          item: item, base: base, headers: headers, coverPicking: coverPicking);
    }
    return Hero(
      tag: albumHeroTag(item.id),
      child: GestureDetector(
        onLongPress: coverPicking
            ? null
            : () => _handlePhotoLongPress(context, ref, item),
        onTap: () async {
          if (coverPicking) {
            // 选图态：点中即设为封面（选图态只在该相册内出现，照片必属该相册）
            final toast = ref.read(chatToastProvider.notifier);
            final err = await ref
                .read(albumControllerProvider.notifier)
                .pickCover(item.id);
            if (!context.mounted) return;
            toast.show(err == null ? '已设为封面' : '设置失败：$err',
                tone: err == null ? ChatToastTone.success : ChatToastTone.error);
            return;
          }
          // 打开前先把索引对齐到点开的这张（查看器 initState 会再写一次）
          ref.read(albumViewerIndexProvider.notifier).state =
              photoIndexOf.clamp(0, photosOnly.length - 1);
          // albumId 仅当正处于某个相册内才带上（全部照片视图不预填封面归属）
          final albumId = ref.read(albumControllerProvider).selectedAlbum;
          await context.push('/album/viewer',
              extra: {
                'photos': photosOnly,
                'index': photoIndexOf.clamp(0, photosOnly.length - 1),
                'albumId': albumId,
              });
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12) /* 2.3.4 照片块圆角 12 */,
          child: CachedNetworkImage(
            imageUrl: mediaUrl(base, item.id),
            httpHeaders: headers,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            fadeInDuration: Motion.base,
            placeholder: (_, _) => Container(
                color: Theme.of(context).colorScheme.surfaceContainerHighest),
            errorWidget: (_, _, _) => Container(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              alignment: Alignment.center,
              child: Icon(Icons.broken_image_outlined,
                  size: 22, color: Theme.of(context).colorScheme.outline),
            ),
          ),
        ),
      ),
    );
  }
}

/// 视频瓦片（段 D）：?poster=true 首帧（Cookie 头）+ ▶ 角标。
/// poster 加载失败（旧视频无首帧 404 等）→ 兜底占位（影片图标），不留黑瓦片。
/// 时长：服务端序列化 media 无 duration 字段（契约核实），本期不显示时长——
/// 「有时长则显示」的条件分支预留，时长来源接入后直接在此渲染。
class _VideoThumb extends ConsumerWidget {
  const _VideoThumb({
    required this.item,
    required this.base,
    required this.headers,
    required this.coverPicking,
  });
  final PhotoItem item;
  final String base;
  final Map<String, String>? headers;
  final bool coverPicking;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return GestureDetector(
      // 选图态封面须为照片：视频点按禁用，不误设
      onTap: coverPicking
          ? null
          : () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => VideoPlayerPage(mid: item.id))),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12) /* 2.3.4 照片块圆角 12 */,
        child: Stack(fit: StackFit.expand, children: [
          CachedNetworkImage(
            imageUrl: mediaUrl(base, item.id, preview: false, poster: true),
            httpHeaders: headers,
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
            fadeInDuration: Motion.base,
            placeholder: (_, _) => Container(
                color: theme.colorScheme.surfaceContainerHighest),
            errorWidget: (_, _, _) => Container(
              color: theme.colorScheme.surfaceContainerHighest,
              alignment: Alignment.center,
              child: Icon(Icons.movie_outlined,
                  size: 24, color: theme.colorScheme.outline),
            ),
          ),
          // ▶ 播放角标（对齐聊天侧 VideoCardView 样式）
          Center(
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration:
                  const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
              child: const Icon(Icons.play_arrow_rounded,
                  color: Colors.white, size: 24),
            ),
          ),
        ]),
      ),
    );
  }
}
