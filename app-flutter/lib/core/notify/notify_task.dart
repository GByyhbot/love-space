/// 2.4.5 甲组 · 前台服务 TaskHandler（服务 isolate）。
/// + 2.8.8 通知延迟修复：
/// · 死链自愈：_probe() 对齐前台 sse_client.dart —— 探针成功且距上次事件 >=25s
///   时，无论 _sseSub 是否为空，强掐旧流/在途请求并立即重连（自愈上限 <=35s）；
/// · _connect() 加 _connecting 防重入锁 + Dio CancelToken，杜绝连接泄漏；
/// · 弹窗解耦：后台 isolate 直接初始化 flutter_local_notifications 并弹窗，
///   仅确认弹出（或主 isolate 确认送达 ack）后才写入 NotifiedStore；
/// · 修复未读持平漏判：unread != _lastUnread（或 other/peer=true）触发补拉，
///   保留 NotifiedStore 去重；
/// · 端侧 30 条通知延迟环形日志（emit->recv / recv->show / screen_interactive）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import '../chat/chat_models.dart';
import '../config.dart';
import '../../features/notify/notify_models.dart' show NoticeItem;
import 'local_notifications.dart';
import 'notified_store.dart';
import 'notify_session.dart';
import 'notify_decision.dart';
import 'notify_latency_log.dart';
import 'package:flutter/services.dart';

/// L1 被杀自恢复：服务 isolate 侧的原生通道（机制 A，Muse 2026-12-01）。
const _l1Channel = MethodChannel('peer_loc/native');

/// 调原生 ensureResumedFromPersisted；失败静默（恢复失败不许拖垮消息链）。
Future<void> _tryResumeLocation() async {
  debugPrintSynchronously('[LocationRecovery] dart ensureResumed=invoke');
  try {
    final resumed = await _l1Channel.invokeMethod<bool>('ensureResumed');
    debugPrintSynchronously('[LocationRecovery] dart ensureResumed=result:$resumed');
  } catch (error) {
    debugPrintSynchronously(
      '[LocationRecovery] dart ensureResumed=error:${error.runtimeType}',
    );
  }
}

/// 退避参数：首次 3s、逐次翻倍、上限封顶 30s；探测周期 10s；死链阈值 25s
const Duration kReconnectBase = Duration(seconds: 3);
const Duration kReconnectCap = Duration(seconds: 30);
const Duration kProbeInterval = Duration(seconds: 10);
const Duration kProbeBackoffCap = Duration(seconds: 60);
const Duration kStaleStreamThreshold = Duration(seconds: 25);
const Duration kForegroundStale = Duration(seconds: 90);

class _PendingLatencyMeta {
  const _PendingLatencyMeta({
    required this.itemId,
    required this.serverCreatedMs,
    required this.sseRecvMs,
    required this.pullDoneMs,
    required this.route,
    required this.screenInteractive,
    required this.serverEmitMs,
  });

  final String itemId;
  final int serverCreatedMs;
  final int sseRecvMs;
  final int pullDoneMs;
  final String route;
  final String screenInteractive;
  final int serverEmitMs;
}

@pragma('vm:entry-point')
void startNotifyTask() {
  FlutterForegroundTask.setTaskHandler(NotifyTaskHandler());
}

class NotifyTaskHandler extends TaskHandler {
  NotifyTaskHandler();

  // ── 会话配置（onStart/onReceiveData 刷新）─────────────────────────────
  String _base = '';
  String _token = '';
  String _myId = '';
  String _partnerName = '对方';

  // ── 运行态 ──────────────────────────────────────────────────────────
  NotifiedStore? _store;
  Dio? _dio;
  StreamSubscription<String>? _sseSub;
  bool _waitingForSession = false;
  int _sessionChecksLeft = 0;
  String? _rejected;
  int _generation = 0;

  // 连接探测或换线不等于换账号。仅在服务或凭据更替时作废在途通知。
  int _deliveryEpoch = 0;
  final _presenting = <String>{};

  bool _active(int epoch) =>
      epoch == _deliveryEpoch && _running && !_destroyed && !_waitingForSession;

