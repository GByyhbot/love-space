/// 输入区（段二 · Step 6 原生规范）：
/// · Scaffold.resizeToAvoidBottomInset + MediaQuery.viewInsets 读键盘，不移植
///   Web 键盘逻辑（A/B 分流、原生桥、平滑全不要）；
/// · 底部同一槽位互斥切换：键盘 / ⊕面板 / 贴纸坞（InputSlotMachine，见 input_slots.dart）；
///   面板高度按内容估高、夹「无键盘视口」62%；面板先占位、键盘收起后显内容（防闪烁）；
/// · 面板意图：点输入框键盘临时压掉面板，键盘收起后自动回位；亲手收起/选走功能才清意图；
/// · 输入框自动长高（约 4 行封顶内滚）；有文字时语音位换发送钮（对齐 Web syncCompose）；
/// · 语音录制对齐微信/QQ：长按麦克风，松开发送 / 上滑左上取消 / 上滑右上转文字。
/// ⊕面板 16 格与贴纸坞文案逐字对照 Web（chat.js 266–286 / stickerPanel 系列）。
/// [dark]：底栏按视频 78 整体染黑（与系统浅色主题解耦；顶栏与气泡不受影响）。
library;

import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show HapticFeedback, PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart' show Amplitude;

import 'package:dio/dio.dart' show DioMediaType, FormData, MultipartFile, Options;
import '../../core/api/api_client.dart';
import '../../core/chat/chat_chrome.dart';
import '../../core/chat/chat_media.dart';
import '../../core/chat/keyboard_metrics.dart';
import '../../core/chat/chat_models.dart';
import '../../core/chat/chat_state.dart';
import '../../core/ui/apple_ui.dart';
import '../../core/ui/pressable_scale.dart';
import '../../core/ui/selection_sheet.dart';
import '../auth/auth_state.dart';
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import 'album_picker_sheet.dart';
import 'bubble_skin_sheet.dart' show showBubbleSkinSheet;
import 'chat_toast.dart';
import 'input_slots.dart';
import 'media_bubble_widgets.dart';
import 'song_picker_sheet.dart';
import 'sticker_data.dart';
import 'voice_playback.dart';
import 'voice_recorder.dart';

const double _composeInputRadius = 14;
const double _composePadding = 6;
const double _composeStrokeWidth = 0.8;
const double _composeOuterRadius =
    _composeInputRadius + _composePadding + _composeStrokeWidth;

class ChatCompose extends ConsumerStatefulWidget {
  const ChatCompose({
    super.key,
    this.replyNotifier,
    this.onOpenSearch,
    this.onOpenWallpaper,
    this.immersive = false,
    this.dark = false,
  });

  /// 引用态（页级持有：长按菜单「引用」设置，发送/取消后清空）
  final ValueNotifier<(String, String)?>? replyNotifier;

  /// ⊕「搜消息」→ 页面打开页内搜索栏（口径：只筛最近加载的消息）
  final VoidCallback? onOpenSearch;

  /// ⊕「聊天背景」→ 页面打开背景弹层
  final VoidCallback? onOpenWallpaper;

  /// 照片背景沉浸式：输入栏/引用栏走与顶栏同色系的半透明深色层压图上
  final bool immersive;

  /// 底栏按视频 78 染黑（聊天页专属深色外壳）
  final bool dark;

  @override
  ConsumerState<ChatCompose> createState() => _ChatComposeState();
}

