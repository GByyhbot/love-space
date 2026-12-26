/// 主框架（脚手架阶段 1）：底部导航五 Tab + 中央发布 + 首页等五页 IndexedStack。
/// SSE 已在认证后启动；首页显示连接状态与 /api/me 摘要，作为端到端打通的证明。
///
/// 2.3.1（视觉对齐 Web 试点段）：chrome 浮层重构（方案 A，web-visual-plan.md
/// 3.2① 定稿）——`bottomNavigationBar` 置 null，底栏改悬浮 Dock（距边 10、
/// radius 24、玻璃底 blur18 saturate1.25，见 web_chrome.dart，出处逐条标注）；
/// 顶栏三动作改 42×42 圆钮 + surface 外圈角标（style.css:278-287）。🔴 红线：
/// 五 tab 结构 / IndexedStack / 手势 / 路由 / provider 零变化，「角落」仍是
/// 第 5 tab；Dock 常驻 ShellPage Stack，push 覆盖自然遮住（盘点 3.2③）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../auth/auth_state.dart';
import '../../core/api/refresh_batch.dart';
import '../../core/api/api_client.dart' show dioProvider,offlineStore,recordsProvider,dashboardProvider,sessionScopeProvider;
import '../together/together_controller.dart';
import '../../core/chat/chat_repository.dart' show fetchLatestChats;
import '../../core/chat/chat_state.dart';
import '../../core/notify/notify_decision.dart' show chatNotifySnippet;
import '../../core/notify/notify_service.dart' show NotifyCoordinator, onAppResumedReload;
import '../../core/peer/peer_permissions.dart';
import '../../core/sse/sse_client.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/glass_luminance.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/ui/apple_ui.dart';
import '../../core/ui/motion_indexed_stack.dart';
import '../album/album_page.dart';
import '../album/album_controller.dart' show albumControllerProvider;
import '../timeline/timeline_controller.dart' show timelineControllerProvider;
import '../chat/chat_toast.dart' show chatToastProvider;
import '../home/home_page.dart';
import '../notify/system_unread_provider.dart';
import '../personal/personal_page.dart';
import '../settings/peer_permission_sheet.dart';
import '../timeline/composer_sheet.dart';
import '../timeline/photo_upload_sheet.dart';
import 'composer_drawer.dart';
import '../timeline/timeline_page.dart';
import '../together/together_page.dart';
import '../update/update_service.dart'
    show autoCheckSilently, purgeApkCache;
import 'shell_nav_state.dart'
    show ShellTabRequest, shellTabRequestProvider, timelineSearchFocusedProvider;
import 'web_chrome.dart';

class ShellPage extends ConsumerStatefulWidget {
  const ShellPage({super.key});

  @override
  ConsumerState<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends ConsumerState<ShellPage> {
  int _tab = 0;
  bool _drawerOpen = false;
  String _lastBannerChatId = '';
  late final _banners = RefreshBatch(_showInAppChatBanner);

  /// 各 Tab 的滚动收起进度（0.0 = 顶部展开，1.0 = 滚过页头后紧凑标题淡入顶栏）。
  /// 通过 [_activeCollapse] 局部驱动顶栏，避免滚动期间触发整棵 ShellPage 重建。
  final List<double> _collapseByTab = <double>[0, 0, 0, 0, 0];
  final ValueNotifier<double> _activeCollapse = ValueNotifier<double>(0.0);

  static const List<String> _tabTitles = <String>[
    '首页',
    '时光',
    '相册',
    '我们',
    '角落',
  ];

  late final _home = HomePage(onGoTab: _selectTab);

  void _selectTab(int tab) {
    if (tab == _tab) return;
    _activeCollapse.value = _collapseByTab[tab];
    setState(() => _tab = tab);
  }

  bool _onTabScroll(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification is ScrollMetricsNotification) return false;
    if (notification.metrics.axis != Axis.vertical) return false;
    final next = ((notification.metrics.pixels - 16) / 36).clamp(0.0, 1.0);
    final prev = _collapseByTab[_tab];
    final atEdge = (next == 0.0 && prev != 0.0) || (next == 1.0 && prev != 1.0);
    if (atEdge || (next - prev).abs() > 0.04) {
      _collapseByTab[_tab] = next;
      _activeCollapse.value = next;
    }
    return false;
  }