  void _invalidateDelivery() {
    _deliveryEpoch++;
    _presenting.clear();
    _pendingFallbackMeta.clear();
    _lastUnread = -1;
  }

  @visibleForTesting
  Future<NotifySession?> Function()? readSessionOverride;
  CancelToken? _sseCancel;
  Timer? _backoffTimer;
  Timer? _probeTimer;
  int _attempt = 0;
  int _probeConsecutiveFails = 0;
  DateTime? _nextProbeAt;
  bool _running = false;
  bool _destroyed = false;
  bool _connecting = false;
  bool _foreground = false; // 未知/过期按后台（宁可弹）
  DateTime _foregroundAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastUnread = -1; // 首轮只建基线（对齐服务端 ready 语义）
  DateTime _lastEventAt = DateTime.now();
  final Map<String, _PendingLatencyMeta> _pendingFallbackMeta = {};

  // ── 测试注入点（仅单测使用，生产为空）──────────────────────────────
  @visibleForTesting
  DateTime Function()? nowOverride;
  @visibleForTesting
  Future<int> Function()? statusProbeOverride;
  @visibleForTesting
  Future<Stream<List<int>>?> Function(CancelToken cancelToken)?
      connectStreamOverride;
  @visibleForTesting
  Future<bool> Function(NotifyItem item)? showItemOverride;
  @visibleForTesting
  Future<List<Map<String, dynamic>>?> Function()? fetchChatOverride;
  @visibleForTesting
  Future<List<Map<String, dynamic>>?> Function()? fetchNoticesOverride;
  @visibleForTesting
  void Function(Map<String, dynamic> msg)? sendToMainOverride;
  @visibleForTesting
  bool get isConnecting => _connecting;
  @visibleForTesting
  int get attemptCount => _attempt;
  @visibleForTesting
  int get probeFailCount => _probeConsecutiveFails;
  @visibleForTesting
  bool get hasProbeTimer => _probeTimer?.isActive == true;
  @visibleForTesting
  bool get hasActiveStream => _sseSub != null;

  void _resetProbeBackoff() {
    _probeConsecutiveFails = 0;
    _nextProbeAt = null;
  }

  void _recordProbeFailure() {
    _probeConsecutiveFails += 1;
    final step = (_probeConsecutiveFails - 1).clamp(0, 3);
    final delayMs = (kProbeInterval.inMilliseconds * (1 << step))
        .clamp(kProbeInterval.inMilliseconds, kProbeBackoffCap.inMilliseconds);
    _nextProbeAt = _now().add(Duration(milliseconds: delayMs));
  }

  void _ensureProbeTimer() {
    if (_destroyed || !_running || _probeTimer?.isActive == true) return;
    _probeTimer = Timer.periodic(kProbeInterval, (_) => _probe());
  }

  DateTime _now() => (nowOverride ?? DateTime.now)();

  /// 初始化纯内存/依赖状态（便于单测在不启动平台 FGS 下驱动状态机）
  @visibleForTesting
  void configureForTest({
    required String base,
    required String token,
    required String myId,
    String partnerName = '对方',
    required NotifiedStore store,
    DateTime? lastEventAt,
    int lastUnread = -1,
    bool foreground = false,
  }) {
    _base = base;
    _token = token;
    _myId = myId;
    _partnerName = partnerName;
    _store = store;
    _running = true;
    _destroyed = false;
    _foreground = foreground;
    _foregroundAt = _now();
    _lastUnread = lastUnread;
    if (lastEventAt != null) _lastEventAt = lastEventAt;
  }

