/// 聊天状态层：未读角标 / 页面在栈标志 / 消息列表控制器（发送状态机 + 对账）。
///
/// · chatUnreadProvider：GET /api/me 的 chat_unread（字段名已在 app/main.py 实读
///   确认），auth bootstrap 播种、进聊天页清零、聊天页外 SSE chat 事件经 me 重拉更新。
///   挂独立 Notifier 而不是塞进认证状态：角标变化不必打断 authed 态、不必整页刷新。
/// · chatControllerProvider：列表行（已确认记录 + 本地待发），实现 chat-plan Step 3/5
///   发送状态机（纯文本 + 媒体两段式 + 贴纸）与 Step 4 SSE 对账。
library;

import 'dart:io';
import '../api/route_health.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
// 3.x：StateProvider 移到 legacy 入口（官方保留兼容，行为不变）
import 'package:flutter_riverpod/legacy.dart';

import '../api/api_client.dart';
import 'chat_db.dart';
import 'chat_media.dart';
import 'chat_models.dart';
import 'chat_repository.dart';

// ── 未读角标与页面在栈标志 ────────────────────────────────────────────

class ChatUnreadNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void set(int value) {
    if (state != value) state = value;
  }

  void clear() {
    if (state != 0) state = 0;
  }
}

final chatUnreadProvider =
    NotifierProvider<ChatUnreadNotifier, int>(ChatUnreadNotifier.new);

/// 聊天页是否在路由栈上（messages_page initState/dispose 维护）：
/// SSE chat 事件只在页面未打开时才触发 me 重拉刷新角标。
final chatPageActiveProvider = StateProvider<bool>((_) => false);

/// 聊天页本地 UI 时钟：背景/皮肤保存后 bump 一次——me 挂在 AuthNotifier 实例
/// 字段上（watch 不触发重建），聊天页 watch 这个时钟读最新 space 的 chat_bg*/chat_bubble*
final chatUiTickProvider = StateProvider<int>((_) => 0);

// ── 持久化抽象（默认 drift 实现；单测换内存实现模拟杀进程）──────────

abstract class ChatPersistence {
  /// 覆盖写入记录（最近窗口缓存，自动裁剪）
  Future<void> saveRecords(List<ChatRecord> records);

  /// 读缓存（created 降序返回）
  Future<List<ChatRecord>> loadRecords();

  Future<void> upsertPending(ChatPending p);
  Future<void> deletePending(String clientId);
  Future<List<ChatPending>> loadPending();

  /// 我的表情包（对齐 Web localStorage['stickers:<uid>']）
  Future<void> saveMySticker(String userId, String mid, String name);
  Future<void> deleteMySticker(String userId, String mid);
  Future<List<(String, String)>> loadMyStickers(String userId);
}

/// 默认实现：drift（chat_messages + chat_pending + my_stickers 三张表）
class DriftChatPersistence implements ChatPersistence {
  DriftChatPersistence(this._db);
  final ChatDatabase _db;

  @override
  Future<void> saveRecords(List<ChatRecord> records) =>
      _db.saveRecords(records);

  @override
  Future<List<ChatRecord>> loadRecords() => _db.loadRecords();

  @override
  Future<void> upsertPending(ChatPending p) => _db.savePending(p);

  @override
  Future<void> deletePending(String clientId) => _db.deletePending(clientId);

  @override
  Future<List<ChatPending>> loadPending() => _db.loadPending();

  @override
  Future<void> saveMySticker(String userId, String mid, String name) =>
      _db.saveMySticker(userId, mid, name);

  @override
  Future<void> deleteMySticker(String userId, String mid) =>
      _db.deleteMySticker(userId, mid);

  @override
  Future<List<(String, String)>> loadMyStickers(String userId) =>
      _db.loadMyStickers(userId);
}

final chatPersistenceProvider = FutureProvider<ChatPersistence>((ref) async {
  final db = await ref.watch(chatDbProvider.future);
  return DriftChatPersistence(db);
});

// ── 我的表情包（贴纸坞「我的」tab）────────────────────────────────────

class StickerItem {
  const StickerItem({required this.mid, this.name = ''});
  final String mid;
  final String name;
}

class MyStickerListNotifier extends Notifier<List<StickerItem>> {
  String? _userId;
  bool _loaded = false;

  int _epoch = 0;

  @override
  List<StickerItem> build() {
    ref.watch(sessionScopeProvider);
    ++_epoch;
    _userId = null;
    _loaded = false;
    return const [];
  }