  @override
  void initState() {
    final pendingTab = ref.read(shellTabRequestProvider);
    if (pendingTab != null && pendingTab.tab >= 0 && pendingTab.tab <= 4) {
      _tab = pendingTab.tab;
    }
    // 2.5.9 条目二时机①：回前台必刷回调注入（NotifyCoordinator 生命周期上报处调用）
    onAppResumedReload = () {
      if (mounted) _recover().catchError((Object _){});
    };
    super.initState();
    // 认证后启动 SSE（脚手架打底；聊天页阶段直接复用 events 流）
    Future.microtask(() {
      if (mounted) {
        ref.read(sseProvider.notifier).startWithLifecycle(WidgetsBinding.instance);
      }
    });
    // 2.4.5 甲组：进入主框架（已登录态）→ 服务配置注入 + 拉起前台服务 +
    // 生命周期/线路跟随上报 + 消费服务判定结果。登出时 dispose → leaveShell。
    Future.microtask(() async {
      try {
        if (mounted) await NotifyCoordinator.instance.enterShell(ref);
      } catch (_) {
        // 通知装配失败绝不影响主链（无权限/插件异常等）
      }
    });
    // 2.4.3 提交三 + 3.7.8 启动优化：APK 缓存清理与静默检查更新延后到首帧渲染后执行，
    // 不与冷启动首屏渲染及核心接口争抢磁盘 I/O 与连接；首次安装权限引导同在首帧后跑。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _checkFirstInstallPermissions();
      Future<void>(() async {
        try {
          await purgeApkCache();
          final info = await PackageInfo.fromPlatform();
          if (!mounted) return;
          await autoCheckSilently(ref, context, info.version);
        } catch (_) {
          // 自动检查异常绝不影响启动/首页
        }
      });
    });
  }

  Future<void> _checkFirstInstallPermissions() async {
    try {
      final snap = await peerPermissionStatus();
      if (!mounted) return;
      if (!await shouldShowFirstInstallPermissionGuide(snap) || !mounted) {
        return;
      }
      await markFirstInstallPermissionGuideDone();
      if (!mounted) return;
      await showPeerPermissionGuideSheet(
        context,
        initialSnapshot: snap,
        isFirstInstall: true,
      );
    } catch (_) {
      // 权限引导异常绝不影响主链
    }
  }

  // 「记录此刻」改 Dock 内展开（机主 2026-12-03 定稿）：不再另起底部
  // 弹层，展开/收起由 WebDock 本体动画承担，壳层只持开关状态。
  void _openComposerDrawer() {
    if (_drawerOpen) return;
    setState(() => _drawerOpen = true);
  }

  void _closeComposerDrawer() {
    if (!_drawerOpen) return;
    setState(() => _drawerOpen = false);
  }

  /// 六格映射与原弹层完全一致（数据流/请求零变化）：先收起面板再执行。
  void _onComposerPick(ComposerDrawerAction action) {
    _closeComposerDrawer();
    switch (action) {
      case ComposerDrawerAction.post:
        showComposerSheet(context);
      case ComposerDrawerAction.photo:
        showPhotoUploadSheet(context);
      case ComposerDrawerAction.mood:
        context.push('/together/mood');
      case ComposerDrawerAction.diary:
        context.push('/personal/diary-form');
      case ComposerDrawerAction.surprise:
        context.push('/personal/surprise-form');
      case ComposerDrawerAction.ledger:
        context.push('/together/ledger');
    }
  }

  Future<void>? _recovering;
  Future<void> _recover()=>_recovering??=_performRecovery().whenComplete(()=>_recovering=null);
  Future<void> _performRecovery() async {
    final wasOffline=offlineStore.offline;
    await ref.read(authProvider.notifier).reload();
    if(!mounted || offlineStore.offline)return;
    final user=ref.read(authProvider.notifier).me?.user.id;
    if(user==null || user.isEmpty)return;
    final dio=await ref.read(dioProvider.future);
    if(!mounted || offlineStore.owner!=user)return;
    if(wasOffline){
      ref.invalidate(recordsProvider);
      ref.invalidate(dashboardProvider);
      ref.read(timelineControllerProvider.notifier).resetOnSseOther();
      ref.read(albumControllerProvider.notifier).resetOnSseOther();
      ref.read(togetherControllerProvider.notifier).resetOnSseOther();
    }
    final done=await offlineStore.flush(dio,user);
    if(!mounted || offlineStore.owner!=user)return;
    if(done>0){
      ref.read(chatToastProvider.notifier).show('已同步 $done 笔账单');
      ref.read(togetherControllerProvider.notifier).resetOnSseOther();
    }
    if(!ref.read(chatPageActiveProvider)){
      final store=await ref.read(chatPersistenceProvider.future);
      final pending=await store.loadPending();
      if(mounted && offlineStore.owner==user && pending.any((p)=>p.retryable||!p.failed)){
        await ref.read(chatControllerProvider.notifier).bootstrap(user);
      }
      return;
    }
    if(ref.read(chatPageActiveProvider)){
      final ctrl=ref.read(chatControllerProvider.notifier);
      await ctrl.reconcile();
      if(mounted && ref.read(chatPageActiveProvider))await ctrl.markRead();
    }
  }

  Future<void> _showInAppChatBanner() async {
    if (!mounted || ref.read(chatPageActiveProvider)) return;
    final scope = ref.read(sessionScopeProvider);
    bool current() => mounted && ref.read(sessionScopeProvider) == scope &&
        !ref.read(chatPageActiveProvider);
    final me = ref.read(authProvider.notifier).me;
    if (me == null) return;
    try {
      final dio = await ref.read(dioProvider.future);
      if (!current()) return;
      final latest = await fetchLatestChats(dio, limit: 1);
      if (!current() || latest.isEmpty) return;
      final r = latest.first;
      if (r.author == me.user.id || r.id == _lastBannerChatId) return;
      _lastBannerChatId = r.id;
      final sender = me.byId(r.author);
      final senderName = (sender?.name ?? '').trim().isNotEmpty
          ? sender!.name
          : 'Ta';
      ref.read(chatToastProvider.notifier).showBanner(
            senderName: senderName,
            text: chatNotifySnippet(r),
            avatarId: sender?.avatar ?? '',
            avatarSlotPrefix: 'avatar:${sender?.id ?? r.author}',
            onTap: () {
              if (current()) {
                context.push('/messages');
              }
            },
          );
    } catch (_) {
      // 网络失败或测试桩未挂载聊天列表时静默跳过，不干扰角标刷新。
    }
  }

  @override
  void dispose() {
    _banners.clear();
    onAppResumedReload = null;
    _activeCollapse.dispose();
    // 2.4.5 甲组：退出主框架（登出/会话失效被 redirect 走）→ 停服务（未登录不空跑）
    NotifyCoordinator.instance.leaveShell();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ShellTabRequest?>(shellTabRequestProvider, (prev, next) {
      if (next != null &&
          next.seq != prev?.seq &&
          next.tab >= 0 &&
          next.tab <= 4 &&
          next.tab != _tab) {
        _selectTab(next.tab);
      }
    });
    // SSE chat 事件（聊天页未打开时）→ 重拉 me 更新未读角标（Web syncBadge 同口径），
    // 并通过全局 ChatToastHost 弹出顶部消息横幅（ui-motion #57）；
    // 页面已打开时由聊天页自己对账 + 清未读，不需要动角标也不弹横幅。
    ref.listen(sseEventsProvider, (prev, next) {
      if (next.value?.chat == true && !ref.read(chatPageActiveProvider)) {
        ref.read(authProvider.notifier).reload();
        _banners.request();
      }
    });
    // 2.5.9 条目二时机②：SSE 每次（重）连接成功 → 补一次 reload，
    // 堵断线期间漏掉的事件（回前台 resume 由 NotifyCoordinator 上报 + reload）
    ref.listen(sseProvider, (prev, next) {
      if (next.phase == SsePhase.connected &&
          prev?.phase != SsePhase.connected) {
        _recover().catchError((Object _){});
      }
    });
    // 2.5.9 条目二时机③：退出聊天页 → reload 一次（页内新消息已在页内呈现，
    // 角标回到服务端真实值）
    ref.listen(chatPageActiveProvider, (prev, next) {
      if (prev == true && next == false) {
        ref.read(authProvider.notifier).reload();
      }
    });
    final unread = ref.watch(chatUnreadProvider);
    // 3.1 第一轮 P0：时光搜索态（键盘升起）→ 收起主 Dock；键盘收起/失焦恢复。
    // 只服务搜索态，聊天页/评论弹层输入贴随在覆盖页，不经此 provider。
    final searchFocused = ref.watch(timelineSearchFocusedProvider);
    final dockHidden =
        _tab == 1 && searchFocused && MediaQuery.viewInsetsOf(context).bottom > 0;
    // 🔴 段 A：铃铛用「系统未读」/api/me 的 unread（main.py:723），私聊用
    // chatUnreadProvider 的 chat_unread；两个字段严格区分，别写反。
    final systemUnread = ref.watch(systemUnreadProvider);
    ref.watch(authProvider);
    final me = ref.read(authProvider.notifier).me;
    final theme = Theme.of(context);
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight;
    // IndexedStack 常驻五个 tab：时光列表/筛选状态切页不丢（时光页状态
    // 挂 keepAlive controller，双保险）；条目 7 段 7-A 新增「角落」第 5 页。
    final pages = [
      _home,
      if (_tab != 1)
        const TimelinePage(active: false, dockHidden: false)
      else if (dockHidden)
        const TimelinePage(active: true, dockHidden: true)
      else
        const TimelinePage(active: true, dockHidden: false),
      _tab == 2 ? const AlbumPage(active: true) : const AlbumPage(active: false),
      // 条目 6 段 B：hub 宫格（纪念日展示卡直达管理页 /together/anniversary）
      _tab == 3 ? const TogetherPage(active: true) : const TogetherPage(active: false),
      // 条目 7 段 7-A：个人角落（页内 diary / draft 两 tab；发布 post 由控制器
      // 显式触发时光重拉，无需 active 门控，故不传 active 死参数）
      const PersonalPage(),
    ];
    return PopScope(
      // 展开态下系统返回先收起面板，不直接退出（与原弹层返回行为一致）。
      canPop: !_drawerOpen,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _drawerOpen) _closeComposerDrawer();
      },
      child: GlassBackdropHost(
        trigger: _tab * 2 + (_drawerOpen ? 1 : 0),
        fallbackColor: appleCanvasColor(theme),
        child: Scaffold(
      backgroundColor: appleCanvasColor(theme),
      // 真玻璃壳层：正文滚入毛玻璃顶栏背后，顶栏紧凑标题随滚动平滑淡入。
      extendBodyBehindAppBar: true,
      appBar: AppleGlassAppBar(
        collapsedTitle: _tabTitles[_tab],
        collapseListenable: _activeCollapse,
        actions: [
          // 「数据管理与通知渠道」章 段 A：通知中心铃铛（对齐 Web 顶栏
          // 「通知」图标 `app.js:325`）。角标用 me.unread（系统未读总数，
          // main.py:723），>99 显示 99+；与下方私聊的 chat_unread 严格
          // 区分。context.push('/notices')，返回按钮 / 系统手势可回。
          WebTopIconButton(
            key: const Key('shell-notices'),
            tooltip: '通知',
            onPressed: () => context.push('/notices'),
            icon: Icons.notifications_none_rounded,
            badge: systemUnread > 0
                ? WebBadge(unreadBadgeLabel(systemUnread))
                : null,
          ),
          // 钮组间距 9（Web 手机档 topbar-right gap，style.css:1399）
          const SizedBox(width: ChromeMetrics.topBtnGap),
          // 私聊入口（对齐 Web 顶栏「私聊」图标，带未读角标；>99 显示 99+）。
          // 🔴 阶段 2 通则：二级页一律 push 打开（保留主页在路由栈），
          // 返回按钮与系统手势都能回上一页。
          WebTopIconButton(
            tooltip: '私聊',
            onPressed: () => context.push('/messages'),
            icon: Icons.chat_bubble_outline_rounded,
            badge: unread > 0 ? WebBadge(unread > 99 ? '99+' : '$unread') : null,
          ),
          const SizedBox(width: ChromeMetrics.topBtnGap),
          // 2.4.0 设置拆分段：齿轮入口（五 tab 顶栏通用，头像左侧）。
          // 🔴 齿轮是顶栏组件本体的一部分（WebTopIconButton 同款 42px
          // 圆形玻璃钮），禁止任何悬浮 overlay（首页冻结教训）；
          // push /settings（设置主页），返回回到原 tab（IndexedStack 保留）。
          WebTopIconButton(
            key: const Key('shell-settings'),
            tooltip: '设置',
            onPressed: () => context.push('/settings'),
            icon: AppIcons.settings,
          ),
          const SizedBox(width: ChromeMetrics.topBtnGap),
          // 头像入口 → 账号资料页（对齐 Web 账号菜单：资料/邀请/退出都在那里）。
          // 🔴 阶段 2 通则：二级页一律 push 打开（保留主页在路由栈），
          // 系统返回手势/返回键回上一页；只有主页根部按返回才退出 App。
          WebAvatarButton(
            onPressed: () => context.push('/profile'),
            initial: (me?.user.name.isEmpty ?? true)
                ? '?'
                : me!.user.name.characters.first,
            // 2.3.7：照片头像（media id 来自 users.avatar）
            avatarId: me?.user.avatar ?? '',
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: GlassBackdropContent(
              child: ApplePageBackground(
                child: ShellChromeScope(
                  topInset: topInset,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: _onTabScroll,
                    child: MotionIndexedStack(index: _tab, lazy: true, children: pages),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left:16,right:16,bottom:104+MediaQuery.paddingOf(context).bottom,
            child:ValueListenableBuilder<bool>(
              valueListenable:offlineStore.status,
              builder:(context,offline,_)=>offline?Center(child:ActionChip(
                avatar:const Icon(Icons.cloud_off_outlined,size:16),
                label:const Text('离线 · 显示上次同步内容，点按重连'),
                onPressed:()=>_recover().catchError((Object _){}),
              )):const SizedBox.shrink(),
            ),
          ),
            // 「记录此刻」展开态遮罩：压暗正文、点按收起；Dock 本体在
            // 其上层不受覆盖。收起时透明且不拦截手势（IgnorePointer）。
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_drawerOpen,
                child: AnimatedOpacity(
                  opacity: _drawerOpen ? 1 : 0,
                  duration: context.motionOn ? Motion.base : Duration.zero,
                  curve: Curves.easeOut,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _closeComposerDrawer,
                    child: const ColoredBox(color: Color(0x2E000000)),
                  ),
                ),
              ),
            ),
            // 悬浮 Dock（方案 A 浮层，web-visual-plan.md 3.2①）：距左右下各
            // 10px + 底部安全区透传（Web inset:auto 10px calc(10px+safe)，
            // style.css:2738）；bottomNavigationBar 已置 null，Scaffold body
            // 保留 MediaQuery 底部安全区，Dock 自己消费。
            // 3.1 第一轮 P0：搜索态收起 Dock（淡出 + 不可点，不收进路由栈、
            // 不动 IndexedStack；列表占位回收由时光页自行处理）。
            Positioned(
              left: ChromeMetrics.dockInset + MediaQuery.paddingOf(context).left,
              right: ChromeMetrics.dockInset + MediaQuery.paddingOf(context).right,
              bottom:
                  ChromeMetrics.dockInset + MediaQuery.paddingOf(context).bottom,
              child: IgnorePointer(
                ignoring: dockHidden,
                child: AnimatedSlide(
                  key: const Key('shell-dock-opacity'),
                  offset: dockHidden ? const Offset(0, 1.5) : Offset.zero,
                  duration: !context.motionOn
                      ? Duration.zero
                      : dockHidden ? Motion.fast : Motion.base,
                  curve: Curves.easeOutCubic,
                  child: WebDock(
                    key: const Key('shell-dock'),
                    currentIndex: _tab,
                    onTab: (tab) {
                      // 展开态点导航：先收起面板再切页（同一手势完成）。
                      if (_drawerOpen) _closeComposerDrawer();
                      _selectTab(tab);
                    },
                    onOpenDrawer: _openComposerDrawer,
                    onCloseDrawer: _closeComposerDrawer,
                    drawerExpanded: _drawerOpen,
                    drawerContent: ComposerDrawerContent(
                      onPick: _onComposerPick,
                      onClose: _closeComposerDrawer,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
    );
  }
}
