/// 消息（悄悄话）页 · 段三：长按操作菜单（1.02 微放大就近展开）/ 引用块跳转高亮 /
/// 置顶栏 / 位置与歌卡 / 页内搜索 / 聊天背景（沉浸式）与气泡皮肤（九宫格）。
/// 对照 Web（chat.js/app.js）：置顶栏「📌 置顶 + 摘要 slice42 + 共 N 条」；引用
/// slice60 可点跳回+flash 1.4s；长按菜单项「复制/引用/置顶/记入时光/撤回（仅本人
/// 2 分钟内）」；位置卡「位置 · 点开用高德地图看」；歌卡封面+试听；搜索合并已加载记录
/// 与历史结果；背景每人一份（chat_bg_users）+ dim 0–80；皮肤九宫格 slice 42。
library;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart' show Options;
import '../../../features/shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// 3.x：StateController 也在 legacy 入口
import 'package:flutter_riverpod/legacy.dart';

import '../../core/api/api_client.dart';
import '../../core/theme/glass_luminance.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/glass_search_bar.dart';
import '../../core/cache/low_freq_cache.dart';
import '../../core/chat/chat_bubbles.dart';
import '../../core/chat/chat_chrome.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/chat_models.dart';
import '../../core/chat/chat_repository.dart' show parseChatRecords,mergeChats;
import '../../core/chat/chat_state.dart';
import 'chat_list_plan.dart';
import '../../core/chat/chat_wallpaper.dart';
import '../../core/chat/nine_patch_border.dart';
import '../../core/sse/sse_client.dart';
import '../auth/auth_state.dart';
import '../timeline/composer_sheet.dart' show showComposerSheet;
import '../timeline/image_viewer.dart' show openImageViewer;
import 'chat_compose.dart';
import 'chat_toast.dart';
import 'chat_wallpaper_frame.dart';
import 'media_bubble_widgets.dart';
import 'message_action_menu.dart';
import 'recall_dissolve.dart';
import 'skin_bubble.dart';
import 'voice_playback.dart';
import 'wallpaper_sheet.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/glass_theme.dart';
import '../../core/theme/glass_tokens.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/tokens.dart';

part 'message_rows.dart';
part 'message_effects.dart';
part 'message_asr_sheet.dart';

class _ChatRowKey extends GlobalKey<State<StatefulWidget>> {
  const _ChatRowKey(this.id) : super.constructor();
  final String id;
}

class MessagesPage extends ConsumerStatefulWidget {
  const MessagesPage({super.key});

  @override
  ConsumerState<MessagesPage> createState() => _MessagesPageState();
}

class _MessagesPageState extends ConsumerState<MessagesPage> {
  AppLifecycleListener? _lifecycle;
  String? _loadedBubbleModeUid;

  void _ensureBubbleModeLoaded(String userId) {
    if (userId.isEmpty || _loadedBubbleModeUid == userId) return;
    _loadedBubbleModeUid = userId;
    loadChatBubbleMode(userId, onLoaded: (mode) {
      if (!mounted) return;
      final current = ref.read(chatBubbleModeMapProvider);
      if (current[userId] == mode) return;
      ref.read(chatBubbleModeMapProvider.notifier).state = {
        ...current,
        userId: mode,
      };
    });
  }
  // 页面在栈标志的 notifier 提前捕获：dispose 时 ref 已不可用
  //（unmount 后 ref.read 抛 StateError——复验排查中实证）
  StateController<bool>? _pageActive;
  final _replyNotifier = ValueNotifier<(String, String)?>(null);
  static const _recallCaptureKey = ValueKey('recall-capture');
  OverlayEntry? _recallDissolve;
  ui.Image? _recallImage;

  final _listCache = ChatListCache();
  ChatListPlan? _lastPlan;
  bool _prefetchScheduled = false;
  final _rowKeys = <String, GlobalKey>{};
  // 2.4.10 第 09 项：双击爱心——顶栏对方头像 GlobalKey（飞行终点/吸入点）
  // + 脉冲 tick（爱心到达时头像缩一下再弹回）。
  final GlobalKey _partnerAvatarKey = GlobalKey();
  int _avatarPulse = 0;
  OverlayEntry? _heartFlight;
  // 2.4.10 第 08 项：对方正在输入（胶囊显隐以服务端信号为准，本地
  // 6s 兜底熄灭——服务端 TTL 5s + 探针 5s 轮询，取上限防闪烁）。
  bool _peerTyping = false;
  Timer? _peerTypingFallback;
  final _searchCtrl = TextEditingController();
  bool _searchOpen = false;
  Timer? _searchTimer;
  int _searchSeq=0;
  List<ChatRecord> _history=[];
  bool _more=false;
  bool _finding=false;
  String? _searchError;
  ChatRecord? _cursorHit;

  void _search(String value){
    _searchTimer?.cancel();
    ++_searchSeq;
    setState((){
      _history=[];
      _more=false;
      _finding=false;
      _searchError=null;
      _cursorHit=null;
    });
    if(value.trim().isNotEmpty){
      _searchTimer=Timer(const Duration(milliseconds:350),_moreHistory);
    }
  }