  /// 进入聊天页 / 换号时加载（幂等）
  Future<void> ensureLoaded(String userId) async {
    if (_loaded && _userId == userId) return;
    final epoch = ++_epoch;
    if (_userId != userId) state = const [];
    _userId = userId;
    _loaded = true;
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      final list = await store.loadMyStickers(userId);
      if (!ref.mounted || epoch != _epoch) return;
      state = list.map((e) => StickerItem(mid: e.$1, name: e.$2)).toList();
    } catch (_) {
      if (epoch == _epoch) _loaded = false;
    }
  }

  /// 添加自定义表情（上传由页面完成后调这里；上限 100 由落盘层裁剪）
  Future<void> add(String userId, String mid, String name) async {
    final epoch = _epoch;
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      await store.saveMySticker(userId, mid, name);
      if (!ref.mounted || epoch != _epoch || (_userId != null && _userId != userId)) return;
      state = [StickerItem(mid: mid, name: name), ...state];
    } catch (_) {}
  }

  Future<void> remove(String userId, String mid) async {
    final epoch = _epoch;
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      await store.deleteMySticker(userId, mid);
      if (!ref.mounted || epoch != _epoch || (_userId != null && _userId != userId)) return;
      state = state.where((s) => s.mid != mid).toList();
    } catch (_) {}
  }
}

final myStickersProvider =
    NotifierProvider<MyStickerListNotifier, List<StickerItem>>(
        MyStickerListNotifier.new);

// ── 列表行模型 ──────────────────────────────────────────────────────

/// 列表行：已确认的服务端记录，或本地待发（上传中/发送中/未发出）
sealed class ChatRow {
  const ChatRow();
}

class ChatRecordRow extends ChatRow {
  const ChatRecordRow(this.record);
  final ChatRecord record;
}

class ChatPendingRow extends ChatRow {
  const ChatPendingRow({
    required this.clientId,
    required this.content,
    this.failed = false,
    this.mediaFiles = const [],
    this.phase = ChatPendingPhase.send,
    this.progress = 0,
    this.mediaIds = const [],
  });
  final String clientId;

  /// false=进行中（上传进度/三点跳动动效）；true=未发出（标红 + 点击重试）
  final bool failed;
  final String content;

  /// 非空 → 媒体发送（pending 里存本机文件，phase=upload 时重试重传）
  final List<ChatLocalFile> mediaFiles;
  final ChatPendingPhase phase;

  /// 已传完的媒体 id（phase=send；重试零重传直接发记录，低危备忘 E1）
  final List<String> mediaIds;

  /// 上传总进度 0..1（多文件聚合）
  final double progress;

  bool get isUploading =>
      !failed && phase == ChatPendingPhase.upload && mediaFiles.isNotEmpty;

  ChatPendingRow withFailed(bool failed) => ChatPendingRow(
        clientId: clientId,
        content: content,
        mediaFiles: mediaFiles,
        phase: phase,
        progress: progress,
        failed: failed,
        mediaIds: mediaIds,
      );

  ChatPendingRow withProgress(double progress) => ChatPendingRow(
        clientId: clientId,
        content: content,
        mediaFiles: mediaFiles,
        phase: phase,
        failed: failed,
        progress: progress,
        mediaIds: mediaIds,
      );

  ChatPendingRow withPhase(ChatPendingPhase phase) => ChatPendingRow(
        clientId: clientId,
        content: content,
        mediaFiles: mediaFiles,
        progress: progress,
        failed: failed,
        phase: phase,
        mediaIds: mediaIds,
      );

  ChatPendingRow withMediaIds(List<String> ids) => ChatPendingRow(
        clientId: clientId,
        content: content,
        mediaFiles: mediaFiles,
        progress: progress,
        failed: failed,
        phase: phase,
        mediaIds: ids,
      );
}

/// 列表整体状态（行按 created 升序；pending 恒在末尾=最新）
class ChatState {
  const ChatState({
    this.rows = const [],
    this.loadingOlder = false,
    this.hasMoreHistory = true,
    this.cacheLoaded = false,
  });
  final List<ChatRow> rows;
  final bool loadingOlder;
  final bool hasMoreHistory;
  final bool cacheLoaded;

  ChatState copyWith({
    List<ChatRow>? rows,
    bool? loadingOlder,
    bool? hasMoreHistory,
    bool? cacheLoaded,
  }) =>
      ChatState(
        rows: rows ?? this.rows,
        loadingOlder: loadingOlder ?? this.loadingOlder,
        hasMoreHistory: hasMoreHistory ?? this.hasMoreHistory,
        cacheLoaded: cacheLoaded ?? this.cacheLoaded,
      );
}

// ── 控制器（发送状态机 + 分页 + SSE 对账）────────────────────────────

/// 满页也要确认游标确实向前移动，防止重复返回同一页时无限预取。
bool hasOlderChatPage(List<ChatRecord> page, ChatRecord oldest) =>
    page.length >= chatPageSize &&
    page.any((record) =>
        record.created < oldest.created ||
        (record.created == oldest.created && record.id.compareTo(oldest.id) < 0));

class ChatController extends Notifier<ChatState> {
  bool _disposed = false;
  bool _reconciling = false;
  bool _loadingOlder = false;
  bool _cacheLoaded = false;
  String? _boundUserId; // 绑定当前用户：换账号登录后本地状态全部作废重置
  final _payloads=<String,Map<String,dynamic>>{};
  final _retryable=<String>{};
  bool _again=false;
  bool _syncFailed = false;
  bool _reading=false;
  bool _readAgain=false;
  DateTime? _olderFailed;
  final _sendingClientIds = <String>{};