  /// 插件要求实现：eventAction=nothing() 时不会被调度（每事件都由信号驱动）
  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    _shutdown();
    final generation = ++_generation;
    debugPrintSynchronously('[LocationRecovery] dart onStart');
    _probeTimer?.cancel();
    _running = true;
    _destroyed = false;
    await NotifySessionStore.removeLegacy();
    if (_destroyed || generation != _generation) return;
    final store = await NotifiedStore.loadDefault();
    if (_destroyed || generation != _generation) return;
    _store = store;
    try {
      await ensureInitialized();
    } catch (_) {}
    final session = await NotifySessionStore.instance.read();
    if (_destroyed || generation != _generation) return;
    final hasSession = session != null;
    debugPrintSynchronously('[LocationRecovery] dart sessionReady=$hasSession');
    if (session == null) {
      _shutdown();
      _log('无会话配置，服务自停');
      try {
        await FlutterForegroundTask.stopService();
      } catch (_) {}
      return;
    }
    _applySession(session);
    _probeTimer = Timer.periodic(kProbeInterval, (_) => _probe());
    _connect();
    // 机制 A：消息链启动后、每次 onStart 都跑一次定位恢复（FGS 被杀复活时拉一把）。
    unawaited(_tryResumeLocation());
  }

  @override
  void onReceiveData(Object data) {
    if (data is! Map) return;
    final msg = Map<String, dynamic>.from(data);
    switch (msg['type']) {
      case 'foreground':
        _foreground = msg['value'] == true;
        _foregroundAt = _now();
        if (_foreground) {
          _resetProbeBackoff();
          if (_waitingForSession) unawaited(_refreshSession());
        }
      case 'route':
        final newBase = (msg['base'] ?? '').toString();
        if (_token.isNotEmpty && !_waitingForSession && AppConfig.effectiveRoutes.contains(newBase) &&
            newBase != _base) {
          _log('线路切换 → $newBase');
          _base = newBase;
          _resetProbeBackoff();
          _dio?.close(force: true);
          _dio = null;
          _reconnectNow();
        }
      case 'session':
        // 信号不携带凭据，始终复核安全存储。
        unawaited(_refreshSession());
      case 'sessionCleared':
        _shutdown();
      case 'partner':
        final name = (msg['name'] ?? '').toString();
        if (name.isNotEmpty) _partnerName = name;
      case 'statusQuery':
        _setStatus(_lastDecision);
      case 'notify_ack':
        final keys =
            ((msg['keys'] ?? const []) as List).map((e) => e.toString());
        unawaited(_handleNotifyAck(keys, _now().millisecondsSinceEpoch));
    }
  }

  void _applySession(NotifySession session) {
    _base = session.base;
    _token = session.token;
    _myId = session.myId;
    _partnerName = session.partner;
    _rejected = null;
    _waitingForSession = false;
    _sessionChecksLeft = 0;
  }

  Future<void> _refreshSession() async {
    if (!_running || _destroyed || _myId.isEmpty) return;
    final generation = ++_generation;
    final session = await (readSessionOverride ?? NotifySessionStore.instance.read)();
    if (!_running || _destroyed || generation != _generation || session == null ||
        session.myId != _myId || NotifySessionStore.fingerprint(session.token) == _rejected ||
        session.token == _token) {
      return;
    }
    _invalidateDelivery();
    _applySession(session);
    _resetProbeBackoff();
    _ensureProbeTimer();
    _dio?.close(force: true);
    _dio = null;
    _reconnectNow();
  }

  void _unauthorized() {
    if (_waitingForSession || _destroyed) return;
    ++_generation;
    _invalidateDelivery();
    _waitingForSession = true;
    _sessionChecksLeft = 3;
    _rejected = NotifySessionStore.fingerprint(_token);
    _token = '';
    _forceTearDownConnection();
    _dio?.close(force: true);
    _dio = null;
    _setStatus('SSE 401，等待会话刷新', error: '会话失效，等待重新登录');
    _log('SSE 401，等待会话刷新');
  }

  Future<void> _handleNotifyAck(Iterable<String> keys, int showMs) async {
    final epoch = _deliveryEpoch;
    final store = _store;
    if (store == null || !_active(epoch)) return;
    for (final k in keys) {
      if (!_active(epoch)) return;
      final meta = _pendingFallbackMeta.remove(k);
      if (meta != null) {
        store.addAll([k]);
        await appendNotifyLatencyEntry(NotifyLatencyEntry(
          itemId: meta.itemId,
          serverCreatedMs: meta.serverCreatedMs,
          sseRecvMs: meta.sseRecvMs,
          pullDoneMs: meta.pullDoneMs,
          showMs: showMs,
          route: meta.route,
          screenInteractive: meta.screenInteractive,
          serverEmitMs: meta.serverEmitMs,
        ));
      }
    }
    if (store.dirty) await store.save();
  }

  // ── 诊断状态（裁定⑥）：紧凑快照，变化时 + statusQuery 时推主 isolate ──
  String _lastDecision = '尚无判定';
  String _lastError = '';

  void _setStatus(String decision, {String? error}) {
    _lastDecision = decision;
    if (error != null) _lastError = error;
    _sendToMain({
      'type': 'status',
      'running': _running,
      'connected': _sseSub != null,
      'lastEventAt': _lastEventAt.millisecondsSinceEpoch,
      'decision': _lastDecision,
      'error': _lastError,
    });
  }

  void _sendToMain(Map<String, dynamic> msg) {
    final custom = sendToMainOverride;
    if (custom != null) {
      custom(msg);
      return;
    }
    try {
      FlutterForegroundTask.sendDataToMain(msg);
    } catch (_) {}
  }

  // ── SSE 连接 ─────────────────────────────────────────────────────────
  Dio _dioFor() {
    if (_dio != null) return _dio!;
    final d = Dio(BaseOptions(
      baseUrl: _base,
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 30),
      followRedirects: false,
      validateStatus: (s) => s != null && s < 500,
      headers: {'Cookie': '${AppConfig.sessionCookieName}=$_token'},
    ));
    final adapter = IOHttpClientAdapter();
    adapter.createHttpClient = () {
      final h = HttpClient();
      h.findProxy = (uri) => 'DIRECT';
      return h;
    };
    d.httpClientAdapter = adapter;
    _dio = d;
    return d;
  }

  Future<void> _connect() async {
    if (_destroyed || !_running) return;
    if (_waitingForSession || _connecting || _backoffTimer != null) return;
    _connecting = true;
    _lastEventAt = _now();
    final token = CancelToken();
    _sseCancel = token;
    try {
      Stream<List<int>>? stream;
      if (connectStreamOverride != null) {
        stream = await connectStreamOverride!(token);
      } else {
        final rsp = await _dioFor().get<ResponseBody>(
          '/api/events',
          cancelToken: token,
          options: Options(
            responseType: ResponseType.stream,
            receiveTimeout: Duration.zero,
            headers: {'Cookie': '${AppConfig.sessionCookieName}=$_token'},
          ),
        );
        if (token.isCancelled || _destroyed || !_running) return;
        if (rsp.statusCode == 401) {
          _unauthorized();
          return;
        }
        if ((rsp.statusCode ?? 0) >= 300) {
          _setStatus('SSE HTTP ${rsp.statusCode}',
              error: 'SSE HTTP ${rsp.statusCode}');
          _log('SSE HTTP ${rsp.statusCode}');
          _scheduleRetry();
          return;
        }
        stream = rsp.data?.stream;
      }
      if (_destroyed || !_running || token.isCancelled || stream == null) {
        return;
      }
      _lastEventAt = _now();
      _log('SSE 已连接');
      unawaited(_sseSub?.cancel());
      _carry = '';
      _sseSub = const Utf8Decoder(allowMalformed: true).bind(stream).listen(
        (chunk) {
          if (identical(_sseCancel, token) && !token.isCancelled) _onChunk(chunk);
        },
        onDone: () {
          if (identical(_sseCancel, token) && !token.isCancelled) {
            _log('SSE 流结束');
            _scheduleRetry();
          }
        },
        onError: (Object e) {
          if (identical(_sseCancel, token) && !token.isCancelled) {
            _log('SSE 错误 ${e.runtimeType}');
            _scheduleRetry();
          }
        },
      );
      _setStatus('SSE 已连接');
      unawaited(_reconcileAfterConnect());
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel || token.isCancelled) {
        return;
      }
      if (e.response?.statusCode == 401) {
        _unauthorized();
        return;
      }
      _setStatus('SSE 连接失败', error: e.runtimeType.toString());
      _scheduleRetry();
    } catch (e) {
      if (token.isCancelled) return;
      _log('SSE 连接异常 ${e.runtimeType}');
      _scheduleRetry();
    } finally {
      if (identical(_sseCancel, token)) {
        _connecting = false;
      }
    }
  }

  @visibleForTesting
  Future<void> connectForTest() => _connect();

  String _carry = '';

  void _onChunk(String chunk) {
    if (_destroyed || !_running) {
      _sseSub?.cancel();
      return;
    }
    _lastEventAt = _now();
    _resetProbeBackoff();
    _carry += chunk;
    final parts = _carry.split('\n');
    _carry = parts.removeLast();
    if (_carry.length > 256 * 1024) {
      _scheduleRetry();
      return;
    }
    for (final raw in parts) {
      final line = raw.trim();
      if (line.startsWith(': heartbeat') || line.startsWith('data:')) {
        _attempt = 0;
      }
      if (line.isEmpty || line.startsWith(':') || line.startsWith('retry:')) {
        continue; // padding/ready/heartbeat 注释帧 + retry 行
      }
      if (line.startsWith('data:')) {
        unawaited(_handleData(line.substring(5).trim()));
      }
    }
  }

  /// 收到 data 帧：解析 {refresh, unread, chat, other, rev, ts}
  Future<void> _handleData(String body) async {
    final epoch = _deliveryEpoch;
    if (!_active(epoch)) return;
    Map<String, dynamic> j;
    try {
      j = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final sseRecvMs = _now().millisecondsSinceEpoch;
    final serverEmitMs = (j['ts'] as num?)?.toInt() ?? 0;

    // 信号①：chat 变化 → 补拉增量 → 判定
    if (j['chat'] == true) {
      await _handleChatSignal(
          sseRecvMs: sseRecvMs, serverEmitMs: serverEmitMs);
    }
    if (!_active(epoch)) return;
    // 信号②：unread 变化（含「读1来1」持平兜底：other/peer=true 或 unread != _lastUnread）
    final unread = (j['unread'] as num?)?.toInt();
    final unreadChanged =
        unread != null && _lastUnread >= 0 && unread != _lastUnread;
    final extraChanged = j['other'] == true || j['peer'] == true;
    if (unreadChanged || extraChanged) {
      await _handleUnreadSignal(
          sseRecvMs: sseRecvMs, serverEmitMs: serverEmitMs);
    }
    if (_active(epoch) && unread != null) _lastUnread = unread;
  }

  @visibleForTesting
  Future<void> handleDataForTest(String body) => _handleData(body);

  /// 重连/启动后主动对账：走与信号相同补拉路径，NotifiedStore 去重防重弹。
  Future<void> _reconcileAfterConnect() async {
    final epoch = _deliveryEpoch;
    final tsMs = _now().millisecondsSinceEpoch;
    await _handleChatSignal(reason: '重连对账', sseRecvMs: tsMs, serverEmitMs: 0);
    if (!_active(epoch)) return;
    await _handleUnreadSignal(reason: '重连对账', sseRecvMs: tsMs, serverEmitMs: 0);
  }

  Future<void> _handleChatSignal({
    String reason = 'chat 信号',
    int sseRecvMs = 0,
    int serverEmitMs = 0,
  }) async {
    final epoch = _deliveryEpoch;
    if (!_active(epoch)) return;
    try {
      List<dynamic>? rawList;
      if (fetchChatOverride != null) {
        rawList = await fetchChatOverride!();
      } else {
        final client = _dioFor();
        final r = await client.get('/api/records', queryParameters: {
          'kind': 'chat',
          'limit': 200,
        });
        if (_destroyed || !identical(client, _dio)) return;
        if (r.statusCode == 401) {
          _unauthorized();
          return;
        }
        if (r.statusCode != null && r.statusCode! >= 400) {
          _setStatus('补拉失败 HTTP ${r.statusCode}',
              error: '补拉 /api/records HTTP ${r.statusCode}');
          _log('补拉失败 HTTP ${r.statusCode}');
          return;
        }
        rawList = (r.data ?? const []) as List;
      }
      if (!_active(epoch) || rawList == null) return;
      final pullDoneMs = _now().millisecondsSinceEpoch;

      final records = <ChatRecord>[];
      final createdMsByKey = <String, int>{};
      for (final e in rawList) {
        if (e is Map) {
          final rec = ChatRecord.fromJson(e.cast<String, dynamic>());
          records.add(rec);
          final cMs = (rec.created * 1000).round();
          createdMsByKey['chat:${rec.id}'] = cMs;
          createdMsByKey['chat:merge:${rec.id}'] = cMs;
        }
      }
      final decision = decideChatNotifications(
        fresh: records,
        myId: _myId,
        partnerName: _partnerName,
        foreground: _isForeground(),
        isNotified: _store!.contains,
      );
      await _dispatchDecision(
        decision: decision,
        createdMsByKey: createdMsByKey,
        sseRecvMs: sseRecvMs > 0 ? sseRecvMs : pullDoneMs,
        pullDoneMs: pullDoneMs,
        serverEmitMs: serverEmitMs,
        reasonLabel: '$reason（${records.length} 条）',
      );
    } catch (e) {
      if (!_active(epoch)) return;
      _setStatus('补拉异常', error: e.runtimeType.toString());
      _log('聊天补拉失败 ${e.runtimeType}');
    }
  }

  Future<void> _handleUnreadSignal({
    String reason = 'unread 信号',
    int sseRecvMs = 0,
    int serverEmitMs = 0,
  }) async {
    final epoch = _deliveryEpoch;
    if (!_active(epoch)) return;
    try {
      List<dynamic>? rawList;
      if (fetchNoticesOverride != null) {
        rawList = await fetchNoticesOverride!();
      } else {
        final client = _dioFor();
        final r = await client.get('/api/notices');
        if (_destroyed || !identical(client, _dio)) return;
        if (r.statusCode == 401) {
          _unauthorized();
          return;
        }
        if (r.statusCode != null && r.statusCode! >= 400) {
          _setStatus('通知拉取失败 HTTP ${r.statusCode}',
              error: '拉取 /api/notices HTTP ${r.statusCode}');
          _log('通知拉取失败 HTTP ${r.statusCode}');
          return;
        }
        rawList = (r.data ?? const []) as List;
      }
      if (!_active(epoch) || rawList == null) return;
      final pullDoneMs = _now().millisecondsSinceEpoch;

      final notices = <NoticeItem>[];
      final createdMsByKey = <String, int>{};
      for (final e in rawList) {
        if (e is Map) {
          final n = NoticeItem.fromJson(e.cast<String, dynamic>());
          notices.add(n);
          createdMsByKey['notice:${n.id}'] = (n.created * 1000).round();
        }
      }
      final decision = decideNoticeNotifications(
        notices: notices,
        foreground: _isForeground(),
        isNotified: _store!.contains,
      );
      await _dispatchDecision(
        decision: decision,
        createdMsByKey: createdMsByKey,
        sseRecvMs: sseRecvMs > 0 ? sseRecvMs : pullDoneMs,
        pullDoneMs: pullDoneMs,
        serverEmitMs: serverEmitMs,
        reasonLabel: reason,
      );
    } catch (e) {
      if (!_active(epoch)) return;
      _setStatus('通知拉取异常', error: e.runtimeType.toString());
      _log('通知拉取失败 ${e.runtimeType}');
    }
  }

  String _latencyItemId(NotifyItem item) {
    if (item.recordId.isNotEmpty) return item.recordId;
    final idx = item.key.lastIndexOf(':');
    return idx >= 0 ? item.key.substring(idx + 1) : item.key;
  }

  Future<void> _dispatchDecision({
    required NotifyDecision decision,
    required Map<String, int> createdMsByKey,
    required int sseRecvMs,
    required int pullDoneMs,
    required int serverEmitMs,
    required String reasonLabel,
  }) async {
    final epoch = _deliveryEpoch;
    final popupKeys = {for (final i in decision.items) i.key};
    final nonPopupSeen =
        decision.seenDelta.where((k) => !popupKeys.contains(k)).toSet();
    _store!.addAll(nonPopupSeen);

    if (decision.items.isEmpty) {
      if (_store!.dirty) await _store!.save();
      if (_active(epoch)) _setStatus('$reasonLabel：无待弹');
      return;
    }

    final reserved = popupKeys.where(_presenting.add).toSet();
    if (reserved.isEmpty) return;
    try {
      await _present(decision, reserved, epoch, createdMsByKey,
          sseRecvMs, pullDoneMs, serverEmitMs);
    } finally {
      if (epoch == _deliveryEpoch) _presenting.removeAll(reserved);
    }
  }

  Future<void> _present(
    NotifyDecision decision,
    Set<String> reserved,
    int epoch,
    Map<String, int> createdMsByKey,
    int sseRecvMs,
    int pullDoneMs,
    int serverEmitMs,
  ) async {
    final screenInteractive = await queryScreenInteractive();
    final fallbackItems = <NotifyItem>[];
    final shownChatIds = <int>[];
    var directShown = 0;

    for (final item in decision.items) {
      if (!_active(epoch)) return;
      if (!reserved.contains(item.key) || _store!.contains(item.key)) continue;
      final showFn = showItemOverride ?? showNotifyItem;
      final shown = await showFn(item);
      if (!_active(epoch)) return;
      if (shown) {
        directShown += 1;
        _store!.addAll([item.key]);
        if (item.channelId == kChannelMessages) {
          shownChatIds.add(item.androidId);
        }
        final showMs = _now().millisecondsSinceEpoch;
        await appendNotifyLatencyEntry(NotifyLatencyEntry(
          itemId: _latencyItemId(item),
          serverCreatedMs: createdMsByKey[item.key] ?? 0,
          sseRecvMs: sseRecvMs,
          pullDoneMs: pullDoneMs,
          showMs: showMs,
          route: item.route.isNotEmpty
              ? item.route
              : (item.event.isNotEmpty ? item.event : '-'),
          screenInteractive: screenInteractive,
          serverEmitMs: serverEmitMs,
        ));
      } else {
        _pendingFallbackMeta[item.key] = _PendingLatencyMeta(
          itemId: _latencyItemId(item),
          serverCreatedMs: createdMsByKey[item.key] ?? 0,
          sseRecvMs: sseRecvMs,
          pullDoneMs: pullDoneMs,
          route: item.route.isNotEmpty
              ? item.route
              : (item.event.isNotEmpty ? item.event : '-'),
          screenInteractive: screenInteractive,
          serverEmitMs: serverEmitMs,
        );
        fallbackItems.add(item);
      }
    }

    if (!_active(epoch)) return;
    if (shownChatIds.isNotEmpty) {
      _sendToMain({'type': 'chat_shown', 'ids': shownChatIds});
    }
    if (_store!.dirty) await _store!.save();
    if (!_active(epoch)) return;
    if (fallbackItems.isNotEmpty) {
      _sendItems(fallbackItems);
    }
    if (directShown > 0) {
      _setStatus('已直弹 $directShown 条通知');
    } else {
      _setStatus('待主界面确认 ${fallbackItems.length} 条通知');
    }
  }

  /// 前后台判定：上报过期（>kForegroundStale 未刷新）按后台——宁可弹
  bool _isForeground() {
    if (!_foreground) return false;
    return _now().difference(_foregroundAt) <= kForegroundStale;
  }

  void _sendItems(List<NotifyItem> items) {
    _sendToMain({
      'type': 'notify',
      'items': items.map((e) => e.toJson()).toList(),
    });
  }

  void _log(String text) {
    _sendToMain({'type': 'log', 'text': text});
  }

  // ── 退避 + 探测（死链自愈上限 <=35s）──────────────────────────────────
  void _scheduleRetry() {
    if (_destroyed || !_running || _waitingForSession || _backoffTimer != null) return;
    // 旧连接出错时一并释放订阅并解除建连锁，否则下一次定时重试会直接返回。
    final token = _sseCancel;
    _sseCancel = null;
    _connecting = false;
    _carry = '';
    token?.cancel('retry');
    unawaited(_sseSub?.cancel());
    _sseSub = null;
    _attempt += 1;
    final waitMs =
        (kReconnectBase.inMilliseconds * (1 << (_attempt - 1).clamp(0, 4)))
            .clamp(kReconnectBase.inMilliseconds, kReconnectCap.inMilliseconds);
    _log('重连 #$_attempt in ${waitMs}ms');
    _backoffTimer = Timer(Duration(milliseconds: waitMs), () {
      _backoffTimer = null;
      _connect();
    });
  }

  /// 网络恢复 / 死链强切：10s 周期探测 /api/status。
  /// 距上次事件 >=25s 且探针 200 时，**无论 _sseSub 是否为空**，强掐旧流/在途请求并立即重连。
  Future<void>? _activeProbe;

  Future<void> _probe() {
    late final Future<void> current;
    current = _activeProbe ??= _probeOnce().whenComplete(() {
      if (identical(current, _activeProbe)) _activeProbe = null;
    });
    return current;
  }

  Future<void> _probeOnce() async {
    if (_destroyed || !_running) return;
    if (_waitingForSession) {
      // 主引擎刷新信号可能早于 401 到达。只查本地安全正本，不用旧凭据联网。
      if (_sessionChecksLeft > 0) {
        _sessionChecksLeft--;
        await _refreshSession();
      } else {
        // 401 复核次数耗尽后暂停后台 10s 轮询，待主 isolate 发来 session/foreground 再恢复。
        _probeTimer?.cancel();
        _probeTimer = null;
      }
      return;
    }
    final nextAllowed = _nextProbeAt;
    if (nextAllowed != null && _now().isBefore(nextAllowed)) {
      return;
    }
    final observed = _sseCancel;
    final generation = _generation;
    final stale = _now().difference(_lastEventAt) >= kStaleStreamThreshold;
    if ((_sseSub != null || _connecting) && !stale) {
      return;
    }
    try {
      final int code;
      if (statusProbeOverride != null) {
        code = await statusProbeOverride!();
      } else {
        final r = await _dioFor()
            .get('/api/status')
            .timeout(const Duration(seconds: 5));
        code = r.statusCode ?? 0;
      }
      if (_destroyed || !_running) return;
      // 探测等候期间可能已切线或收到新心跳，不要掐断已经恢复的流。
      if (_waitingForSession || generation != _generation ||
          !identical(observed, _sseCancel)) {
        return;
      }
      if (_sseSub != null && _now().difference(_lastEventAt) < kStaleStreamThreshold) return;
      if (code == 200) {
        _resetProbeBackoff();
        if (_backoffTimer != null || _sseSub == null || stale) {
          _log(stale ? 'SSE 假死 >=25s 且探针通，强掐重连' : '探针成功，立即重连');
          _forceTearDownConnection();
          // 探测只负责发起重连。等待无限流的响应头会让后续探测一直复用
          // 同一个未完成的 Future，卡住的建连便无法再次被 25 秒看门狗取消。
          unawaited(_connect());
        }
      } else {
        _recordProbeFailure();
      }
    } catch (_) {
      // 探测失败：按指数退避跳过后续高频轮询，降低断网后台耗电。
      _recordProbeFailure();
    }
  }

  @visibleForTesting
  Future<void> probeForTest() => _probe();

  void _forceTearDownConnection() {
    ++_generation;
    _carry = '';
    final prevCancel = _sseCancel;
    _sseCancel = null;
    prevCancel?.cancel('reconnect');
    unawaited(_sseSub?.cancel());
    _sseSub = null;
    _backoffTimer?.cancel();
    _backoffTimer = null;
    _attempt = 0;
    _connecting = false;
  }

  void _reconnectNow() {
    _waitingForSession = false;
    _forceTearDownConnection();
    if (_running && !_destroyed) unawaited(_connect());
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    _shutdown();
  }

  void _shutdown() {
    _invalidateDelivery();
    _activeProbe = null;
    _waitingForSession = false;
    _sessionChecksLeft = 0;
    _foreground = false;
    ++_generation;
    _token = '';
    _base = '';
    _myId = '';
    _partnerName = '对方';
    _rejected = null;
    _carry = '';
    _destroyed = true;
    _running = false;
    _forceTearDownConnection();
    _resetProbeBackoff();
    _probeTimer?.cancel();
    _probeTimer = null;
    _dio?.close(force: true);
    _dio = null;
  }

  @override
  void onNotificationButtonPressed(String id) {}

  @override
  void onNotificationPressed() {}

  @override
  void onNotificationDismissed() {}
}