  Future<void> _moreHistory() async {
    final q=_searchCtrl.text.trim();
    if(q.isEmpty || _finding || !mounted)return;
    final seq=++_searchSeq;
    setState((){_finding=true;_searchError=null;});
    try{
      final dio=await ref.read(dioProvider.future);
      if(!mounted || seq!=_searchSeq)return;
      final page=await dio.get('/api/records',queryParameters:{
        'kind':'chat','q':q,'limit':60,
        if(_cursorHit!=null)...{'before':_cursorHit!.created,'before_id':_cursorHit!.id},
      });
      if(!mounted || seq!=_searchSeq)return;
      final hits=parseChatRecords(readPayload<List>(page));
      final cursor = _cursorHit;
      _more = hits.length == 60 && (cursor == null ||
          hits.last.created < cursor.created ||
          (hits.last.created == cursor.created &&
              hits.last.id.compareTo(cursor.id) < 0));
      if (hits.isNotEmpty) _cursorHit = hits.last;
      _history=mergeChats(_history,hits).merged;
    }catch(_){
      if(mounted && seq==_searchSeq)_searchError='仅显示本机结果，点此重试';
    }finally{
      if(mounted && seq==_searchSeq)setState(()=>_finding=false);
    }
  }
  String _flashId = '';
  int _flashTick = 0;
  String? _pressedId; // 长按菜单打开中的记录 id（气泡 1.02 微放大）

  /// 语音播放控制器引用（initState 提前捕获：dispose 时 ref 已不可用），
  /// 离开聊天页停止复位在播语音。
  VoicePlaybackController? _voicePlaybackCtrl;

  @override
  void initState() {
    super.initState();
    _voicePlaybackCtrl = ref.read(voicePlaybackProvider.notifier);
    // 页面在栈标志：SSE chat 事件只在页面未打开时才去刷 me 更新角标。
    // 微任务包裹：initState 里同步改 provider 会触发 riverpod 的
    // 「Tried to modify a provider while the widget tree was building」断言
    _pageActive = ref.read(chatPageActiveProvider.notifier);
    Future.microtask(() {
      if (mounted) _pageActive?.state = true;
    });
    Future.microtask(() async {
      if (!mounted) return;
      final me = ref.read(authProvider.notifier).me;
      final controller = ref.read(chatControllerProvider.notifier);
      // 进页初始化：缓存秒出 → 首屏对账 → 清未读（Web navigate('messages') 行为）
      await controller.bootstrap(me?.user.id ?? '');
      if (!mounted || ref.read(authProvider.notifier).me?.user.id != me?.user.id) return;
      if (_canMarkRead) await controller.markRead();
    });
    // 回前台补拉：后台期间 SSE 已断开（SseClient 负责重连），先对账一次
    _lifecycle = AppLifecycleListener(onResume: _refreshChat);
  }

  bool get _canMarkRead => mounted &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      ModalRoute.of(context)?.isCurrent == true &&
      ref.read(chatPageActiveProvider);

  Future<void> _refreshChat() async {
    final user = ref.read(authProvider.notifier).me?.user.id;
    final controller = ref.read(chatControllerProvider.notifier);
    await controller.reconcile();
    if (_canMarkRead && user != null && ref.read(authProvider.notifier).me?.user.id == user) {
      await controller.markRead();
    }
  }

  @override
  void dispose() {
    _pageActive?.state = false;
    _peerTypingFallback?.cancel();
    _peerTypingFallback = null;
    _removeRecallDissolve();
    _lifecycle?.dispose();
    _replyNotifier.dispose();
    _searchTimer?.cancel();
    _searchCtrl.dispose();
    // 飞行中离开聊天页：根 Overlay 上的爱心层随页摘除，不残留。
    _heartFlight?.remove();
    _heartFlight = null;
    // 离开聊天页：在播语音停止复位（全局播放互斥收口）
    // ignore: unawaited_futures
    _voicePlaybackCtrl?.stop();
    super.dispose();
  }

  /// 统一走顶部提示层：底部 SnackBar 会盖住输入栏按钮（真机复验缺陷）。
  void _snack(String msg, {ChatToastTone tone = ChatToastTone.info}) {
    if (mounted) {
      ref.read(chatToastProvider.notifier).show(msg, tone: tone);
    }
  }

  GlobalKey _keyFor(String id) =>
      _rowKeys.putIfAbsent(id, () => _ChatRowKey(id));

  /// 跳回原消息 + 高亮闪烁 1.4s（对齐 Web chat-jump：滚动居中 + flash）
  void _jumpTo(String id) {
    final ctx = _rowKeys[id]?.currentContext;
    if (ctx == null) {
      _snack('这条消息不在最近加载的范围里');
      return;
    }
    Scrollable.ensureVisible(ctx,
        duration: Motion.slow, alignment: 0.5);
    setState(() {
      _flashId = id;
      _flashTick++;
    });
  }

  Future<void> _retry(String clientId) async {
    try {
      await ref.read(chatControllerProvider.notifier).retry(clientId);
    } catch (e) {
      if (mounted) _snack(errorDetail(e));
    }
  }

  // ── 长按操作菜单（附录 B：气泡 1.02 微放大 + 就近展开）────────────────