  // 服务端以 (author, client_id) 幂等，不能用对方的记录确认本机待发。
  bool _mine(ChatRecord record) =>
      record.clientId.isNotEmpty && record.author.isNotEmpty && record.author == _boundUserId;

  bool _confirmed(String clientId) => state.rows.whereType<ChatRecordRow>().any(
      (row) => _mine(row.record) && row.record.clientId == clientId);

  int _epoch = 0;
  bool _active(int epoch) => !_disposed && epoch == _epoch;

  void _reset(String? user) {
    ++_epoch;
    _boundUserId = user;
    _cacheLoaded = false;
    _reconciling = false;
    _loadingOlder = false;
    _sendingClientIds.clear();
    _payloads.clear();
    _retryable.clear();
    _again=false;
    _reading=false;
    _readAgain=false;
    _olderFailed=null;
    _syncFailed = false;
  }

  @override
  ChatState build() {
    ref.watch(sessionScopeProvider);
    _disposed = false;
    _reset(null);
    ref.onDispose(() => _disposed = true);
    return const ChatState();
  }

  /// 进入聊天页初始化：换号重置 → pending 落盘恢复 + 缓存秒出 → 首屏网络对账。
  /// 可重复调用（每次进页都走 reconcile，缓存只在首次加载）。
  Future<void> bootstrap(String myId) async {
    if (_disposed) return;
    final owner = ref.read(chatCacheOwnerProvider);
    if (owner.isNotEmpty && owner != myId) return;
    if (_boundUserId != myId) {
      _reset(myId);
      if (!_disposed) state = const ChatState();
    }
    final epoch = _epoch;
    ref.read(myStickersProvider.notifier).ensureLoaded(myId);
    if (!_cacheLoaded) {
      _cacheLoaded = true;
      try {
        final store = await ref.read(chatPersistenceProvider.future);
        if (!_active(epoch)) return;
        final pending = await store.loadPending();
        final cached = (await store.loadRecords()).reversed.toList();
        if (!_active(epoch)) return;
        // 先与服务端对账，只自动重试被中断或因网络暂时失败的消息。
        for(final p in pending){
          if(p.payload!=null)_payloads[p.clientId]=p.payload!;
          if(p.retryable || !p.failed)_retryable.add(p.clientId);
        }
        final restored = pending
            .map((p) => ChatPendingRow(
                  clientId: p.clientId,
                  content: p.content,
                  mediaFiles: p.mediaFiles,
                  phase: p.phase,
                  failed: true,
                  mediaIds: p.mediaIds,
                ))
            .toList();
        // 读库期间实时消息和新发送可能已经到达，内存中的同一行优先。
        final live = state.rows.whereType<ChatRecordRow>().map((r) => r.record);
        final merged = mergeChats(cached, live.toList()).merged;
        final confirmed = merged.where(_mine).map((r) => r.clientId).toSet();
        final stale = pending.map((p) => p.clientId).where(confirmed.contains).toSet();
        for (final id in stale) {
          _payloads.remove(id);
          _retryable.remove(id);
        }
        final unsent = {
          for (final row in [...restored, ...state.rows.whereType<ChatPendingRow>()])
            if (!confirmed.contains(row.clientId)) row.clientId: row,
        };
        state = state.copyWith(
          rows: [...merged.map(ChatRecordRow.new), ...unsent.values],
          cacheLoaded: true,
        );
        // 上次可能在写入记录后、删除待发前退出。即使已超出最新页也要清理。
        for (final id in stale) {
          if (!_active(epoch)) return;
          await store.deletePending(id);
        }
      } catch (_) {
        // 缓存读失败不阻塞聊天页：直接走网络对账
      }
    }
    if (_active(epoch)) await reconcile();
  }

  /// 对账重拉（进页 / SSE chat 事件 / 回前台）：GET 首屏 200 与本地按 id 合并。
  /// 合并语义：新消息插入、已有 id 原地更新（recall/pinned/body 变化）、
  /// pending 中 client_id 与服务端记录相同的删 pending（幂等收尾）。
  Future<void> reconcile() async {
    if (_disposed) return;
    if(_reconciling){_again=true;return;}
    final epoch = _epoch;
    _reconciling = true;
    _syncFailed = true;
    try {
      final dio = await ref.read(dioProvider.future);
      if (!_active(epoch)) return;
      final fresh = await fetchLatestChats(dio);
      if (!_active(epoch)) return;
      _syncFailed = false;
      final pendingBefore = state.rows
          .whereType<ChatPendingRow>()
          .map((p) => p.clientId)
          .toSet();
      final previous={for(final row in state.rows.whereType<ChatRecordRow>())row.record.id:row.record};
      final delta=fresh.where((r)=>pendingBefore.contains(r.clientId) ||
          !(previous[r.id]?.rendersSameAs(r)??false)).toList();
      if(delta.isNotEmpty){
        _applyMerge(delta);
        await _persist(delta,pendingBefore);
      }
      if(!_active(epoch))return;
      for(final id in _retryable.toList()){
        if(!_active(epoch))return;
        if(_sendingClientIds.contains(id))continue;
        try{await retry(id);}catch(e){if(transientFailure(e))break;}
      }
    } catch (_) {
      // 网络失败：保留缓存与本地态静默展示，下次事件/进页再对账
    } finally {
      if (_active(epoch)) {
        _reconciling=false;
        if(_again){_again=false;await reconcile();}
      }
    }
  }