class _ChatComposeState extends ConsumerState<ChatCompose>
    with WidgetsBindingObserver {
  final _input = TextEditingController();
  final GlobalKey _inputFieldKey = GlobalKey(); // 2.4.10 行数高度测量
  final _focus = FocusNode();
  final _slots = InputSlotMachine();
  final VoiceRecorder _recorder = VoiceRecorder();
  // 2.7.0 第①项①-4 防幽灵录音：手势置位/清零与录音启动异步链同步竞速，
  // _startRecording 每个 await 之后校验，已清零则放弃启动。
  bool _pressActive = false;
  bool _hasText = false;

  /// 长按录音起点（全局坐标）；为空表示当前不在录音手势中，
  /// 同时作为 _finishRecording 的幂等守卫。
  Offset? _recordOrigin;
  double _lastInsets = 0;
  double _prevInsets = -1;
  String _stickerTab = 'cute';

  /// 键盘是否正在参与本轮过渡（含 insets 归零的收尾帧）。
  /// 纯布局标志：帧后由 postFrameCallback 静默清除，不 setState，
  /// 避免「为清标志再触发一次布局刷新」。
  bool _keyboardTransition = false;

  /// 本机键盘实测高度（落定后持久化；启动先读持久化值，无则用兜底，
  /// 首次键盘弹出自动纠正——主人定版：不写死、不估算）
  double? _kbHeight;

  /// 读取**未被 Scaffold 消费**的原始窗口底部 insets，换算为逻辑像素。
  ///
  /// 🔴 根因（Flutter 源码 scaffold.dart:2921-2923 实读）：
  /// Scaffold 在 `resizeToAvoidBottomInset=true`（默认）时会给 body 子树
  /// 包一层 `MediaQuery.removeViewInsets(removeBottom: true)`，所以 body 内的
  /// `MediaQuery.of(context).viewInsets.bottom` **恒为 0**。旧实现读它会导致
  /// slotHeight 永远等于完整键盘高度，而 Scaffold 又单独压缩了一次 body，
  /// 键盘高度被计算两遍 → 输入栏被顶到屏幕顶部、工具栏与键盘同时完整显示
  ///（真机录屏 8.00s 实证）；键盘高度也永远测不到，过渡标记永不置位，
  /// 于是每次切换都跑 200ms 展开动画。
  /// `View.of(context)` 取自 widget 树根，不经过 Scaffold 的 MediaQuery 覆盖。
  double _windowKeyboardInsets(BuildContext context) {
    final view = View.of(context);
    return windowBottomInset(view.viewInsets.bottom, view.devicePixelRatio);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _input.addListener(() {
      final has = _input.text.trim().isNotEmpty;
      if (has != _hasText) setState(() => _hasText = has);
    });
    _focus.addListener(_onFocusChanged);
    widget.replyNotifier?.addListener(_onReplyChanged);
    Future.microtask(() async {
      final stored = await ref.read(keyboardMetricsStoreProvider).load();
      if (stored != null && mounted) setState(() => _kbHeight = stored);
    });
  }

  void _onReplyChanged() {
    if (mounted) setState(() {});
  }

  /// 面板意图：点输入框（获得焦点）→ 键盘临时压掉面板
  void _onFocusChanged() {
    if (_focus.hasFocus && _slots.slot != InputSlot.none) {
      setState(() => _slots.handle(InputSlotEvent.keyboardFocus));
    }
  }

  /// 窗口指标变化（键盘展开/收起的每一帧）由 WidgetsBinding 通知。
  /// 不能再用 didChangeDependencies：Scaffold 给 body 的 MediaQuery 已把
  /// viewInsets.bottom 清零，键盘变化未必会触发它。
  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) return;
    _syncKeyboardInsets(_windowKeyboardInsets(context));
  }

  /// 键盘 insets 状态同步（幂等：同一高度不重复 setState、不重复布局刷新）。
  void _syncKeyboardInsets(double insets) {
    if (insets == _lastInsets) return;
    // 过渡标记：insets>0 的每帧都算过渡；归零收尾帧仍算过渡
    //（这一帧 slotHeight 还要从 kbHeight-lastInsets 补到 kbHeight，
    //  若此刻切回 200ms 就会补做一次展开动画），帧后静默清除。
    if (insets > 0) {
      _keyboardTransition = true;
    } else if (_lastInsets > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _keyboardTransition = false;
      });
    }
    // 键盘收起（insets 归零）→ 意图面板自动回位。
    // 回位前后 slotOccupied / visibleSlot 都不变，故本次状态迁移不引起
    // 任何高度变化或动画（面板只是从 intent 移交回 slot）。
    if (_lastInsets > 0 && insets == 0) {
      if (_slots.intent != null) _slots.handle(InputSlotEvent.keyboardClosed);
    }
    // 键盘高度实测（复验 item 2）：连续两帧稳定且超门槛 → 记录并持久化
    if (insetsStable(_prevInsets, insets) &&
        ((_kbHeight ?? 0) - insets).abs() > 1) {
      _kbHeight = insets;
      // ignore: unawaited_futures
      ref.read(keyboardMetricsStoreProvider).save(insets);
    }
    _prevInsets = insets;
    _lastInsets = insets;
    if (mounted) setState(() {});
  }

  /// 当前生效的键盘高度：本机实测（本次会话已弹过键盘）→ 持久化值 → 兜底。
  /// 面板/贴纸坞槽位一律等于该值（高度恒定推导见 keyboard_metrics.dart）
  double get _effectiveKeyboardHeight => _kbHeight ?? fallbackKeyboardHeight;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.replyNotifier?.removeListener(_onReplyChanged);
    _ampSub?.cancel();
    _maxTimer?.cancel();
    _input.dispose();
    _focus.dispose();
    _recorder.dispose();
    super.dispose();
  }

  /// 统一走聊天页顶部提示层：底部 SnackBar 会盖住输入栏与麦克风按钮，
  /// 录音时「再点一次结束」根本点不到（真机录屏 11.00s 实证）。
  void _snack(String msg, {ChatToastTone tone = ChatToastTone.info}) {
    if (!mounted) return;
    ref.read(chatToastProvider.notifier).show(msg, tone: tone);
  }

  // ── 槽位切换 ───────────────────────────────────────────────────────

  void _toggleFn() {
    setState(() => _slots.handle(InputSlotEvent.toggleFn));
    if (_slots.slot != InputSlot.none) _focus.unfocus(); // 先记意图再收键盘
  }

  void _toggleSticker() {
    setState(() => _slots.handle(InputSlotEvent.toggleSticker));
    if (_slots.slot != InputSlot.none) _focus.unfocus();
  }

  /// 选走功能：面板收起 + 意图清空
  void _pickFunction() {
    setState(() => _slots.handle(InputSlotEvent.pickFunction));
  }

  // ── 发送入口 ───────────────────────────────────────────────────────

  // ── 2.4.10 第 08 项：「正在输入」心跳上报 ──────────────────────
  // 打字期间 ≥3s 节流一次；发送消息即显式停报（typing:false）；退出
  // 聊天页 dispose 停报（服务端 TTL 5s 自动过期兜底）。旧后端无该
  // 端点 → 404 静默，胶囊永不出现自然降级（硬顺序口径）。
  DateTime? _lastTypingSent;

  void _reportTyping() {
    final now = DateTime.now();
    final last = _lastTypingSent;
    if (last != null && now.difference(last).inMilliseconds < 3000) return;
    _lastTypingSent = now;
    _postTyping(true);
  }

  Future<void> _postTyping(bool on) async {
    try {
      final dio = await ref.read(dioProvider.future);
      await dio.post('/api/typing', data: {'typing': on});
    } catch (_) {
      // 静默：信号是锦上添花，任何失败都不打扰用户
    }
  }

  Future<void> _sendText() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    _input.clear();
    _lastTypingSent = null; // 发送即停报（显式清信号）
    _postTyping(false);
    final reply = widget.replyNotifier?.value;
    widget.replyNotifier?.value = null;
    try {
      if (reply != null) {
        // 引用发送：body.reply_to={id, text 截 60 字}（quoteSnippet 在控制器内截断）
        await ref
            .read(chatControllerProvider.notifier)
            .sendTextReply(text, reply.$1, reply.$2);
      } else {
        await ref.read(chatControllerProvider.notifier).send(text);
      }
    } catch (e) {
      _snack(errorDetail(e));
    }
  }

  /// 定位发位置（对齐 Web chatLocate：权限中文指引 + 1e-5 精度 + 超时/拒签文案）
  Future<void> _locateAndSend() async {
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      _snack('位置权限没给：到「设置 → 应用 → 恋爱空间 → 权限」里打开「位置」，再试一次');
      if (perm == LocationPermission.deniedForever) {
        await Geolocator.openAppSettings();
      }
      return;
    }
    _snack('正在获取位置…');
    try {
      final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.high,
              timeLimit: Duration(seconds: 8)));
      // 精度 1e-5 取整（对齐 Web Math.round(x*1e5)/1e5）
      final lat = (pos.latitude * 1e5).round() / 1e5;
      final lng = (pos.longitude * 1e5).round() / 1e5;
      await ref.read(chatControllerProvider.notifier).sendLocation(lat, lng);
      _snack('位置已发送');
    } catch (_) {
      _snack('暂时定不到位置——室内、地下室或没开 GPS 都会这样，换个地方再试');
    }
  }

  /// 本地预检后发送本机文件（白名单 + 250MB；非法文件剔除并提示，不发请求）。
  /// 🔴 数量上限也在本地预检拦截：超 30 个一个请求都不发——否则全量上传
  /// 必撞服务端 30 次/300s 限流（QA 回归根因）。
  Future<void> _sendFiles(List<ChatLocalFile> files, {String caption = ''}) async {
    final ok = <ChatLocalFile>[];
    for (final f in files) {
      final file = File(f.path);
      if (!await file.exists()) continue;
      final err = validateUploadFile(f.name, await file.length());
      if (err != null) {
        _snack('${f.name}：$err');
        continue;
      }
      ok.add(f);
    }
    if (ok.isEmpty) return;
    if (ok.length > maxMediaPerRecord) {
      _snack('一条消息最多 $maxMediaPerRecord 个附件，先删几张再发');
      return;
    }
    try {
      await ref.read(chatControllerProvider.notifier).sendMedia(ok, caption: caption);
    } catch (e) {
      _snack(e is MediaValidationError ? e.message : errorDetail(e));
    }
  }

  Future<void> _pickFromGallery() async {
    final picked = await ImagePicker().pickMultiImage();
    if (picked.isEmpty) return;
    await _sendFiles(
        picked.map((x) => ChatLocalFile(path: x.path, name: x.name)).toList());
  }

  Future<void> _pickVideo() async {
    final x = await ImagePicker().pickVideo(source: ImageSource.gallery);
    if (x == null) return;
    await _sendFiles([ChatLocalFile(path: x.path, name: x.name)]);
  }

  Future<void> _pickCamera() async {
    final x = await ImagePicker().pickImage(
        source: ImageSource.camera, maxWidth: 2048, imageQuality: 90);
    if (x == null) return;
    await _sendFiles([ChatLocalFile(path: x.path, name: x.name)]);
  }

  // ── 长按录音（微信规格重做：真波形 / 迟滞判定 / 震动 / 60s 与 1s 通则）──

  /// 音量流订阅（真波形数据源）与 60s 上限定时器
  StreamSubscription<Amplitude>? _ampSub;
  Timer? _maxTimer;
  RecordIntent? _lastIntent;

  /// dBFS（约 -160..0）→ 归一化 0..1：-45dB 起听、-8dB 视为满格
  static double _dbToVolume(double db) =>
      ((db + 45) / 37).clamp(0.0, 1.0);

  void _startVolumeStream() {
    voiceDbg('compose _startVolumeStream enter');
    _ampSub?.cancel();
    _ampSub = _recorder
        .amplitudeStream(const Duration(milliseconds: 80))
        .listen((amp) {
      ref.read(chatVolumeProvider.notifier).state = _dbToVolume(amp.current);
    });
    voiceDbg('compose _startVolumeStream exit');
  }

  void _stopVolumeStream() {
    voiceDbg('compose _stopVolumeStream enter');
    _ampSub?.cancel();
    _ampSub = null;
    _maxTimer?.cancel();
    _maxTimer = null;
    _lastIntent = null;
    ref.read(chatVolumeProvider.notifier).state = 0;
    voiceDbg('compose _stopVolumeStream exit');
  }

  /// 2.7.0 第③项：multipart 上传 /api/asr 转写录音文件。
  /// receiveTimeout 45s 仅本请求（Options 层覆盖，不动全局 BaseOptions）；
  /// Cookie 由共享 dio 的 CookieJar 自动带上，X-Love-Space 由拦截器注入。
  Future<String> _asrTranscribeFile(String path) async {
    final dio = await ref.read(dioProvider.future);
    final form = FormData.fromMap({
      'file': await MultipartFile.fromFile(path,
          filename: 'voice.m4a', contentType: DioMediaType('audio', 'mp4')),
    });
    final r = await dio.post('/api/asr',
        data: form,
        options: Options(
          receiveTimeout: const Duration(seconds: 45),
          headers: {'Accept': 'application/json'},
        ));
    final data = r.data;
    if (data is Map && data['text'] != null) {
      return data['text'].toString();
    }
    throw StateError('ASR 响应缺少 text 字段');
  }

  /// 2.7.0 第①项①-1：权限预请求（麦克风图标 tap 路径，未在手势中，
  /// 系统弹窗在此处合规）。结果缓存进 VoiceRecorder 会话级标志。
  /// 弹窗等待用户操作属合法阻塞（不在录音启动链内，无超时要求）。
  Future<void> _preflightPermission() async {
    try {
      final ok = await _recorder.ensurePermission();
      voiceDbg('compose _preflightPermission', 'ok=$ok');
    } catch (e) {
      // 预请求失败不打断 tap 交互；长按时按未授权缓存走提示路径
      voiceDbg('compose _preflightPermission error', 'e=$e');
    }
  }

  Future<void> _startRecording(Offset globalOrigin) async {
    voiceDbg('compose _startRecording enter');
    // 2.7.0 第①项①-1：手势内只读授权缓存，未授权不拉弹窗、不进录音链
    // （预请求在麦克风图标 tap 上完成，见 _preflightPermission）。
    if (!_recorder.permissionGranted) {
      voiceDbg('compose _startRecording no-perm-cache');
      _snack('需要麦克风权限，请点麦克风图标开启后重试',
          tone: ChatToastTone.error);
      return;
    }
    try {
      // 2.7.0 第①项①-3：启动 3 秒超时兜底（TimeoutException 走既有 catch
      // 路径：recycle 收尾 + 「录音失败」提示）；录音启动链内不许有无超时 await。
      await _recorder.start().timeout(const Duration(seconds: 3));
      // ①-4 防幽灵录音：手势已在启动期间松开 → 放弃启动（recycle 收尾，
      // 不置录音态、不起音量流与计时器）
      if (!_pressActive) {
        voiceDbg('compose _startRecording ghost-abort (post-start)');
        await _recorder.recycle();
        return;
      }
      // 开始录音前停掉在播语音（全局播放互斥：录音与试听不同时进行）
      // ignore: unawaited_futures
      ref.read(voicePlaybackProvider.notifier).stop();
      // ①-4：再次校验（stop() 同步返回，但保持逐 await 校验的纪律）
      if (!_pressActive) {
        voiceDbg('compose _startRecording ghost-abort (post-playback-stop)');
        await _recorder.recycle();
        return;
      }
      voiceDbg('compose _startRecording recorder-start-ok');
      _recordOrigin = globalOrigin;
      _lastIntent = RecordIntent.send;
      ref.read(recordFingerProvider.notifier).state = globalOrigin;
      ref.read(chatRecordProvider.notifier).start();
      _startVolumeStream();
      // ①-4：进入录音态前最后校验
      if (!_pressActive) {
        voiceDbg('compose _startRecording ghost-abort (pre-state)');
        _stopVolumeStream();
        ref.read(chatRecordProvider.notifier).stop();
        await _recorder.recycle();
        return;
      }
      // 60s 上限：到时自动按发送收尾（微信同款）
      _maxTimer = Timer(const Duration(seconds: 60), () {
        if (mounted && _recordOrigin != null) _finishRecording();
      });
    } catch (e, s) {
      // [voice-dbg] 取证：真异常不再吞掉，全量落 logcat（只加日志不动控制流）
      voiceDbg('compose _startRecording catch',
          'type=${e.runtimeType} e=${e.toString()}');
      if (e is PlatformException) {
        voiceDbg('compose _startRecording platformException',
            'code=${e.code} message=${e.message} details=${e.details}');
      }
      // 栈截前 20 行（拼单行，防 logcat 按行截断/折叠）
      voiceDbg('compose _startRecording stack',
          'stack=${s.toString().split('\n').take(20).join(' | ')}');
      _recordOrigin = null;
      _stopVolumeStream();
      ref.read(chatRecordProvider.notifier).stop();
      // start 失败后录音器可能处于半初始化态，重建拿干净实例，避免影响下一次
      await _recorder.recycle();
      _snack('录音失败', tone: ChatToastTone.error);
    }
  }

  void _onRecordMove(Offset globalPosition) {
    if (_recordOrigin == null) return;
    // 手指圆环跟随（全局坐标，遮罩内换算）
    ref.read(recordFingerProvider.notifier).state = globalPosition;
    // 判定带：胶囊行横带 x 比例（44%/56%）+ 18dp 迟滞防闪烁
    final next = recordIntentFor(
        x: globalPosition.dx,
        screenWidth: MediaQuery.sizeOf(context).width,
        currentIntent: _lastIntent);
    if (next == _lastIntent) return;
    // 震动反馈：每次进出区域轻震，进入取消区加重
    HapticFeedback.selectionClick();
    if (next == RecordIntent.cancel) HapticFeedback.heavyImpact();
    _lastIntent = next;
    ref.read(chatRecordProvider.notifier).intent(next);
  }

  /// 松手收尾（幂等：手势取消与正常结束都可能回调，靠 _recordOrigin 去重）。
  /// 收尾分两段：先通知 overlay 播 320ms 收尾动画（stop(ending)），
  /// 再落盘/清理录音文件——动画与文件处理并行，互不阻塞。
  Future<void> _finishRecording() async {
    final origin = _recordOrigin;
    _recordOrigin = null;
    final state = ref.read(chatRecordProvider);
    voiceDbg('compose _finishRecording enter',
        'hasOrigin=${origin != null} hasState=${state != null}');
    if (origin == null || state == null) return;
    ref.read(recordFingerProvider.notifier).state = null;
    final intent = state.intent;
    final elapsed = DateTime.now().difference(state.startedAt);
    voiceDbg('compose _finishRecording intent',
        'intent=$intent elapsedMs=${elapsed.inMilliseconds}');
    _stopVolumeStream();
    switch (intent) {
      case RecordIntent.cancel:
        voiceDbg('compose _finish cancel pre stop(ending)');
        ref.read(chatRecordProvider.notifier).stop(ending: RecordEnding.cancel);
        voiceDbg('compose _finish cancel pre recorder.cancel');
        await _recorder.cancel();
        voiceDbg('compose _finish cancel pre recorder.recycle');
        await _recorder.recycle();
        voiceDbg('compose _finish cancel done');
        _snack('已取消录音');
      case RecordIntent.toText:
        // 2.7.0 第③项：转文字实装——按 send 同路径先 stop() 取文件，太短不进
        // 识别；multipart 上传 /api/asr（该请求单独 receiveTimeout 45s，不动
        // 全局 BaseOptions）；成功文本写入输入框（不自动发送，光标文末）；
        // 失败按取消路径清理，绝不静默改发语音。
        voiceDbg('compose _finish toText pre stop(ending)');
        ref.read(chatRecordProvider.notifier).stop(ending: RecordEnding.cancel);
        voiceDbg('compose _finish toText pre recorder stop');
        final toTextFile = await _recorder.stop();
        voiceDbg('compose _finish toText pre recorder.recycle',
            'hasFile=${toTextFile != null}');
        await _recorder.recycle();
        voiceDbg('compose _finish toText done');
        // 录音 < 1 秒同样提示「说话时间太短」不进入识别（与 send 同口径）
        if (toTextFile == null || elapsed < const Duration(seconds: 1)) {
          _snack('说话时间太短', tone: ChatToastTone.warning);
          break;
        }
        ref.read(chatAsrLoadingProvider.notifier).state = true;
        String? text;
        String? errText;
        try {
          text = await _asrTranscribeFile(toTextFile.path);
        } catch (e) {
          errText = errorDetail(e);
          voiceDbg('compose _finish toText error', 'e=${e.toString()}');
        } finally {
          ref.read(chatAsrLoadingProvider.notifier).state = false;
        }
        if (!mounted) break;
        if (text != null && text.isNotEmpty) {
          // 成功：文本写入输入框（不自动发送），光标置于文末供编辑
          _input.value = TextEditingValue(
              text: text,
              selection: TextSelection.collapsed(offset: text.length));
        } else {
          // 失败/超时：临时文件按取消路径清理（已录文件删除，不静默改发）
          try {
            await File(toTextFile.path).delete();
          } catch (_) {}
          _snack(errText != null && errText.isNotEmpty
                  ? '识别失败，本次录音未发送'
                  : '识别失败，本次录音未发送',
              tone: ChatToastTone.error);
        }
      case RecordIntent.send:
        // 通则：短于 1 秒提示「说话时间太短」不发送
        if (elapsed < const Duration(seconds: 1)) {
          voiceDbg('compose _finish send too-short pre stop(ending)');
          ref
              .read(chatRecordProvider.notifier)
              .stop(ending: RecordEnding.cancel);
          voiceDbg('compose _finish send too-short pre recorder.cancel');
          await _recorder.cancel();
          voiceDbg('compose _finish send too-short pre recorder.recycle');
          await _recorder.recycle();
          voiceDbg('compose _finish send too-short done');
          _snack('说话时间太短', tone: ChatToastTone.warning);
          return;
        }
        voiceDbg('compose _finish send pre stop(ending)');
        ref.read(chatRecordProvider.notifier).stop(ending: RecordEnding.send);
        voiceDbg('compose _finish send pre recorder.stop');
        final f = await _recorder.stop();
        voiceDbg('compose _finish send recorder.stop',
            'result=${f == null ? 'null' : f.path}');
        voiceDbg('compose _finish send pre recorder.recycle');
        await _recorder.recycle();
        if (f == null) {
          voiceDbg('compose _finish send stop-returned-null');
          _snack('没有录到声音', tone: ChatToastTone.warning);
          return;
        }
        voiceDbg('compose _finish send pre _sendFiles');
        await _sendFiles([f]);
        voiceDbg('compose _finish send _sendFiles done');
    }
  }

  /// 上传自定义表情到媒体库并加入「我的」（对齐 Web myStickers 语义）
  Future<void> _addMySticker() async {
    final x = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (x == null) return;
    try {
      final bytes = await x.readAsBytes();
      final dio = await ref.read(dioProvider.future);
      final mid = await uploadChatMedia(dio, x.name, bytes);
      final me = ref.read(authProvider.notifier).me;
      await ref
          .read(myStickersProvider.notifier)
          .add(me?.user.id ?? '', mid, x.name);
    } catch (e) {
      // 段 A：上传 4xx（detail 原文）以 MediaValidationError 抛出，直通呈现
      _snack(e is MediaValidationError ? e.message : errorDetail(e));
    }
  }

  /// 点 emoji 只插入文本不弹键盘（对齐 Web insertStickerText）。
  /// 光标偏移按码元差计算：replaceRange 在码元层面操作，❤️/☀️/🌧️ 等多码元
  /// 单字素 emoji 若按字素数算 offset 会落进代理对中间、后续输入错位。
  void _insertEmoji(String em) {
    final value = _input.value;
    final sel = _input.selection;
    final valid = sel.isValid && sel.baseOffset >= 0;
    final start = valid ? sel.start : value.text.length;
    final end = valid && sel.extentOffset >= sel.start ? sel.end : start;
    final newText = value.text.replaceRange(start, end, em);
    _input.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(
          offset: start + (newText.length - value.text.length)),
    );
  }

  /// 表情面板内按字素退格删除（安全处理 ❤️/🌧️/🫶 等多码元 emoji，避免拆断代理对）。
  void _backspaceEmoji() {
    final value = _input.value;
    if (value.text.isEmpty) return;
    final sel = _input.selection;
    final valid = sel.isValid && sel.baseOffset >= 0;
    final start = valid ? sel.start : value.text.length;
    final end = valid && sel.extentOffset >= sel.start ? sel.end : start;
    if (end > start) {
      final newText = value.text.replaceRange(start, end, '');
      _input.value = TextEditingValue(
        text: newText,
        selection: TextSelection.collapsed(offset: start),
      );
      return;
    }
    if (start <= 0) return;
    final before = value.text.substring(0, start);
    final trimmed = before.characters.skipLast(1).toString();
    final after = value.text.substring(start);
    _input.value = TextEditingValue(
      text: '$trimmed$after',
      selection: TextSelection.collapsed(offset: trimmed.length),
    );
  }

  // ── ⊕面板动作（对齐 Web fnPanel 16 格）────────────────────────────

  void _onFnAction(String id) {
    switch (id) {
      case 'media': // 相册 = 服务器媒体库选择器（对齐 Web chatAlbumPick）
        _pickFunction();
        showAlbumPicker(
          context,
          onSend: (mids, caption) async {
            try {
              await ref
                  .read(chatControllerProvider.notifier)
                  .sendMediaIds(mids, caption: caption);
            } catch (e) {
              _snack(errorDetail(e));
            }
          },
          onUpload: () => _showUploadChooser(),
        );
      case 'camera': // 拍摄（对齐 Web chat-shot：拍照）
        _pickFunction();
        _pickCamera();
      case 'bubble': // 聊天气泡（原语音位，2.4.4 第 5 项置换：原顶栏气泡图标同组件同数据源）
        _pickFunction();
        showBubbleSkinSheet(context);
      case 'sticker-panel': // 表情 → 切到贴纸坞（同槽位互换）
        _toggleSticker();
      case 'chat-locate': // 位置（段三：定位+发送）
        _pickFunction();
        _locateAndSend();
      case 'chat-song': // 音乐（段三：在线搜歌；「从歌单选」不出现，歌单属条目 6）
        _pickFunction();
        showSongPicker(context);
      case 'chat-search': // 搜消息（段三：页内筛选已加载窗口）
        _pickFunction();
        widget.onOpenSearch?.call();
      case 'chat-bg': // 聊天背景（段三：背景弹层）
        _pickFunction();
        widget.onOpenWallpaper?.call();
      // ── 2.4.4 第 4 项：迁移期占位全部摘除，接 hub 同款真路由
      // （路由出处=hub 卡片 together_page.dart:99/120/141/148/162/169）──
      case 'tool-calendar': // 共同年历
        _pickFunction();
        context.push('/together/calendar');
      case 'tool-quest': // 恋爱清单
        _pickFunction();
        context.push('/together/quest');
      case 'tool-wish': // 共同愿望
        _pickFunction();
        context.push('/together/wish');
      case 'tool-ledger': // 共同账本
        _pickFunction();
        context.push('/together/ledger');
      case 'tool-period': // 条目 8 段 8-A：与 hub 🌸 宽卡同一 /period 二级页
        _pickFunction();
        context.push('/period');
      case 'dashboard': // 数据看板（条目 6 段 E 已交付页，main.dart /together/dashboard）
        _pickFunction();
        context.push('/together/dashboard');
      case 'weekly': // 回忆周报（条目 6 段 E 已交付页，main.dart /together/weekly）
        _pickFunction();
        context.push('/together/weekly');
      case 'watch': // 一起看（双人同步放映室 + HPP 插件 / Happy Capy / 相册视频）
        _pickFunction();
        context.push('/watch');
    }
  }

  /// 相册「上传」：本机选择器（Web 是 file input 收图+视频；Flutter 分两路多选图/选视频）。
  /// 2.4.1 通则 B：二选一弹层改底部选择单。
  Future<void> _showUploadChooser() async {
    final choice = await showSelectionSheet<String>(
      context: context,
      title: '上传',
      selected: '',
      options: const [
        SelectionOption(value: 'image', label: '图片（可多选）'),
        SelectionOption(value: 'video', label: '视频'),
      ],
    );
    if (choice == 'image') await _pickFromGallery();
    if (choice == 'video') await _pickVideo();
  }

  // ── UI ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 外壳前景是否走浅色：深色底（dark 或 immersive 压黑）一律白字白图标。
    final onDark = chromeIsDark(widget.dark, widget.immersive);
    // 必须读窗口原始 insets：Scaffold 已把 body 子树的 viewInsets.bottom 清零
    //（见 _windowKeyboardInsets 注释），用 MediaQuery 会让键盘高度被算两遍。
    final insets = _windowKeyboardInsets(context);
    // 布局口径用 slotOccupied，不用 slot：面板被键盘临时压住期间槽位仍占位，
    // slotHeight + insets ≡ kbHeight 在整段互切过渡里恒成立，输入栏位置与
    // 尺寸逐帧不变，位移只由系统键盘提供。
    final slotOccupied = _slots.slotOccupied;
    final visibleSlot = _slots.visibleSlot;
    // 槽位高度=键盘实测高度（等高推导，见 keyboard_metrics.dart）：
    // · 面板/坞占位：slotHeight = (kbHeight - insets).clamp(0, kbHeight)
    //   → 键盘↔面板两两切换时输入栏位置逐帧不动（总高度恒定）；
    // · 从零展开（insets==0 且无键盘参与）→ 槽位 0 → kbHeight 走抬升动画。
    final kbHeight = _effectiveKeyboardHeight;
    final slotHeight = slotHeightFor(
        slotOpen: slotOccupied, insets: insets, kbHeight: kbHeight);
    // 键盘参与的整段过渡（含 insets 归零收尾帧）零动画，杜绝末尾补一段展开；
    // 只有无键盘参与的从零展开 / 亲手收起才保留 200ms 电梯动效。
    final animDuration = slotAnimationDuration(
        slotOccupied: slotOccupied, keyboardActive: _keyboardTransition);
    final reply = widget.replyNotifier?.value;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      // 引用悬浮胶囊（与下方输入栏同边距同圆角语言，左端主题色竖标 + 柔和取消胶囊）
      if (reply != null)
        Container(
          width: double.infinity,
          margin: const EdgeInsets.fromLTRB(10, 0, 10, 6),
          decoration: widget.immersive
              ? chatMediaSurfaceDecoration(context, radius: 16)
              : BoxDecoration(
                  color: chatChromeColor(theme,
                      immersive: widget.immersive, dark: widget.dark),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: onDark
                        ? Colors.white.withValues(alpha: 0.14)
                        : theme.colorScheme.outlineVariant.withValues(alpha: 0.50),
                    width: 0.8,
                  ),
                ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(children: [
            Container(
              width: 3,
              height: 16,
              decoration: BoxDecoration(
                color: onDark ? Colors.white70 : theme.colorScheme.primary,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.reply_rounded,
                size: 15, color: onDark ? Colors.white70 : theme.colorScheme.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text('引用：${quoteSnippet(reply.$2)}',
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: onDark ? Colors.white.withValues(alpha: 0.88) : null)),
            ),
            const SizedBox(width: 8),
            GlassTapScale(
              pressedScale: 0.92,
              child: GestureDetector(
                onTap: () {
                  HapticFeedback.selectionClick();
                  widget.replyNotifier?.value = null;
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: onDark
                        ? Colors.white.withValues(alpha: 0.12)
                        : theme.colorScheme.primaryContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text('取消',
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: onDark
                            ? Colors.white.withValues(alpha: 0.92)
                            : theme.colorScheme.primary,
                      )),
                ),
              ),
            ),
          ]),
        ),
      // 输入栏：悬浮胶囊（用户定版：不贴屏幕底边，四周留边、整体大圆角）。
      // SafeArea 包在胶囊外——胶囊整体浮在系统导航条上方。
      // 深色外壳与面板同源取色；胶囊态不再要顶部分隔线。
      SafeArea(
        top: false,
        bottom: !slotOccupied && insets == 0,
        child: Container(
          margin: const EdgeInsets.fromLTRB(10, 0, 10, 8),
          decoration: widget.immersive
              ? chatMediaSurfaceDecoration(context, radius: _composeOuterRadius)
              : BoxDecoration(
                  color: chatChromeColor(theme,
                      immersive: widget.immersive, dark: widget.dark),
                  borderRadius: BorderRadius.circular(_composeOuterRadius),
                  border: Border.all(
                    color: onDark
                        ? Colors.white.withValues(alpha: 0.14)
                        : theme.colorScheme.outlineVariant.withValues(alpha: 0.55),
                    width: _composeStrokeWidth,
                  ),
                  boxShadow: appleCardShadows(onDark),
                ),
          padding: const EdgeInsets.all(_composePadding),
          // 🔴 07 打回真根因（第三层）：ChatCompose 顶层 Column 交叉轴
          // loose → 本 Row 收缩到内容宽 → Expanded 没有 flex 剩余空间
          // 可分 → TextField 收缩到文本宽横向一路长、maxLines 折行从未
          // 生效（hint 宽恰好≈容器宽把问题掩到 07 才暴露）。钉死全宽
          // 让 Row 拿 tight 约束、Expanded 恢复 flex 分配。
          // 🔴 07 第二轮：常驻三按钮原占 152px 把文本区挤到 58%、折行
          // 点钉死在 60%——按钮收敛 30px 小圆钮。
          // 🔴 07 第三轮打回：第二轮的「细行+独立输入行」两层形态被
          // 判读为重复渲染（TextField 实际全树唯一，结构断言钉死），
          // 细行右对齐空底贴胶囊 26px 圆弧顶产生「左裁切/圆角被切」
          // 观感。回归单条形态：气泡（Expanded）+ 发送/表情/＋ 同一行；
          // 气泡内宽即文本可用宽的唯一来源，折行点落在气泡内宽 90%
          // 以后；键盘开合/面板互换输入区始终单条不错位。
          child: SizedBox(
            width: double.infinity,
            child: Row(children: [
              Expanded(
                // 2.4.10 第 07 项：换行高度轻微过冲再回弹（围栏内：只动
                // 输入栏自身高度，槽位/键盘体系零碰）。
                child: _OvershootGrow(
                  textKey: _inputFieldKey,
                  controller: _input,
                  motion: context.motionOn,
                  child: TextField(
                    key: _inputFieldKey,
                    controller: _input,
                    focusNode: _focus,
                    onChanged: (_) => _reportTyping(),
                    minLines: 1,
                    maxLines: 4, // 约 4 行封顶内部滚动（对齐 Web autoGrow）
                    maxLength: 20000,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _sendText(),
                    style: TextStyle(color: onDark ? Colors.white : null),
                    cursorColor: onDark ? Colors.white70 : null,
                    decoration: InputDecoration(
                      hintText: '发消息或按住说话…',
                      hintStyle: widget.immersive
                          ? const TextStyle(color: Colors.white)
                          : TextStyle(color: onDark ? Colors.white60 : null),
                      isDense: true,
                      filled: true,
                      fillColor: onDark
                          ? Colors.white.withValues(alpha: 0.14)
                          : null,
                      counterText: '',
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(_composeInputRadius),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // 有文字时语音位换发送钮（对齐 Web form.has-text）；三钮统一 32×32 圆胶囊 + 激活态高亮 + 轻弹反馈。
              if (!_hasText)
                GlassTapScale(
                  pressedScale: 0.88,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onLongPressStart: (d) {
                      voiceDbg('compose gesture longPressStart',
                          'x=${d.globalPosition.dx} y=${d.globalPosition.dy}');
                      _pressActive = true; // ①-4：同步置位，先于一切异步
                      _startRecording(d.globalPosition);
                    },
                    onLongPressMoveUpdate: (d) =>
                        _onRecordMove(d.globalPosition),
                    onLongPressEnd: (_) {
                      voiceDbg('compose gesture longPressEnd');
                      _pressActive = false; // ①-4：同步清零
                      _finishRecording();
                    },
                    onLongPressCancel: () {
                      voiceDbg('compose gesture longPressCancel');
                      _pressActive = false; // ①-4：同步清零
                      _finishRecording();
                    },
                    onTap: () {
                      // 2.7.0 第①项①-1：权限预请求挂在这类 tap 上（未在手势中，
                      // 弹窗合规）；结果缓存为会话级标志，长按内只读。
                      _preflightPermission();
                      _snack('长按录音，松开发送；滑到左上取消、右上转文字');
                    },
                    child: Semantics(
                      button: true,
                      label: '长按录音',
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: onDark
                              ? Colors.white.withValues(alpha: 0.10)
                              : theme.colorScheme.surfaceContainerHighest
                                  .withValues(alpha: 0.58),
                        ),
                        alignment: Alignment.center,
                        child: Icon(Icons.mic_rounded,
                            size: 18,
                            color: onDark
                                ? Colors.white
                                : theme.colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                )
              else
                GlassTapScale(
                  pressedScale: 0.88,
                  child: IconButton.filled(
                    tooltip: '发送',
                    onPressed: _sendText,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    style: IconButton.styleFrom(
                      fixedSize: const Size(30, 30),
                      minimumSize: const Size(30, 30),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.send_rounded, size: 17),
                  ),
                ),
              const SizedBox(width: 3),
              GlassTapScale(
                pressedScale: 0.88,
                child: IconButton(
                  tooltip: '表情',
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    _toggleSticker();
                  },
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                  style: IconButton.styleFrom(
                    fixedSize: const Size(30, 30),
                    minimumSize: const Size(30, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: _slots.slot == InputSlot.sticker
                        ? (onDark
                            ? Colors.white.withValues(alpha: 0.22)
                            : theme.colorScheme.primaryContainer
                                .withValues(alpha: 0.88))
                        : (onDark
                            ? Colors.white.withValues(alpha: 0.10)
                            : theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.58)),
                  ),
                  color: _slots.slot == InputSlot.sticker
                      ? (onDark ? Colors.white : theme.colorScheme.primary)
                      : (onDark
                          ? Colors.white
                          : theme.colorScheme.onSurfaceVariant),
                  icon: const Icon(Icons.emoji_emotions_rounded, size: 18),
                ),
              ),
              const SizedBox(width: 3),
              GlassTapScale(
                pressedScale: 0.88,
                child: IconButton(
                  tooltip: '更多',
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    _toggleFn();
                  },
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                  style: IconButton.styleFrom(
                    fixedSize: const Size(30, 30),
                    minimumSize: const Size(30, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: _slots.slot == InputSlot.fn
                        ? (onDark
                            ? Colors.white.withValues(alpha: 0.22)
                            : theme.colorScheme.primaryContainer
                                .withValues(alpha: 0.88))
                        : (onDark
                            ? Colors.white.withValues(alpha: 0.10)
                            : theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.58)),
                  ),
                  color: _slots.slot == InputSlot.fn
                      ? (onDark ? Colors.white : theme.colorScheme.primary)
                      : (onDark
                          ? Colors.white
                          : theme.colorScheme.onSurfaceVariant),
                  icon: Icon(
                    _slots.slot == InputSlot.fn
                        ? Icons.close_rounded
                        : Icons.add_circle_outline_rounded,
                    size: 18,
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
      // 底部槽位（键盘/⊕/坞互斥共用）：等高槽位——面板内容钉顶部、被槽位
      // 裁剪露出（内容超高内部滚动）；键盘过渡期零动画逐帧追踪等高公式
      AnimatedContainer(
        duration: animDuration,
        curve: Curves.easeOutCubic,
        height: slotHeight,
        clipBehavior: Clip.hardEdge,
        decoration: const BoxDecoration(),
        child: OverflowBox(
          alignment: Alignment.topCenter,
          minHeight: 0,
          maxHeight: kbHeight,
          // 宽度沿用父约束（槽位宽度）：这里若给 maxWidth 无界，面板内容
          // 布局直接失败 → 槽位空白（段三真机缺陷 2 根因）
          child: visibleSlot == InputSlot.fn
              ? _FnPanel(
                  height: kbHeight,
                  immersive: widget.immersive,
                  dark: widget.dark,
                  onAction: _onFnAction)
              : visibleSlot == InputSlot.sticker
                  ? _StickerDock(
                      height: kbHeight,
                      immersive: widget.immersive,
                      dark: widget.dark,
                      tab: _stickerTab,
                      onTab: (t) => setState(() => _stickerTab = t),
                      onEmoji: _insertEmoji,
                      onBackspace: _hasText ? _backspaceEmoji : null,
                      onPickFunction: _pickFunction,
                      onAddSticker: _addMySticker,
                    )
                  : const SizedBox(),
        ),
      ),
    ]);
  }
}

// ── ⊕功能面板（16 格对齐 Web fnPanel）────────────────────────────────

/// ── 面板悬浮面（2.4.4 第 1 项）────────────────────────────────────────
/// 工具面板与表情面板共用的容器单一事实源：左右 10 / 底 10 / 顶 4 边距、
/// 圆角 26、chatChromeColor 底——与输入栏胶囊同 margin 同圆角。改这里
/// 一处两个面板同步生效（护栏测试钉死 kChatPanelPadding/kChatPanelRadius）。
const EdgeInsets kChatPanelPadding = EdgeInsets.fromLTRB(10, 4, 10, 10);
const double kChatPanelRadius = 26;

class _PanelSurface extends StatelessWidget {
  const _PanelSurface({
    required this.height,
    required this.immersive,
    required this.dark,
    required this.surfaceKey,
    required this.child,
    this.contentPadding = EdgeInsets.zero,
  });

  final double height;
  final bool immersive;
  final bool dark;
  final Key surfaceKey;
  final EdgeInsets contentPadding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onDark = chromeIsDark(dark, immersive);
    return SizedBox(
      height: height,
      child: Padding(
        padding: kChatPanelPadding,
        child: Container(
          key: surfaceKey,
          width: double.infinity,
          decoration: immersive
              ? chatMediaSurfaceDecoration(context, radius: kChatPanelRadius)
              : BoxDecoration(
                  color: chatChromeColor(theme, immersive: immersive, dark: dark),
                  borderRadius: BorderRadius.circular(kChatPanelRadius),
                  border: Border.all(
                    color: onDark
                        ? Colors.white.withValues(alpha: 0.14)
                        : theme.colorScheme.outlineVariant.withValues(alpha: 0.55),
                    width: 0.8,
                  ),
                  boxShadow: appleCardShadows(onDark),
                ),
          padding: contentPadding,
          child: child,
        ),
      ),
    );
  }
}

/// ⊕工具面板（悬浮胶囊：用户定版与输入框同宽同圆角，浮在底部）。
class _FnPanel extends StatelessWidget {
  const _FnPanel(
      {required this.height,
      required this.immersive,
      required this.dark,
      required this.onAction});
  final double height;
  final bool immersive;
  final bool dark;
  final void Function(String id) onAction;

  static const List<(String, IconData, String)> tiles = [
    ('media', Icons.photo_rounded, '相册'),
    ('camera', Icons.photo_camera_rounded, '拍摄'),
    ('bubble', Icons.chat_bubble_rounded, '聊天气泡'),
    ('sticker-panel', Icons.emoji_emotions_rounded, '表情'),
    ('chat-locate', Icons.location_on_rounded, '位置'),
    ('chat-song', Icons.music_note_rounded, '音乐'),
    ('chat-search', Icons.search_rounded, '搜消息'),
    ('chat-bg', Icons.wallpaper_rounded, '聊天背景'),
    ('tool-calendar', Icons.calendar_month_rounded, '共同年历'),
    ('tool-quest', Icons.checklist_rounded, '恋爱清单'),
    ('tool-wish', Icons.star_rounded, '共同愿望'),
    ('tool-ledger', Icons.menu_book_rounded, '共同账本'),
    ('tool-period', Icons.favorite_rounded, '生理期'),
    ('dashboard', Icons.grid_view_rounded, '数据看板'),
    ('weekly', Icons.schedule_rounded, '回忆周报'),
    ('watch', Icons.live_tv_rounded, '一起看'),
  ];

  @override
  Widget build(BuildContext context) {
    final onDark = chromeIsDark(dark, immersive);
    // 悬浮胶囊（与输入框同宽同圆角，浮在底部；容器与表情面板共用 _PanelSurface）。
    // 固定 4×4 布局：Column+Row 均分，不用 GridView——网格天然可滚动，
    // 真机上内容不满一屏也能拖动（用户反馈的「上下滑动一点点」根因）。
    return _PanelSurface(
      height: height,
      immersive: immersive,
      dark: dark,
      surfaceKey: const Key('fn-panel-surface'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Column(children: [
        for (var row = 0; row < 4; row++)
          Expanded(
            child: Row(children: [
              for (var col = 0; col < 4; col++)
                Expanded(
                  child: _FnCell(
                    tile: tiles[row * 4 + col],
                    onDark: onDark,
                    onTap: () => onAction(tiles[row * 4 + col].$1),
                  ),
                ),
            ]),
          ),
      ]),
    );
  }
}

/// ⊕面板单格（固定布局用；图标徽章+文字居中）。
class _FnCell extends StatelessWidget {
  const _FnCell(
      {required this.tile, required this.onDark, required this.onTap});
  final (String, IconData, String) tile;
  final bool onDark;
  final VoidCallback onTap;

  static AppleIconTone _toneFor(String id) => switch (id) {
        'media' => AppleIconTone.sky,
        'camera' => AppleIconTone.coral,
        'bubble' => AppleIconTone.pink,
        'sticker-panel' => AppleIconTone.amber,
        'chat-locate' => AppleIconTone.emerald,
        'chat-song' => AppleIconTone.purple,
        'chat-search' => AppleIconTone.blue,
        'chat-bg' => AppleIconTone.teal,
        'tool-calendar' => AppleIconTone.blue,
        'tool-quest' => AppleIconTone.coral,
        'tool-wish' => AppleIconTone.purple,
        'tool-ledger' => AppleIconTone.amber,
        'tool-period' => AppleIconTone.rose,
        'dashboard' => AppleIconTone.indigo,
        'weekly' => AppleIconTone.sky,
        'watch' => AppleIconTone.pink,
        _ => AppleIconTone.slate,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(2.5),
      child: GlassTapScale(
        pressedScale: 0.90,
        child: Material(
          color: onDark
              ? Colors.white.withValues(alpha: 0.055)
              : theme.colorScheme.surfaceContainerHighest
                  .withValues(alpha: 0.34),
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              HapticFeedback.lightImpact();
              onTap();
            },
            child: LayoutBuilder(
              builder: (context, cellConstraints) {
                final h = cellConstraints.maxHeight;
                final badgeSize = h.isFinite ? (h * 0.52).clamp(26.0, 36.0) : 36.0;
                final gap = h.isFinite && h < 62 ? 2.0 : 5.0;
                return Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    AppleIconBadge(
                      icon: tile.$2,
                      tone: _toneFor(tile.$1),
                      size: badgeSize,
                    ),
                    SizedBox(height: gap),
                    Flexible(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: Text(
                          tile.$3,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: onDark
                                ? Colors.white.withValues(alpha: 0.92)
                                : theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

// ── 贴纸坞（emoji 两组 + 3 内置包 + 我的）────────────────────────────

class _StickerDock extends ConsumerWidget {
  const _StickerDock({
    required this.height,
    required this.immersive,
    required this.dark,
    required this.tab,
    required this.onTab,
    required this.onEmoji,
    required this.onBackspace,
    required this.onPickFunction,
    required this.onAddSticker,
  });
  final double height;
  final bool immersive;
  final bool dark;
  final String tab;
  final void Function(String tab) onTab;
  final void Function(String emoji) onEmoji;
  final VoidCallback? onBackspace;
  final VoidCallback onPickFunction;
  final VoidCallback onAddSticker;

  StickerPack? _packOf(String tab) {
    for (final p in stickerPacks) {
      if (p.id == tab) return p;
    }
    return null;
  }

  String _noteFor(String tab) {
    if (tab == 'spicy') return '这些只属于你们两个人的小秘密 🔒';
    if (tab == 'mine') return '只存于本机列表 · 图片保存在你们的空间里';
    if (_packOf(tab) != null) return '点一下，直接发给 TA';
    return '点一下，就能打进输入框';
  }

  bool get _isEmojiTab => tab == 'cute' || tab == 'spicy';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final onDark = chromeIsDark(dark, immersive);
    return _PanelSurface(
      height: height,
      immersive: immersive,
      dark: dark,
      surfaceKey: const Key('sticker-panel-surface'),
      child: Column(children: [
        // 顶部胶囊页签条（对齐 Web renderStickerTabs 顺序与文案）
        SizedBox(
          height: 44,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            children: [
              for (final (id, label) in stickerTabs)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: GlassTapScale(
                    pressedScale: 0.94,
                    child: TextButton(
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        onTab(id);
                      },
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        minimumSize: const Size(0, 34),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                          side: tab == id
                              ? BorderSide(
                                  color: onDark
                                      ? Colors.white.withValues(alpha: 0.24)
                                      : cs.primary.withValues(alpha: 0.26),
                                  width: 0.8,
                                )
                              : BorderSide.none,
                        ),
                        backgroundColor: tab == id
                            ? (onDark
                                ? Colors.white.withValues(alpha: 0.18)
                                : cs.primaryContainer.withValues(alpha: 0.84))
                            : Colors.transparent,
                        foregroundColor: tab == id
                            ? (onDark ? Colors.white : cs.onPrimaryContainer)
                            : (onDark ? Colors.white70 : cs.onSurfaceVariant),
                        textStyle: theme.textTheme.labelMedium?.copyWith(
                          fontWeight:
                              tab == id ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                      child: Text(label),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Divider(
          height: 1,
          indent: 12,
          endIndent: 12,
          color: onDark
              ? Colors.white.withValues(alpha: 0.14)
              : cs.outlineVariant.withValues(alpha: 0.55),
        ),
        Expanded(child: _body(context, ref, onDark)),
        // 底部提示 + emoji 页签自带退格键，不用关掉表情盘也能删表情
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 10, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _noteFor(tab),
                  textAlign: _isEmojiTab ? TextAlign.left : TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 11.5,
                    color: onDark ? Colors.white60 : cs.outline,
                  ),
                ),
              ),
              if (_isEmojiTab) ...[
                const SizedBox(width: 8),
                GlassTapScale(
                  enabled: onBackspace != null,
                  pressedScale: 0.90,
                  child: Material(
                    color: onDark
                        ? Colors.white
                            .withValues(alpha: onBackspace != null ? 0.14 : 0.06)
                        : cs.surfaceContainerHighest.withValues(
                            alpha: onBackspace != null ? 0.72 : 0.35),
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      key: const Key('sticker-backspace'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: onBackspace == null
                          ? null
                          : () {
                              HapticFeedback.selectionClick();
                              onBackspace!();
                            },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        child: Icon(
                          Icons.backspace_outlined,
                          size: 16,
                          color: onBackspace == null
                              ? (onDark
                                  ? Colors.white24
                                  : cs.onSurfaceVariant.withValues(alpha: 0.35))
                              : (onDark ? Colors.white : cs.onSurfaceVariant),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ]),
    );
  }

  Widget _body(BuildContext context, WidgetRef ref, bool onDark) {
    final pack = _packOf(tab);
    if (tab == 'mine') return _mineGrid(context, ref, onDark);
    if (pack != null) return _packGrid(context, ref, pack, onDark);
    return _emojiGrid(context, tab == 'spicy' ? spicyEmoji : cuteEmoji, onDark);
  }

  Widget _emojiGrid(BuildContext context, List<String> list, bool onDark) {
    return LayoutBuilder(builder: (context, constraints) {
      // 按面板净宽自适应 6–7 列（393dp 下 7 列每格约 48×48dp），告别 8 列拥挤裁切
      final usable = (constraints.maxWidth - 24).clamp(240.0, 900.0);
      final cols = (usable / 48).floor().clamp(6, 7);
      return GridView.builder(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: cols,
          mainAxisSpacing: 6,
          crossAxisSpacing: 4,
          childAspectRatio: 1.05,
        ),
        itemCount: list.length,
        itemBuilder: (context, i) {
          final em = list[i];
          return GlassTapScale(
            pressedScale: 0.84,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              splashColor: Theme.of(context)
                  .colorScheme
                  .primary
                  .withValues(alpha: onDark ? 0.22 : 0.14),
              onTap: () {
                HapticFeedback.selectionClick();
                onEmoji(em);
              },
              child: Center(
                child: Text(
                  em,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 28, height: 1.15),
                ),
              ),
            ),
          );
        },
      );
    });
  }

  Widget _packGrid(
      BuildContext context, WidgetRef ref, StickerPack pack, bool onDark) {
    final tileFill = onDark
        ? Colors.white.withValues(alpha: 0.06)
        : Theme.of(context)
            .colorScheme
            .surfaceContainerHighest
            .withValues(alpha: 0.36);

    Widget buildTile(Widget art, VoidCallback onTap) {
      return GlassTapScale(
        pressedScale: 0.90,
        child: Material(
          color: tileFill,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              HapticFeedback.lightImpact();
              onTap();
            },
            child: Padding(
              padding: const EdgeInsets.all(5),
              child: art,
            ),
          ),
        ),
      );
    }

    // 2.4.4 本地包（大表情/梗图）：资产打包进 App，面板离线秒开，无需 base
    if (pack.local) {
      return LayoutBuilder(builder: (context, constraints) {
        final cols = constraints.maxWidth < 340 ? 4 : 5;
        return GridView.builder(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
          ),
          padding: const EdgeInsets.all(10),
          itemCount: pack.count,
          itemBuilder: (context, i) {
            final path = '/static/stickers/${pack.dir}/$i.${pack.ext}';
            return buildTile(
              Image.asset(
                'assets/stickers/${pack.dir}/$i.${pack.ext}',
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => const SizedBox(),
              ),
              () {
                onPickFunction(); // 发送即收起贴纸坞（对齐 Web dock.hidden=true）
                ref
                    .read(chatControllerProvider.notifier)
                    .sendSticker(path); // 服务端相对路径（资产双落位）
              },
            );
          },
        );
      });
    }
    final base = ref.watch(chatBaseProvider).value;
    if (base == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return LayoutBuilder(builder: (context, constraints) {
      final cols = constraints.maxWidth < 340 ? 4 : 5;
      return GridView.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: cols,
          mainAxisSpacing: 8,
          crossAxisSpacing: 8,
        ),
        padding: const EdgeInsets.all(10),
        itemCount: pack.count,
        itemBuilder: (context, i) {
          final path = '/static/stickers/${pack.dir}/$i.${pack.ext}';
          final url = '$base$path';
          return buildTile(
            pack.ext == 'webm'
                ? StickerVideoView(url: url)
                : CachedNetworkImage(
                    imageUrl: url,
                    fit: BoxFit.contain,
                    memCacheWidth: (88 * MediaQuery.devicePixelRatioOf(context))
                        .round()
                        .clamp(120, 320),
                    placeholder: (_, _) => const SizedBox(),
                    errorWidget: (_, _, _) => const SizedBox(),
                  ),
            () {
              onPickFunction(); // 发送即收起贴纸坞（对齐 Web dock.hidden=true）
              ref.read(chatControllerProvider.notifier).sendSticker(path);
            },
          );
        },
      );
    });
  }

  Widget _mineGrid(BuildContext context, WidgetRef ref, bool onDark) {
    final stickers = ref.watch(myStickersProvider);
    final base = ref.watch(chatBaseProvider).value;
    final me = ref.watch(authProvider.notifier).me;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (stickers.isEmpty) {
      // 空态逐字对齐 Web stickerTabHTML('mine')
      return Center(
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Text('还没有专属表情包\n点下面收第一张，一点就能发给 TA',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                  color: onDark ? Colors.white60 : cs.outline, height: 1.45)),
          const SizedBox(height: 12),
          FilledButton.tonal(
              onPressed: onAddSticker, child: const Text('＋ 添加表情包')),
        ]),
      );
    }
    final tileFill = onDark
        ? Colors.white.withValues(alpha: 0.06)
        : cs.surfaceContainerHighest.withValues(alpha: 0.36);
    return GridView.builder(
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 4,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
      ),
      padding: const EdgeInsets.all(10),
      itemCount: stickers.length + 1,
      itemBuilder: (context, i) {
        // 末尾固定「＋ 添加表情包」格（对齐 Web sticker-add）
        if (i == stickers.length) {
          return GlassTapScale(
            pressedScale: 0.92,
            child: Material(
              color: onDark
                  ? Colors.white.withValues(alpha: 0.08)
                  : cs.primaryContainer.withValues(alpha: 0.38),
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: onAddSticker,
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: onDark
                          ? Colors.white.withValues(alpha: 0.18)
                          : cs.primary.withValues(alpha: 0.25),
                      width: 0.8,
                    ),
                  ),
                  padding: const EdgeInsets.all(6),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.add_photo_alternate_outlined,
                        size: 22,
                        color: onDark ? Colors.white70 : cs.primary,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '＋ 添加表情包',
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: onDark ? Colors.white70 : cs.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }
        final s = stickers[i];
        final url = base == null ? '' : mediaUrl(base, s.mid);
        return Stack(children: [
          Positioned.fill(
            child: GlassTapScale(
              pressedScale: 0.92,
              child: Material(
                color: tileFill,
                borderRadius: BorderRadius.circular(14),
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    HapticFeedback.lightImpact();
                    onPickFunction();
                    ref
                        .read(chatControllerProvider.notifier)
                        .sendCustomSticker(s.mid);
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(5),
                    child: url.isEmpty
                        ? const SizedBox()
                        : CachedNetworkImage(
                            imageUrl: url,
                            memCacheWidth:
                                (96 * MediaQuery.devicePixelRatioOf(context))
                                    .round()
                                    .clamp(120, 360),
                            httpHeaders: ref
                                .watch(mediaCookieHeadersProvider)
                                .value,
                            fit: BoxFit.contain,
                            placeholder: (_, _) => const SizedBox(),
                            errorWidget: (_, _, _) => const SizedBox(),
                          ),
                  ),
                ),
              ),
            ),
          ),
          // 删除角标（带细白边隔离贴纸本体，对齐 Web sticker-del）
          Positioned(
            right: 2,
            top: 2,
            child: InkWell(
              onTap: () {
                HapticFeedback.selectionClick();
                ref
                    .read(myStickersProvider.notifier)
                    .remove(me?.user.id ?? '', s.mid);
              },
              child: Container(
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  color: cs.error,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: onDark ? Colors.black54 : Colors.white,
                    width: 1.2,
                  ),
                ),
                alignment: Alignment.center,
                child: const Icon(Icons.close, size: 11, color: Colors.white),
              ),
            ),
          ),
        ]);
      },
    );
  }
}

// ── 2.4.10 第 07 项：气泡边打边长（Live Bubble）──────────────────
// 每换一行，输入气泡整块往上长高，高度带轻微过冲再回弹（easeOutBack）；
// 退格整块缩回。上方消息列表与气泡共用同一个高度值——本组件只改
// 输入栏自身高度（Column 主轴），Expanded 反向列表与 Scaffold 压缩
// 天然同步让位，不各走各的。
// 🔴 围栏（红线零碰）：键盘/面板高度计算、追高、等高切换、kbHeight
// 槽位逻辑（keyboard_metrics.dart 三件套 / 槽位 AnimatedContainer /
// _windowKeyboardInsets）一律不动——本组件与槽位体系正交。
class _OvershootGrow extends StatefulWidget {
  const _OvershootGrow({
    required this.textKey,
    required this.controller,
    required this.motion,
    required this.child,
  });

  final GlobalKey textKey;
  final TextEditingController controller;
  final bool motion; // 动效总开关门控（关闭=直接跳变）
  final Widget child;

  @override
  State<_OvershootGrow> createState() => _OvershootGrowState();
}

class _OvershootGrowState extends State<_OvershootGrow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 220));
  double? _target; // TextField 自然高
  double? _from; // 动画起点
  double? _display; // 当前显示高（build 内回写，供下次动画取起点）

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_scheduleMeasure);
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant _OvershootGrow old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_scheduleMeasure);
      widget.controller.addListener(_scheduleMeasure);
      _scheduleMeasure();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_scheduleMeasure);
    _c.dispose();
    super.dispose();
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box =
          widget.textKey.currentContext?.findRenderObject() as RenderBox?;
      final h = box?.size.height;
      if (h == null || h <= 0) return;
      if (_target == h) return;
      final first = _target == null;
      setState(() {
        _from = _display ?? _target ?? h;
        _target = h;
      });
      if (!first && widget.motion && _from != h) {
        _c.forward(from: 0);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, cons) {
      // 🔴 07 打回第四层根因：首帧若直接 return child（无包装），
      // Expanded(ParentDataWidget) 只在 mount 时对「当时最深 renderObject」
      // 应用 flex parent data——后来才出现的 LayoutBuilder 永远拿不到
      // flex 分配（收缩到内容宽，乙测实证）。首帧起就渲染同构
      // LayoutBuilder 链，parent data 一次写对。
      final w = cons.maxWidth;
      if (_target == null) {
        // 首帧：只钉宽（同构链保住 flex parent data），高度交 child 自然
        // 布局（OverflowBox 在无界纵向会取 biggest 炸 infinite，首测实证）。
        return SizedBox(width: w, child: widget.child);
      }
      return _morphBody(cons);
    });
  }

  Widget _morphBody(BoxConstraints cons) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) {
        final t = widget.motion ? _c.value : 1.0;
        // easeOutBack：过冲超过目标高度再回弹（轻微，曲线自带）。
        const c1 = 0.6, c3 = c1 + 1;
        final x = t - 1;
        final v = 1 + c3 * x * x * x + c1 * x * x;
        final display =
            (_from ?? _target!) + ((_target! - (_from ?? _target!)) * v);
        _display = display;
        final w = cons.maxWidth;
        return SizedBox(
          height: display,
          child: OverflowBox(
            // 🔴 07 打回约束三定律（逐层实测）：
            // ① 宽度必须显式=min=max=父宽——OverflowBox 未设维度对子的
            //    默认约束是 0..∞ 非透传，无界宽=横向长永不折行；
            // ② 高度必须显式放开 0..∞——SizedBox 的 tight 高会透传进
            //    OverflowBox 把 child 钉死旧高，测量死锁（气泡永不长高）；
            // ③ 容器自身高度才吃动画值（过冲>自然高时顶部露底色，回弹贴合）。
            minWidth: w,
            maxWidth: w,
            minHeight: 0,
            maxHeight: double.infinity,
            alignment: Alignment.bottomLeft,
            child: child,
          ),
        );
      },
      child: widget.child,
    );
  }
}