  Future<void> _showActions(
      BuildContext rowContext, ChatRecord record, bool mine,
      {required bool immersive}) async {
    final me = ref.read(authProvider.notifier).me;
    if (me == null) return;
    final ro = rowContext.findRenderObject();
    final box = ro is RenderBox ? ro : null;
    final overlayRo = Overlay.of(context).context.findRenderObject();
    final overlay = overlayRo is RenderBox ? overlayRo : null;
    if (box == null || overlay == null) return;
    final pos = box.localToGlobal(Offset.zero);
    final size = box.size;
    setState(() => _pressedId = record.id);
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final cs = theme.colorScheme;
    final menuColor = immersive
        ? chatMediaSurfaceColor(context, menu: true)
        : (dark ? cs.surfaceContainerHigh : cs.surface);
    final itemColor = immersive ? Colors.white : cs.onSurface;
    ({String value, IconData icon, String label, Color color}) item(
      String value, IconData icon, String label, {Color? danger}
    ) => (value: value, icon: icon, label: label, color: danger ?? itemColor);
    final action = await showMessageActionMenu(
      context,
      anchor: pos & size,
      background: menuColor,
      items: [
        item('copy', Icons.copy_rounded, '复制'),
        // 2.7.0 第③项：语音气泡长按「转文字」（media_id 路径，双方语音均可转）
        if (chatVisualOf(record).voiceMids.isNotEmpty)
          item('totext', Icons.graphic_eq_rounded, '转文字'),
        item('reply', Icons.reply_rounded, '引用'),
        item('pin', Icons.push_pin_rounded, record.body.pinned ? '取消置顶' : '置顶'),
        item('moment', AppIcons.diary, '记入时光'),
        // 撤回仅本人且 2 分钟窗口内显示（对齐 Web ops；服务端同口径校验）
        if (canRecallChat(record, me.user.id))
          item('delete', Icons.delete_outline_rounded, '删除',
              danger: immersive ? const Color(0xFFFFB4AB) : cs.error),
      ],
    );
    if (!mounted) return;
    setState(() => _pressedId = null);
    switch (action) {
      case 'copy':
        final text = record.body.content;
        if (text.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: text));
          _snack('已复制');
        }
      case 'reply':
        _replyNotifier.value = (record.id, record.body.content);
      case 'pin':
        try {
          final err =
              await ref.read(chatControllerProvider.notifier).pinMessage(record.id);
          // 段 A：4xx detail 原文呈现，本地 pinned 态不动
          if (err != null) _snack(err, tone: ChatToastTone.error);
        } catch (e) {
          _snack(errorDetail(e), tone: ChatToastTone.error);
        }
      case 'moment':
        await _sendToMoment(record);
      case 'delete':
        await _deleteMessage(record);
      case 'totext':
        await _showAsrSheet(record);
    }
  }

  /// 2.7.0 第③项：语音转文字底部 sheet（media_id 路径；已缓存秒开；
  /// 识别中 sheet 内加载态；失败显示错误与「重试」；全文可长按复制）。
  Future<void> _showAsrSheet(ChatRecord record) async {
    final theme = Theme.of(context);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: false,
      backgroundColor: Colors.transparent,
      builder: (sheetCtx) => _AsrTextSheet(
        mediaId: chatVisualOf(record).voiceMids.first,
        theme: theme,
      ),
    );
  }

  /// C4 记入时光（主人定版=正式 composer）：段三最小发布弹窗已替换——
  /// 打开与时光页共用的 ComposerSheet（post 态），预填原消息文本并带入
  /// 原消息媒体 id，发布走同一套本地暂存 + client_id 幂等 + 顶部通知逻辑。
  Future<void> _sendToMoment(ChatRecord record) async {
    await showComposerSheet(
      context,
      initialContent: record.body.content,
      initialMediaIds: record.body.mediaIds,
    );
  }

  // ── 2.4.10 第 09 项：双击爱心回应 ──────────────────────────────
  // 双击消息气泡：数据层即刻乐观 toggle（爱心回应 chip 即时出现，
  // 失败回滚走既有通道）；动画为纯装饰——五颗爱心从落点先散开、
  // 再沿同一条弧线飞向顶栏对方头像吸入，头像缩放回弹。
  // 撤回行/贴纸行/待发行不接（无手势链路，盘点口径）。
  void _onBubbleDoubleTap(ChatRecord record, Offset globalPosition) {
    if (record.body.recalled) return;
    final me = ref.read(authProvider.notifier).me;
    final meId = me?.user.id ?? '';
    if (meId.isEmpty) return;
    ref
        .read(chatControllerProvider.notifier)
        .toggleChatLike(record.id, meId)
        .then((err) {
      if (err != null && mounted) {
        _snack(err, tone: ChatToastTone.error);
      }
    });
    _launchHeartFlight(globalPosition);
  }

  void _launchHeartFlight(Offset start) {
    final box =
        _partnerAvatarKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached) return; // 对方未加入：无吸入点，仅翻转数据
    // 动效关闭（App 开关或系统「移除动画」）：只翻转点赞数据，不飞爱心、不脉冲。
    if (!context.motionOn) return;
    final end = box.localToGlobal(box.size.center(Offset.zero));
    _heartFlight?.remove();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _HeartFlight(
        start: start,
        end: end,
        onArrive: () {
          if (!mounted || !identical(_heartFlight, entry)) return;
          _heartFlight = null;
          entry.remove();
          setState(() => _avatarPulse++);
        },
      ),
    );
    _heartFlight = entry;
    Overlay.of(context, rootOverlay: true).insert(entry);
  }

  /// 撤回确认（对齐 Web confirmAction：'撤回这条悄悄话？'/'撤回后双方都不会再看到这条消息。'）
  void _removeRecallDissolve() {
    _recallDissolve?.remove();
    _recallDissolve = null;
    _recallImage?.dispose();
    _recallImage = null;
  }

  Future<({ui.Image image, Rect rect})?> _captureRecall(String id) async {
    if (!context.motionOn) return null;
    RenderRepaintBoundary? boundary;
    void visit(Element element) {
      if (element.widget.key == _recallCaptureKey) {
        final renderObject = element.findRenderObject();
        if (renderObject is RenderRepaintBoundary) boundary = renderObject;
        return;
      }
      if (boundary == null) element.visitChildren(visit);
    }

    _rowKeys[id]?.currentContext?.visitChildElements(visit);
    final box = boundary;
    if (box == null || !box.attached || !box.hasSize || box.size.isEmpty) {
      return null;
    }
    final overlayBox = Overlay.of(context).context.findRenderObject();
    if (overlayBox is! RenderBox) return null;
    final offset = overlayBox.globalToLocal(box.localToGlobal(Offset.zero));
    final rect = offset & box.size;
    final longestEdge = math.max(box.size.width, box.size.height);
    try {
      final image = await box.toImage(pixelRatio: math.min(1, 480 / longestEdge));
      return (image: image, rect: rect);
    } catch (_) {
      return null;
    }
  }

  void _showRecallDissolve(ui.Image image, Rect rect) {
    _removeRecallDissolve();
    _recallImage = image;
    _recallDissolve = OverlayEntry(
      builder: (_) => RecallDissolve(
        image: image,
        rect: rect,
        onFinished: _removeRecallDissolve,
      ),
    );
    Overlay.of(context).insert(_recallDissolve!);
  }

  Future<void> _deleteMessage(ChatRecord record) async {
    final captured = await _captureRecall(record.id);
    var ownsImage = captured != null;
    try {
      if (!mounted) return;
      final err =
          await ref.read(chatControllerProvider.notifier).recallMessage(record.id);
      if (!mounted) return;
      if (err != null) {
        // 段 A：撤回失败（2 分钟窗口/仅本人 403/404）原文呈现，不假撤回
        _snack(err, tone: ChatToastTone.error);
        return;
      }
      if (captured != null && context.motionOn && ModalRoute.of(context)?.isCurrent == true) {
        _showRecallDissolve(captured.image, captured.rect);
        ownsImage = false;
      }
      _snack('已撤回', tone: ChatToastTone.success);
    } catch (e) {
      if (mounted) _snack(errorDetail(e), tone: ChatToastTone.error);
    } finally {
      if (ownsImage) captured?.image.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(sessionScopeProvider, (_, _) {
      _searchTimer?.cancel();
      ++_searchSeq;
      _history = [];
      _cursorHit = null;
      _finding = _more = _searchOpen = false;
      _searchError = null;
      _listCache.clear();
      _lastPlan = null;
      _rowKeys.clear();
      _searchCtrl.clear();
      _replyNotifier.value = null;
    });
    // SSE chat 事件 → 对账重拉（按 id 原地合并，不整列表重建）。
    ref.listen(sseEventsProvider, (prev, next) {
      final ev = next.value;
      // 2.4.10 第 08 项：正在输入胶囊——服务端信号驱动 + 6s 兜底熄灭。
      if (ev?.typing == true) {
        _peerTypingFallback?.cancel();
        _peerTypingFallback = Timer(const Duration(seconds: 6), () {
          if (mounted) setState(() => _peerTyping = false);
        });
        if (!_peerTyping) setState(() => _peerTyping = true);
      }
      if (ev?.chat == true) {
        unawaited(_refreshChat());
      } else if (ev?.other == true || ev?.refresh == true) {
        // 背景/皮肤在对端变更：me 重拉后 bump 本地时钟刷新排版
        ref
            .read(authProvider.notifier)
            .reload()
            .then((_) {
              if (mounted) ref.read(chatUiTickProvider.notifier).state++;
            });
      }
    });
    final me = ref.watch(authProvider.notifier).me;
    ref.watch(chatUiTickProvider); // 背景皮肤本地即时生效
    final chat = ref.watch(chatControllerProvider);
    if (me == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final plan = _listCache.project(
      rows: chat.rows,
      user: me.user.id,
      history: _history,
      query: _searchCtrl.text,
      now: DateTime.now(),
    );
    if (!identical(plan, _lastPlan)) {
      _rowKeys.removeWhere((id, _) => !plan.indices.containsKey((true, id)));
      _lastPlan = plan;
    }
    final partner = me.users.where((u) => u.id != me.user.id).firstOrNull;
    final wp = chatBgOf(me.spaceRaw, me.user.id);
    // 2.4.6 气泡各发各的（作者原则）：每条消息的气泡皮肤 = 该消息作者的
    // 按人皮肤（ChatSkin.fromAuthor 回退链：按人→空间级→默认）。同一页两份：
    // 我发的用我的，对方发的用对方的（对方未加入时全部走空间级回退）。
    final spaceSkin = ChatSkin.fromSpace(me.spaceRaw);
    final mySkin = ChatSkin.fromAuthor(
        skin: me.user.bubbleSkin,
        fg: me.user.bubbleFg,
        swap: me.user.bubbleSwap,
        fallback: spaceSkin);
    final peerSkin = partner == null
        ? spaceSkin
        : ChatSkin.fromAuthor(
            skin: partner.bubbleSkin,
            fg: partner.bubbleFg,
            swap: partner.bubbleSwap,
            fallback: spaceSkin);
    final immersive = wp.isPhoto;
    final theme = Theme.of(context);
    final darkBackdrop = theme.brightness == Brightness.dark ||
        wp.bg == 'stars' ||
        wp.bg == 'night';
    _ensureBubbleModeLoaded(me.user.id);
    final myBubbleOverride =
        ref.watch(chatBubbleModeMapProvider)[me.user.id];
    final myBubbleMode = resolveMyBubbleMode(
      localOverride: myBubbleOverride,
      resolvedSkin: mySkin,
    );
    final base = ref.watch(chatBaseProvider).value;
    if (myBubbleMode == ChatBubbleMode.skin && mySkin.enabled && base != null) {
      final mySkinUrl = bubbleSkinUrl(base, mySkin.authorMessageUrl);
      if (SkinImageCache.peek(mySkinUrl) == null) {
        final headers = ref.watch(mediaCookieHeadersProvider).value;
        prewarmSkinBubble(mySkinUrl, headers);
      }
    }
    // 背景层固定用完整视口高度：Scaffold 在键盘弹出时会压缩 body，
    // 若背景用 Positioned.fill 会跟着收缩并被 BoxFit.cover 重新裁剪，
    // 视觉上就是「点输入框背景往上跑、点工具栏又落回来」。
    final darkChrome = immersive || wp.bg == 'stars' || wp.bg == 'night';
    final fullHeight = MediaQuery.sizeOf(context).height;
    final glass = GlassThemeExtension.of(context);
    final animDuration =
        glass.effectiveReduceMotion(context) ? Duration.zero : Motion.base;
    return GlassBackdropHost(
      trigger: '${wp.bg}|${wp.media}|${wp.dim}',
      fallbackColor: darkChrome
          ? (immersive ? Colors.black : const Color(0xFF1D2036))
          : appleCanvasColor(theme),
      child: Scaffold(
      backgroundColor: immersive ? Colors.black : appleCanvasColor(theme),
      extendBodyBehindAppBar: true,
      appBar: AppleGlassAppBar(
        forceDark: darkChrome,
        scrimColor: darkChrome
            ? (immersive ? Colors.black : const Color(0xFF1D2036))
            : null,
        leading: WebBackButton(forceDark: darkChrome),
        title: Builder(
          builder: (barCtx) {
            final barGlass = GlassThemeExtension.of(barCtx);
            final overDark =
                barGlass.adaptiveIsOverDark(barCtx, forceDark: darkChrome);
            final nameColor = darkChrome
                ? Colors.white
                : barGlass.adaptiveGlassForeground(
                    theme.colorScheme,
                    darkOverride: overDark,
                  );
            final subColor = darkChrome
                ? Colors.white.withValues(alpha: 0.84)
                : barGlass.adaptiveGlassForeground(
                    theme.colorScheme,
                    emphasis: false,
                    darkOverride: overDark,
                  );
            final titleShadows = darkChrome
                ? const [
                    Shadow(
                      blurRadius: 4,
                      color: Colors.black54,
                    ),
                  ]
                : barGlass.adaptiveGlassTextShadows(
                    barCtx,
                    darkOverride: overDark,
                  );
            return Row(children: [
              const SizedBox(width: 4),
              partner == null
                  ? CircleAvatar(
                      radius: 18,
                      backgroundColor:
                          Theme.of(context).colorScheme.primaryContainer,
                      child: Text('♡',
                          style: TextStyle(
                              fontSize: 16,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onPrimaryContainer)))
                  : _PulsingAvatar(
                      key: _partnerAvatarKey,
                      pulse: _avatarPulse,
                      child: _ChatAvatar(user: partner, size: 36),
                    ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(partner?.name ?? '等待另一半加入',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              color: nameColor,
                              fontWeight: FontWeight.w600,
                              shadows: titleShadows,
                            )),
                    // 2.4.10 第 08 项：正在输入胶囊滑入覆盖副标题区（标题行
                    // 完整露出，裁定口径）；三点依次错峰跳动，滑入/带回弹滑出。
                    AnimatedSwitcher(
                      duration: context.motionOn
                          ? const Duration(milliseconds: 260)
                          : Duration.zero,
                      reverseDuration: context.motionOn
                          ? const Duration(milliseconds: 220)
                          : Duration.zero,
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      layoutBuilder: (current, previous) => Stack(
                        clipBehavior: Clip.hardEdge,
                        alignment: Alignment.centerLeft,
                        children: [...previous, ?current],
                      ),
                      transitionBuilder: (child, anim) {
                        if (child.key != const ValueKey('typing-pill')) {
                          return FadeTransition(opacity: anim, child: child);
                        }
                        return SlideTransition(
                          position: anim.drive(Tween(
                            begin: const Offset(0.45, 0),
                            end: Offset.zero,
                          )),
                          child: FadeTransition(opacity: anim, child: child),
                        );
                      },
                      child: _peerTyping
                          ? _TypingPill(
                              key: const ValueKey('typing-pill'),
                              immersive: darkChrome,
                            )
                          : Text('我们的悄悄话 · 仅彼此可见',
                              key: const ValueKey('typing-idle'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(
                                    color: subColor,
                                    shadows: titleShadows,
                                  )),
                    ),
                  ],
                ),
              ),
              // 2.4.4 第 5 项：顶栏精简——删除「聊天气泡/聊天背景/搜索」三图标，
              // 只保留返回键 + 对方头像与名字/副标题；入口收进 ⊕工具面板
              // （聊天气泡=原语音位，聊天背景/搜消息面板内本就有）。
              const SizedBox(width: 4),
            ]);
          },
        ),
      ),
      body: Stack(children: [
        Positioned.fill(
          child: GlassBackdropContent(
            child: Stack(children: [
        // 默认无自定义壁纸时铺满全 App 统一流彩渐变页底。
        if (!wp.isPhoto && !wp.hasWallpaper)
          const Positioned.fill(
            child: ApplePageBackground(child: SizedBox.expand()),
          ),
        // 背景层：按完整视口高度固定铺满（头部/输入栏压图上，对齐 Web .chat-panel）。
        // 高度不随 body 压缩变化，键盘弹出/收起时图片位置与裁剪保持不变。
        if (wp.isPhoto && ref.watch(chatBaseProvider).value != null) ...[
          ChatWallpaperFrame(
            viewportHeight: fullHeight,
            child: Builder(builder: (context) {
              final base = ref.watch(chatBaseProvider).value!;
              final url = mediaUrl(base, wp.media);
              final headers = ref.watch(mediaCookieHeadersProvider).value;
              // 低频缓存（item 5）：壁纸落盘 + 槽位删旧留新（URL 含 mid，换图即换键）
              // ignore: discarded_futures
              LowFreqCache.retainLatest('wallpaper:${me.user.id}', url, headers: headers);
              return CachedNetworkImage(
                imageUrl: url,
                httpHeaders: headers,
                cacheManager: LowFreqCacheManager.instance,
                fit: BoxFit.cover,
                memCacheWidth: (MediaQuery.sizeOf(context).width *
                        MediaQuery.devicePixelRatioOf(context))
                    .round()
                    .clamp(720, 1440),
                errorWidget: (_, _, _) => const SizedBox(),
              );
            }),
          ),
        ]
        else if (wp.hasWallpaper)
          ChatWallpaperFrame(
            viewportHeight: fullHeight,
            child: Container(color: _presetColor(wp.bg)),
          ),
        if (wp.isPhoto)
          // dim 遮罩与背景同尺寸同定位，避免键盘收起时下缘露出未遮罩区域
          ChatWallpaperFrame(
            viewportHeight: fullHeight,
            child: Container(
                color: Colors.black.withValues(alpha: wp.dim.clamp(0, 80) / 100)),
          ),
        // 顶栏统一化：玻璃顶栏悬浮在正文之上，整列下移一个顶栏高度，
        // 避免搜索栏 / 置顶栏被顶栏盖住（否则点不到关闭钮）。
        Padding(
          padding: EdgeInsets.only(top: glassPageTopInset(context)),
          child: Column(children: [
            if (_searchOpen) _buildSearchBar(darkChrome),
            if(_searchOpen && _finding)const LinearProgressIndicator(minHeight:2),
            if(_searchOpen && (_more || _searchError!=null) && !_finding)
              TextButton(onPressed:_moreHistory,child:Text(_searchError??'继续查找更早的消息')),
            _buildPinnedBar(plan.pinned, darkChrome),
            Expanded(
            child: _buildList(
              context,
              me,
              chat,
              plan,
              mySkin,
              peerSkin,
              myBubbleMode,
              immersive,
              darkBackdrop,
            ),
          ),
          // 录音态把输入栏整体滑出隐藏（对齐微信：录音时底栏消失，
          // 只剩全屏遮罩上的弧形区）；手势已开始，move/up 仍由原
          // GestureDetector 接收，隐藏不中断录音。高度保留，列表不跳动。
          AnimatedSlide(
            offset: ref.watch(chatRecordProvider) != null
                ? const Offset(0, 1.2)
                : Offset.zero,
            duration: animDuration,
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: ref.watch(chatRecordProvider) != null ? 0 : 1,
              duration: animDuration,
              // 直接挂载 ChatCompose（由内部悬浮胶囊与 _PanelSurface 自带单层描边与投影，
              // 避免外层再套 ClipRRect+border 导致底部「+」面板出现双层描边感）。
              child: ChatCompose(
                immersive: immersive,
                dark: true,
                replyNotifier: _replyNotifier,
                onOpenSearch: () => setState(() {
                  _searchOpen = true;
                  _searchCtrl.clear();
                }),
                onOpenWallpaper: () => showWallpaperSheet(context),
              ),
            ),
          ),
        ]),
        ),
            ]),
          ),
        ),
        // 顶部通知由 App 根部全局 ChatToastHost 承载（覆盖弹层/全屏遮罩），
        // 微信式语音输入全屏遮罩（录音态显示，盖住输入栏与消息列表）：
        // topInset = 状态栏 + AppBar 高，供屏高 58.5% 锚点换算到 body 坐标。
        Positioned.fill(
          child: Stack(children: [
            // 2.7.0 第③项：语音转文字「识别中…」加载遮罩（录音遮罩收起后接力）
            const AsrLoadingOverlay(),
            // 微信式语音输入全屏遮罩（录音态显示，盖住输入栏与消息列表）：
            // topInset = 状态栏 + AppBar 高，供屏高 58.5% 锚点换算到 body 坐标。
            VoiceRecordOverlay(
              topInset: MediaQuery.paddingOf(context).top + kToolbarHeight,
            ),
          ]),
        ),
      ]),
      ),
    );
  }

  /// 预设背景底色（浅色渐变的近似主色；photo 走图片层不走这里）
  Color _presetColor(String bg) {
    switch (bg) {
      case 'sakura':
        return const Color(0xFFFFE4EC);
      case 'cream':
        return const Color(0xFFFFF3DC);
      case 'mint':
        return const Color(0xFFDFF5EA);
      case 'stars':
      case 'night':
        return const Color(0xFF1D2036);
      default:
        return Colors.transparent;
    }
  }

  /// 搜索栏（2.4.4 第 3 项悬浮胶囊化：底板去掉透出聊天背景，胶囊与输入栏
  /// 同处理——chatChromeColor 同源 + 圆角 26 + 左右 10 同面板 margin）。
  /// placeholder 对齐 Web「搜索最近的消息…」；关闭 ✕ 收进胶囊右端小圆钮
  /// （直径 34，底色为胶囊内浅一档的圆）。搜索逻辑/输入处理/关闭语义原样。
  Widget _buildSearchBar(bool immersive) {
    final theme = Theme.of(context);
    final onDark = theme.brightness == Brightness.dark || immersive;
    return Container(
      color: Colors.transparent, // 底板去掉，直接透出聊天背景
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      child: Container(
        key: const Key('search-bar-capsule'),
        decoration: immersive
            ? chatMediaSurfaceDecoration(context, radius: 26)
            : GlassSearchBar.capsuleDecoration(
                context: context,
                immersive: false,
                backgroundColor: chatChromeColor(theme, immersive: false),
              ),
        foregroundDecoration:
            immersive ? null : GlassSearchBar.capsuleForeground(context),
        child: GlassSearchBar.buildInnerRow(
          context: context,
          controller: _searchCtrl,
          hintText: '搜索最近的消息…',
          compact: true,
          autofocus: true,
          onDark: onDark,
          prefixIcon: AppIcons.search,
          closeTooltip: '关闭搜索',
          closeButtonKey: const Key('search-close-dot'),
          onChanged: _search,
          trailingAction: () => setState(() {
            // 清空搜索词并收起搜索栏，恢复完整列表（真机缺陷 3：此前只清文本）
            _searchTimer?.cancel();
            ++_searchSeq;
            _history=[];
            _more=false;
            _finding=false;
            _searchError=null;
            _searchOpen = false;
            _searchCtrl.clear();
          }),
        ),
      ),
    );
  }

  /// 置顶栏：最新一条 + 总数（对齐 Web pinnedBar；点开跳过去）
  Widget _buildPinnedBar(PinnedSummary? pinned, bool immersive) {
    if (pinned == null) return const SizedBox();
    final theme = Theme.of(context);
    final glass = GlassThemeExtension.of(context);
    final reduceTransparency = glass.effectiveReduceTransparency(context);
    final bg = immersive
        ? chatChromeColor(theme, immersive: true)
        : (reduceTransparency
            ? glass.fallbackColor(theme.colorScheme, GlassTier.regular)
            : glass.materialFillColor(theme.colorScheme, GlassTier.regular));
    return Material(
      color: bg,
      child: InkWell(
        onTap: () => _jumpTo(pinned.latest.id),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: immersive
                    ? Colors.white.withValues(alpha: 0.14)
                    : glass.borderColor(theme.colorScheme),
                width: GlassStrokeTokens.borderWidth,
              ),
            ),
          ),
          child: Row(children: [
            Text('📌 置顶',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: immersive ? Colors.white : null,
                )),
            const SizedBox(width: 8),
            Expanded(
              child: Text(pinnedBarText(pinned.latest),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: immersive ? Colors.white.withValues(alpha: 0.90) : null,
                  )),
            ),
            if (pinned.total > 1)
              Text('共 ${pinned.total} 条',
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: immersive
                          ? Colors.white.withValues(alpha: 0.72)
                          : theme.colorScheme.outline)),
          ]),
        ),
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    MeData me,
    ChatState chat,
    ChatListPlan plan,
    ChatSkin mySkin,
    ChatSkin peerSkin,
    ChatBubbleMode myBubbleMode,
    bool immersive,
    bool darkBackdrop,
  ) {
    final q = _searchCtrl.text.trim();
    final items = plan.items;
    if (q.isNotEmpty && items.isEmpty) {
      return Center(child: Text(_finding ? '正在查找…' : '没有匹配的消息'));
    }
    final onDarkBg = immersive || darkBackdrop;
    if (items.isEmpty) {
      // 空态（对齐 Web empty('今天，有什么想对 TA 说？','说说日常，也说说想念。')）
      final theme = Theme.of(context);
      final muted = onDarkBg
          ? Colors.white.withValues(alpha: 0.78)
          : theme.colorScheme.outline;
      return Center(
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(Icons.favorite_border_rounded, size: 44, color: muted),
          const SizedBox(height: 12),
          Text(
            '今天，有什么想对 TA 说？',
            style: theme.textTheme.titleMedium?.copyWith(
              color: onDarkBg ? Colors.white : null,
            ),
          ),
          const SizedBox(height: Spacing.gap),
          Text('说说日常，也说说想念。',
              style: theme.textTheme.bodySmall?.copyWith(color: muted)),
        ]),
      );
    }

    final count = items.length + (q.isEmpty && chat.loadingOlder ? 1 : 0);
    return ListView.builder(
      // reverse：底端=最新 → 新消息自动贴底跟随；上翻翻历史不打扰（位置不跳）
      reverse: true,
      // 整列已避开浮动顶栏，最新一条只需与输入栏保持正常间距。
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: count,
      findChildIndexCallback: (key) {
        if (key is _ChatRowKey) return plan.indices[(true, key.id)];
        if (key is ValueKey<String>) return plan.indices[(false, key.value)];
        return null;
      },
      itemBuilder: (context, i) {
        if (i >= items.length) {
          return const Padding(
            padding: EdgeInsets.all(12),
            child: Center(
                child: SizedBox(
                    width: 20, height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))),
          );
        }
        // 接近列表顶部（最老一端）预拉更早历史（对齐 Web 无限滚动思路）
        if (!_prefetchScheduled && q.isEmpty && chat.hasMoreHistory &&
            !chat.loadingOlder && i >= items.length - 8) {
          _prefetchScheduled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _prefetchScheduled = false;
            if (mounted && _searchCtrl.text.trim().isEmpty &&
                identical(plan, _lastPlan)) {
              unawaited(ref.read(chatControllerProvider.notifier).loadOlder());
            }
          });
        }
        final item = items[items.length - 1 - i];
        final theme = Theme.of(context);
        return switch (item) {
          ChatTimeItem(:final label) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: onDarkBg ? chatMediaSurfaceColor(context) : null,
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                  child: Padding(
                    padding: onDarkBg
                        ? const EdgeInsets.symmetric(horizontal: 8, vertical: 2)
                        : EdgeInsets.zero,
                    child: Text(label,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: onDarkBg ? Colors.white : theme.colorScheme.outline,
                        )),
                  ),
                ),
              ),
            ),
          ChatMessageItem(:final record, :final mine) => KeyedSubtree(
              key: _keyFor(record.id),
              child: AnimatedSize(
                duration: context.motionOn
                    ? const Duration(milliseconds: 300)
                    : Duration.zero,
                curve: Curves.easeOutCubic,
                child: record.body.recalled
                  ? _RecallLine(mine: mine, immersive: immersive)
                  : _BubbleRow(
                      me: me,
                      record: record,
                      mine: mine,
                      skin: mine ? mySkin : peerSkin,
                      mode: mine
                          ? myBubbleMode
                          : (peerSkin.enabled
                                ? ChatBubbleMode.skin
                                : ChatBubbleMode.native),
                      immersive: immersive,
                      darkBackdrop: darkBackdrop,
                      pressed: _pressedId == record.id,
                      flashTick: _flashId == record.id ? _flashTick : 0,
                      onLongPress: () {
                        // 必须传「行级」context：itemBuilder 的 context 的
                        // renderObject 是 RenderSliverList（非 RenderBox），
                        // 直接 as RenderBox 会 TypeError 炸掉整个长按链路
                        // （菜单不弹/缩放不动/撤回入口全失效——复验缺陷 2/3 共同根因）
                        final rowCtx = _keyFor(record.id).currentContext;
                        if (rowCtx != null) {
                          _showActions(rowCtx, record, mine, immersive: immersive);
                        }
                      },
                      onJump: _jumpTo,
                      onDoubleTapAt: (pos) => _onBubbleDoubleTap(record, pos),
                    ),
              ),
            ),
          ChatUnsentItem(:final row) =>
            _PendingBubbleRow(
              key: ValueKey(row.clientId),
              me: me,
              row: row,
              skin: mySkin,
              mode: myBubbleMode,
              immersive: immersive,
              darkBackdrop: darkBackdrop,
              onRetry: () => _retry(row.clientId),
            ),
        };
      },
    );
  }
}