  /// 上翻历史：before/before_id 游标（接近列表顶部时由页面触发预拉）
  Future<void> loadOlder() async {
    if (_olderFailed!=null && DateTime.now().difference(_olderFailed!)<const Duration(seconds:5))return;
    if (_loadingOlder || !state.hasMoreHistory || _disposed) return;
    final oldest = state.rows.whereType<ChatRecordRow>().firstOrNull?.record;
    if (oldest == null) return;
    final epoch = _epoch;
    _loadingOlder = true;
    if (!_disposed) state = state.copyWith(loadingOlder: true);
    try {
      final dio = await ref.read(dioProvider.future);
      if (!_active(epoch)) return;
      final older = await fetchOlderChats(dio, oldest);
      if (!_active(epoch)) return;
      _olderFailed = null;
      if (!hasOlderChatPage(older, oldest)) {
        state = state.copyWith(hasMoreHistory: false);
      }
      final pending = state.rows.whereType<ChatPendingRow>().map((p) => p.clientId).toSet();
      _applyMerge(older);
      await _persist(older, pending);
    } catch (_) {
      // 4xx、解码异常和网络失败都要限速，避免 loadingOlder 重建列表后重复请求。
      if (_active(epoch)) _olderFailed = DateTime.now();
    } finally {
      if (_active(epoch)) {
        _loadingOlder = false;
        state = state.copyWith(loadingOlder: false);
      }
    }
  }

  /// 发送纯文本（Step 3 状态机）：
  /// ① 生成 client_id → pending 落盘 → 立即渲染发送中三点动效；
  /// ② POST 成功 → 删 pending（落盘 + 内存）→ 返回记录按 id 并入列表；
  /// ③ 失败 → 标红「未发出 · 点击重试」（rethrow 给页面提示中文 detail）。
  Future<void> send(String content) async {
    final text = content.trim();
    if (text.isEmpty) return;
    final clientId = newChatClientId();
    final epoch = _epoch;
    final pending = ChatPending(
      clientId: clientId,
      content: text,
      createdAt: DateTime.now().millisecondsSinceEpoch / 1000,
    );
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      if (!_active(epoch)) return;
      await store.upsertPending(pending);
    } catch (_) {}
    if (!_active(epoch)) return;
    state = state.copyWith(
        rows: [...state.rows, ChatPendingRow(clientId: clientId, content: text)]);
    await _postPending(clientId, text);
  }

  /// 发送媒体消息（Step 5 两段式）：上传（气泡可见进度）→ POST 记录。
  /// pending 落盘（mediaFiles 本机路径），失败可重试：重试复用同一 client_id、
  /// 文件重新上传（对齐任务要求）。
  Future<void> sendMedia(List<ChatLocalFile> files, {String caption = ''}) async {
    final clean = files.where((f) => f.path.isNotEmpty).toList();
    final text = caption.trim();
    if (clean.isEmpty && text.isEmpty) return;
    // 数量上限本地预检（入列前拒绝）：超过 30 一个请求都不发——全量上传必撞
    // 服务端 30 次/300s 限流（QA 回归根因；UI 层 _sendFiles 也先拦）
    if (clean.length > maxMediaPerRecord) {
      throw const MediaValidationError('一条消息最多 $maxMediaPerRecord 个附件，先删几张再发');
    }
    final clientId = newChatClientId();
    final epoch = _epoch;
    final pending = ChatPending(
      clientId: clientId,
      content: text,
      createdAt: DateTime.now().millisecondsSinceEpoch / 1000,
      mediaFiles: clean,
      phase: ChatPendingPhase.upload,
    );
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      if (!_active(epoch)) return;
      await store.upsertPending(pending);
    } catch (_) {}
    if (!_active(epoch)) return;
    state = state.copyWith(rows: [
      ...state.rows,
      ChatPendingRow(
          clientId: clientId,
          content: text,
          mediaFiles: clean,
          phase: ChatPendingPhase.upload),
    ]);
    await _sendPendingMedia(clientId, clean, text);
  }

  /// 发送内置贴纸（sticker 消息，对齐 Web sticker-pack-send：
  /// sendChat(`{content:'', sticker: '/static/stickers/<包>/<序号>.<ext>'}`)）
  Future<void> sendSticker(String stickerPath) async {
    if (stickerPath.isEmpty) return;
    final clientId = newChatClientId();
    await _sendPending(clientId, {'content': '', 'sticker': stickerPath});
  }

  /// 发送自定义表情（media 消息，对齐 Web sticker-send：
  /// sendChat({content:'', media:[mid]})；mid 已上传，直接发）
  Future<void> sendCustomSticker(String mid) async {
    if (mid.isEmpty) return;
    final clientId = newChatClientId();
    await _sendPending(clientId, {'content': '', 'media': [mid]});
  }

  /// 发送已上传的媒体 id（相册选择器：对齐 Web sendAlbumPick
  /// sendChat({content, media:ids})，无需再走上传）
  Future<void> sendMediaIds(List<String> mids, {String caption = ''}) async {
    final ids = mids.where((m) => m.isNotEmpty).take(maxMediaPerRecord).toList();
    final text = caption.trim();
    if (ids.isEmpty && text.isEmpty) return;
    final clientId = newChatClientId();
    await _sendPending(clientId, {'content': text, 'media': ids}, content: text);
  }

  /// 发送带引用的文本（Step 7）：body.reply_to={id, text 截 60 字}
  Future<void> sendTextReply(String content, String replyId, String replyText) async {
    final text = content.trim();
    if (text.isEmpty) return;
    final clientId = newChatClientId();
    await _sendPending(clientId, {
      'content': text,
      'media': [],
      'reply_to': {'id': replyId, 'text': quoteSnippet(replyText)},
    }, content: text);
  }

  /// 发送音乐里的歌（对齐 Web sendSong body：song{title,artist,mid}；
  /// mid=歌单记录的音频媒体 id，气泡试听走 /media/{mid} preview）
  Future<void> sendPlaylistSong(
      {required String title, required String artist, required String mid,
       String art = '', String provider = '', String songId = '', String src = ''}) async {
    final clientId = newChatClientId();
    await _sendPending(clientId, {
      'content': '',
      'media': [],
      'song': {'title': title, 'artist': artist, 'mid': mid,
        if (art.isNotEmpty) 'art': art,
        if (songId.isNotEmpty) 'song_id': songId,
        if (provider.isNotEmpty) 'provider': provider,
        if (src.isNotEmpty) 'src': src,
      },
    });
  }

  /// 发送位置消息（Step 8；lat/lng 已按 1e-5 精度取整）
  Future<void> sendLocation(double lat, double lng) async {
    final clientId = newChatClientId();
    await _sendPending(clientId, {
      'content': '',
      'media': [],
      'location': {'lat': lat, 'lng': lng},
    });
  }

  /// 发送在线歌曲（对齐 Web sendOnlineSong body：mid 空、src=30s 试听地址）
  Future<void> sendOnlineSong({
    required String title,
    required String artist,
    required String src,
    required String art,
    required double dur,
    String provider = '', String songId = '',
  }) async {
    final clientId = newChatClientId();
    await _sendPending(clientId, {
      'content': '',
      'media': [],
      'song': {'title': title, 'artist': artist, 'mid': '', 'src': src, 'art': art, 'dur': dur,
        if (provider.isNotEmpty) 'provider': provider,
        if (songId.isNotEmpty) 'song_id': songId,
      },
    });
  }

  /// 置顶/取消置顶 toggle（POST /api/records/{id}/pin → {ok, pinned}），
  /// 本地按返回值原地更新该行（对端经 SSE 对账同步）。
  /// 🔴 段 A：失败返回 detail 原文且**不更新本地 pinned 态**（validateAppStatus
  /// 放行 4xx，不判会误把置顶失败当成功）。
  Future<String?> pinMessage(String id) async {
    final epoch = _epoch;
    final dio = await ref.read(dioProvider.future);
    if (!_active(epoch)) return '账号已切换';
    final r = await dio.post('/api/records/$id/pin');
    if (!_active(epoch)) return '账号已切换';
    final err = writeResponseError(r);
    if (err != null) return err;
    final pinned = ((r.data ?? const {}) as Map)['pinned'] == true;
    await _patchRecordLocally(id, (rec) => _copyRecord(rec, pinned: pinned));
    return null;
  }

  /// 撤回（POST /api/records/{id}/recall → {ok}；资格判定在页面用 canRecallChat），
  /// 服务端清空 content/media 并置 recalled=true，本地同步。
  /// 🔴 段 A：失败返回 detail 原文且**不做 _patchRecordLocally 假撤回**
  /// （撤回有 2 分钟窗口 / 仅本人约束，403/404 原文对用户有意义）。
  Future<String?> recallMessage(String id) async {
    final epoch = _epoch;
    final dio = await ref.read(dioProvider.future);
    if (!_active(epoch)) return '账号已切换';
    final r = await dio.post('/api/records/$id/recall');
    if (!_active(epoch)) return '账号已切换';
    final err = writeResponseError(r);
    if (err != null) return err;
    await _patchRecordLocally(id, _recalledCopy);
    return null;
  }

  /// 记入时光（主人定版=最小发布弹窗）：POST /api/records kind=post。
  /// 🔴 段 A：失败返回 detail 原文（不假成功）；当前无调用方
  /// （messages_page 记入时光走 ComposerSheet），签名按错误通道口径先行对齐。
  Future<String?> sendToMoment(String content, String date, List<String> mediaIds) async {
    final dio = await ref.read(dioProvider.future);
    final r = await dio.post('/api/records', data: {
      'kind': 'post',
      'body': {'content': content, 'date': date, 'media': mediaIds},
    });
    return writeResponseError(r);
  }

  /// 2.4.10 第 09 项：双击爱心回应（每记录点赞 toggle，kind='chat' 放行
  /// 可用）。乐观翻转即时呈现（爱心回应 chip），失败回滚返回 detail 原文
  ///（页面走既有错误通道）；无通知依赖、无假状态。
  Future<String?> toggleChatLike(String id, String userId) async {
    final epoch = _epoch;
    ChatRecord? before;
    Future<void> patch(List<String> likes) async {
      if (!_active(epoch)) return;
      await _patchRecordLocally(id, (rec) {
        before ??= rec;
        return rec.copyLikes(likes);
      });
    }

    final current =
        state.rows.whereType<ChatRecordRow>().map((r) => r.record);
    final target = current.where((r) => r.id == id).firstOrNull;
    if (target == null) return '消息不在当前列表';
    final likes = List<String>.of(target.likes);
    if (likes.contains(userId)) {
      likes.remove(userId);
    } else {
      likes.add(userId);
    }
    await patch(likes);
    try {
      final dio = await ref.read(dioProvider.future);
      if (!_active(epoch)) return '账号已切换';
      final r = await dio.post('/api/records/$id/like');
      if (!_active(epoch)) return '账号已切换';
      final err = writeResponseError(r);
      if (err != null) {
        if (before != null) await patch(before!.likes); // 回滚
        return err;
      }
      return null;
    } catch (e) {
      if (before != null) await patch(before!.likes); // 回滚
      return errorDetail(e);
    }
  }

  /// 本地原地更新一条已确认记录（pin/recall 后即时反馈；SSE 对账幂等）
  Future<void> _patchRecordLocally(
      String id, ChatRecord Function(ChatRecord) f) async {
    if (_disposed) return;
    final records =
        state.rows.whereType<ChatRecordRow>().map((r) => r.record).toList();
    final idx = records.indexWhere((r) => r.id == id);
    if (idx < 0) return;
    final updated = f(records[idx]);
    _applyMerge([updated]);
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      await store.saveRecords([updated]);
    } catch (_) {}
  }

  /// 原样复制记录，仅替换 pinned（pin toggle 即时反馈）
  static ChatRecord _copyRecord(ChatRecord rec, {bool? pinned}) => ChatRecord(
        id: rec.id,
        author: rec.author,
        created: rec.created,
        updated: DateTime.now().millisecondsSinceEpoch / 1000,
        body: ChatBody(
          content: rec.body.content,
          mediaIds: rec.body.mediaIds,
          sticker: rec.body.sticker,
          replyToId: rec.body.replyToId,
          replyToText: rec.body.replyToText,
          pinned: pinned ?? rec.body.pinned,
          recalled: rec.body.recalled,
          location: rec.body.location,
          song: rec.body.song,
        ),
        clientId: rec.clientId,
        media: rec.media,
      );

  /// 撤回态副本（服务端 recall_record：清 content/media、置 recalled=true）
  static ChatRecord _recalledCopy(ChatRecord rec) => ChatRecord(
        id: rec.id,
        author: rec.author,
        created: rec.created,
        updated: DateTime.now().millisecondsSinceEpoch / 1000,
        body: ChatBody(content: '', pinned: rec.body.pinned, recalled: true),
        clientId: rec.clientId,
        media: rec.media,
      );

  /// 失败重试：复用同一 client_id（服务端 UNIQUE(author, client_id) 保证不重复）。
  /// 按 phase 分流（低危备忘 E1）：send 相位=已传完待发，直接发记录零重传；
  /// upload 相位=上传/校验阶段失败，文件重新上传。本地文件丢失抛中文提示。
  Future<void> retry(String clientId) async {
    final row = state.rows
        .whereType<ChatPendingRow>()
        .where((r) => r.clientId == clientId)
        .firstOrNull;
    if (row == null || _sendingClientIds.contains(clientId)) return;
    if (!_disposed) state = state.copyWith(rows: _replaceRow(row, false));
    final payload=_payloads[clientId];
    if(payload!=null){
      await _postPendingBody(clientId,payload,content:row.content);
    } else if (row.phase == ChatPendingPhase.send && row.mediaIds.isNotEmpty) {
      // 已传完：直接 POST 记录（不重传）
      await _postPendingBody(clientId, {'content': row.content, 'media': row.mediaIds},
          content: row.content);
    } else if (row.mediaFiles.isNotEmpty) {
      await _sendPendingMedia(clientId, row.mediaFiles, row.content);
    } else {
      await _postPending(clientId, row.content);
    }
  }

  // ── 发送内部：通用 POST（文本/引用/贴纸/媒体第二段共用）────────────

  /// POST /api/records 一条 pending body。失败统一标红并落盘为 [phase]
  /// 相位（E1：POST 段失败不重置回 upload）。
  Future<void> _postPendingBody(String clientId, Map<String, dynamic> body,
      {required String content, ChatPendingPhase phase = ChatPendingPhase.send}) async {
    final epoch = _epoch;
    if(!_sendingClientIds.add(clientId))return;
    try {
      final dio = await ref.read(dioProvider.future);
      if (!_active(epoch)) return;
      final record = await sendChatBody(dio, body, clientId);
      if (!_active(epoch)) return;
      if (_confirmed(clientId)) return;
      await _finalizeSuccess(clientId, record);
    } catch (e) {
      // 实时对账可能已收到记录，迟到的超时不能再标红或提示失败。
      if (!_active(epoch) || _confirmed(clientId)) return;
      _setRetry(clientId,e);
      await _failPending(clientId, phase);
      if (!_active(epoch) || _confirmed(clientId)) return;
      rethrow;
    } finally {
      if (_active(epoch)) _sendingClientIds.remove(clientId);
    }
  }

  Future<void> _postPending(String clientId, String content) async =>
      _postPendingBody(clientId, {'content': content, 'media': []},
          content: content);

  // ── 发送内部：通用 pending 入列（贴纸/自定义表情/相册 id 直发）────

  Future<void> _sendPending(String clientId, Map<String, dynamic> body,
      {String content = ''}) async {
    final epoch = _epoch;
    _payloads[clientId]=body;
    final pending = ChatPending(
      clientId: clientId,
      payload:body,
      content: content,
      createdAt: DateTime.now().millisecondsSinceEpoch / 1000,
    );
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      if (!_active(epoch)) return;
      await store.upsertPending(pending);
    } catch (_) {}
    if (!_active(epoch)) return;
    state = state.copyWith(
        rows: [
          ...state.rows,
          ChatPendingRow(clientId: clientId, content: content)
        ]);
    await _postPendingBody(clientId, body, content: content);
  }

  // ── 发送内部：媒体两段式 ──────────────────────────────────────────

  Future<void> _sendPendingMedia(
      String clientId, List<ChatLocalFile> files, String caption) async {
    final epoch = _epoch;
    // ① 上传段：失败落盘保持 upload 相位（重试重传全部文件）
    if(!_sendingClientIds.add(clientId))return;
    List<String> ids;
    try {
      final dio = await ref.read(dioProvider.future);
      // 逐个上传（聚合进度：(已完成数 + 当前文件进度) / 总数）
      // 数量上限已在 sendMedia 入列前拦截，这里不再重复
      if(!_active(epoch))return;
      ids=[...state.rows.whereType<ChatPendingRow>().firstWhere((r)=>r.clientId==clientId).mediaIds];
      for (var i = ids.length; i < files.length; i++) {
        final f = files[i];
        final file = File(f.path);
        if (!await file.exists()) {
          throw MediaValidationError('本地文件已丢失，请重新选择后发送');
        }
        final err = validateUploadFile(f.name, await file.length());
        if (err != null) throw MediaValidationError(err);
        if (!_active(epoch)) return;
        final id = await uploadChatMediaFile(dio, file.path, f.name, onProgress: (p) {
          if (!_active(epoch)) return;
          _updateRow(clientId, (row) => row.withProgress((i + p) / files.length));
        });
        if (!_active(epoch)) return;
        ids.add(id);
        final completed=List<String>.of(ids);
        _updateRow(clientId,(r)=>r.withMediaIds(completed));
        try{
          final store=await ref.read(chatPersistenceProvider.future);
          if(!_active(epoch))return;
          await store.upsertPending(ChatPending(clientId:clientId,content:caption,
            createdAt:DateTime.now().millisecondsSinceEpoch/1000,
            mediaFiles:files,phase:ChatPendingPhase.upload,mediaIds:completed));
        }catch(_){}
        if(!_active(epoch))return;
      }
    } catch (e) {
      if (!_active(epoch)) return;
      _setRetry(clientId,e);
      await _failPending(clientId, ChatPendingPhase.upload);
      rethrow;
    } finally {
      if(_active(epoch))_sendingClientIds.remove(clientId);
    }
    // ② 上传完成 → send 相位 + 已传 id 落盘（重试零重传，E1）
    _sendingClientIds.add(clientId);
    _updateRow(clientId,
        (row) => row.withPhase(ChatPendingPhase.send).withMediaIds(ids));
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      if(!_active(epoch))return;
      await store.upsertPending(ChatPending(
        clientId: clientId,
        content: caption,
        createdAt: DateTime.now().millisecondsSinceEpoch / 1000,
        mediaFiles: files,
        phase: ChatPendingPhase.send,
        mediaIds: ids,
      ));
    } catch (_) {}
    if (!_active(epoch)) return;
    // ③ 发送段：失败保持 send 相位（E1：不重置回 upload）
    _sendingClientIds.remove(clientId);
    await _postPendingBody(clientId, {'content': caption, 'media': ids},
        content: caption);
  }

  /// 成功收尾：清 pending（落盘 + 内存）→ 记录并入列表（按 id 去重、升序）
  Future<void> _finalizeSuccess(String clientId, ChatRecord record) async {
    if(_disposed)return;
    _payloads.remove(clientId);
    _retryable.remove(clientId);
    state = state.copyWith(rows: _removePendingRow(clientId));
    _applyMerge([record]);
    await _persist([record], {clientId});
  }

  void _setRetry(String id,Object e){
    if(transientFailure(e)){_retryable.add(id);}else{_retryable.remove(id);}
  }

  Future<void> _failPending(String clientId, ChatPendingPhase phase) async {
    final epoch = _epoch;
    if (!_disposed) {
      final rows = [...state.rows];
      final idx =
          rows.indexWhere((r) => r is ChatPendingRow && r.clientId == clientId);
      if (idx >= 0) rows[idx] = (rows[idx] as ChatPendingRow).withFailed(true);
      state = state.copyWith(rows: rows);
    }
    // 落盘保持失败态（phase 不变，重试按 phase 决定是否重传）
    try {
      final row = state.rows
          .whereType<ChatPendingRow>()
          .where((r) => r.clientId == clientId)
          .firstOrNull;
      if (row == null) return;
      final store = await ref.read(chatPersistenceProvider.future);
      if (!_active(epoch) || _confirmed(clientId)) return;
      await store.upsertPending(ChatPending(
        clientId: clientId,
        content: row.content,
        payload:_payloads[clientId],
        retryable:_retryable.contains(clientId),
        createdAt: DateTime.now().millisecondsSinceEpoch / 1000,
        failed: true,
        mediaFiles: row.mediaFiles,
        phase: phase,
        mediaIds: row.mediaIds,
      ));
    } catch (_) {}
  }

  /// 对账成功且服务器接受已读请求后才清零。请求期间新增的角标留待下一轮。
  Future<void> markRead() async {
    if (_disposed || _syncFailed || _reconciling) return;
    if(_reading){_readAgain=true;return;}
    final epoch=_epoch;
    _reading=true;
    final unread = ref.read(chatUnreadProvider);
    try {
      final dio=await ref.read(dioProvider.future);
      if(!_active(epoch))return;
      final r=await dio.post('/api/notices/read',queryParameters:{'event':'chat'});
      if (!_active(epoch) || writeResponseError(r) != null) return;
      if (ref.read(chatUnreadProvider) == unread) {
        ref.read(chatUnreadProvider.notifier).clear();
      }
    }catch(_){}finally{
      if(_active(epoch)){
        _reading=false;
        if(_readAgain){_readAgain=false;await markRead();}
      }
    }
  }

  // ── 内部工具 ──────────────────────────────────────────────────────

  /// 按 id 对账合并进当前列表（未变化的行保持原实例；不整列表重建）
  void _applyMerge(List<ChatRecord> incoming) {
    if (incoming.isEmpty || _disposed) return;
    final records =
        state.rows.whereType<ChatRecordRow>().map((r) => r.record).toList();
    final result = mergeChats(records, incoming);
    final confirmed = incoming.where(_mine).map((r) => r.clientId).toSet();
    for (final id in confirmed) {
      _payloads.remove(id);
      _retryable.remove(id);
    }
    final pendings = state.rows
        .whereType<ChatPendingRow>()
        .where((p) => !confirmed.contains(p.clientId))
        .toList();
    state = state.copyWith(
      rows: [...result.merged.map(ChatRecordRow.new), ...pendings],
    );
  }

  /// 记录写入缓存 + pending 幂等收尾（client_id 被服务端确认的行落盘删除）
  Future<void> _persist(List<ChatRecord> records, Set<String> pendingBefore) async {
    try {
      final store = await ref.read(chatPersistenceProvider.future);
      final confirmed = records
          .where(_mine)
          .map((r) => r.clientId)
          .where((c) => c.isNotEmpty)
          .toSet()
          .intersection(pendingBefore);
      await store.saveRecords(records);
      for (final clientId in confirmed) {
        await store.deletePending(clientId);
      }
    } catch (_) {}
  }

  void _updateRow(String clientId, ChatPendingRow Function(ChatPendingRow) f) {
    if (_disposed) return;
    final rows = [...state.rows];
    final idx =
        rows.indexWhere((r) => r is ChatPendingRow && r.clientId == clientId);
    if (idx < 0) return;
    rows[idx] = f(rows[idx] as ChatPendingRow);
    state = state.copyWith(rows: rows);
  }

  List<ChatRow> _replaceRow(ChatPendingRow row, bool failed) {
    final rows = [...state.rows];
    final idx = rows.indexOf(row);
    if (idx >= 0) rows[idx] = row.withFailed(failed);
    return rows;
  }

  List<ChatRow> _removePendingRow(String clientId) => state.rows
      .where((r) => !(r is ChatPendingRow && r.clientId == clientId))
      .toList();
}

final chatControllerProvider =
    NotifierProvider<ChatController, ChatState>(ChatController.new);
