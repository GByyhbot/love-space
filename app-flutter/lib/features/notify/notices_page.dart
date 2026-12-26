/// `/notices` 通知中心二级页（「数据管理与通知渠道」章 · 段 A · 2.2.5/VC225）。
///
/// 契约（对齐 Web `static/app.js:1492` / `main.py:1955-1983`）：
/// · `GET /api/notices` 最多 200 条、仅本人、created 倒序；**内容只来自
///   服务端**：不本地造通知文案 / 不本地造 event / 不本地推断未读。
/// · 首行过滤 `event != 'chat'`（聊天消息不在通知中心呈现），空态
///   「还没有新的提醒…聊天消息请在私聊中查看」。
/// · `POST /api/notices/read`：空参数＝全部已读；`record_id`＝单条已读
///   （查看时对齐 `app.js:2613`）；
///   `DELETE /api/notices/read`：删已读，删前确认文案对齐 `app.js:2572`。
/// · 🔴 全部写方法经 `NotifyApi._write` → `writeResponseError`，4xx 服务端
///   `detail` 原文经「顶部通知(error) + 页面内联错误区」双呈现；失败不发成功
///   通知 / 不 pop / 输入保留 / 不自动重试 / 不本地改动列表，成功才重拉。
/// · 铃铛角标联动：进页 / 全部已读 / 删已读 / 查看后 `authProvider.reload()`
///   重拉 `GET /api/me`，`systemUnreadProvider` 由服务端 `unread` 播种
///   （**以服务端为准，不本地推算**）。
/// · 不自创：没有本地通知生成、没有免打扰设置、没有推送开关、没有 WebPush。
/// · 二级页 `context.push` 打开，AppBar `automaticallyImplyLeading` 不关 →
///   返回按钮 + 系统返回手势都能回上一页。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../shell/glass_page_scaffold.dart';
import '../shell/web_chrome.dart';
import '../../core/api/api_client.dart' as api;
import '../../core/notify/notify_decision.dart'
    show NoticeTarget, NoticeTargetKind, noticeTargetOf;
import '../../core/theme/tokens.dart';
import '../../core/ui/apple_ui.dart' show ApplePageBackground;
import '../../core/ui/progress.dart';
import '../auth/auth_state.dart';
import '../chat/chat_toast.dart' show ChatToastTone, chatToastProvider;
import '../shell/shell_nav_state.dart'
    show nextShellTabRequest, shellTabRequestProvider;
import 'notify_api.dart';
import 'notify_models.dart';
import 'notify_widgets.dart';
import '../../core/ui/stagger_in.dart' show StaggerIn;
import '../../core/ui/pressable_scale.dart' show GlassTapScale;
import '../../core/theme/glass_theme.dart' show MotionPolicyX;
import '../../core/theme/motion.dart';

class NoticesPage extends ConsumerStatefulWidget {
  const NoticesPage({super.key});

  @override
  ConsumerState<NoticesPage> createState() => _NoticesPageState();
}

class _NoticesPageState extends ConsumerState<NoticesPage> {
  List<NoticeItem> _notices = const <NoticeItem>[];
  bool _loading = true;
  bool _busy = false;
  bool _opening = false;
  int _loadSeq = 0;
  late final Object _scope;
  bool get _active => mounted && ref.read(api.sessionScopeProvider) == _scope;
  String? _pageError;
  String? _actionError;

  @override
  void initState() {
    super.initState();
    _scope = ref.read(api.sessionScopeProvider);
    Future.microtask(() async {
      await _load();
      await _refreshBadge(); // 进页即以服务端 me.unread 校正铃铛角标
    });
  }

  Future<NotifyApi> _service() async =>
      NotifyApi(await ref.read(api.dioProvider.future));

  /// 角标唯一数据源：`GET /api/me` 的 `unread`（`main.py:723`）。
  Future<void> _refreshBadge() async {
    if (_active) await ref.read(authProvider.notifier).reload();
  }

  /// 全量拉取（进页 / 下拉刷新 / 写成功后）。
  Future<void> _load() async {
    if (!_active || _deleting) return;
    final seq = ++_loadSeq;
    bool current() => _active && seq == _loadSeq;
    try {
      final NotifyApi svc = await _service();
      if (!current()) return;
      final List<NoticeItem> notices = await svc.loadNotices();
      if (!current()) return;
      final counts = <String, int>{};
      for (final n in notices) {
        if (n.event != 'chat') {
          counts[n.event] = (counts[n.event] ?? 0) + 1;
        }
      }
      setState(() {
        _notices = notices;
        _expandedEvents.removeWhere((e) => (counts[e] ?? 0) <= 1);
        _loading = false;
        _pageError = null;
      });
    } on NotifyFailure catch (e) {
      if (!current()) return;
      setState(() {
        _loading = false;
        _pageError = e.message;
      });
    } catch (e) {
      if (!current()) return;
      setState(() {
        _loading = false;
        _pageError = api.errorDetail(e);
      });
    }
  }

  void _toast(String text, {ChatToastTone tone = ChatToastTone.info}) {
    ref.read(chatToastProvider.notifier).show(text, tone: tone);
  }

  /// Web `app.js:1492` 首行 `filter(n => n.event !== 'chat')`。
  List<NoticeItem> get _visible => _notices
      .where((NoticeItem n) => n.event != 'chat')
      .toList(growable: false);

  /// 已读条数（Web 同款：过滤 chat 之后再数 seen）。
  int get _readCount => _visible.where((NoticeItem n) => n.seen).length;

  /// 🔴 统一写后处理：失败＝原文双呈现且不重拉 / 不改列表 / 不重试；
  /// 成功＝顶部成功通知 + 重拉 me 校正角标 + 重拉 GET 确认结果。
  Future<void> _runWrite(
    Future<String?> Function(NotifyApi svc) action, {
    required String successText,
    bool silent = false,
  }) async {
    if (!_active || _busy || _deleting) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    String? err;
    try {
      final NotifyApi svc = await _service();
      if (!_active) return;
      err = await action(svc);
    } catch (e) {
      err = api.errorDetail(e);
    }
    if (!_active) return;
    setState(() => _busy = false);
    if (err != null) {
      setState(() => _actionError = err);
      _toast(err, tone: ChatToastTone.error);
      return;
    }
    setState(() => _actionError = null);
    // 2.5.9：silent=true 供多事件循环（markAllRead 逐事件调用），
    // 成功 toast 与刷新由调用方收尾统一做一次。
    if (!silent) {
      _toast(successText, tone: ChatToastTone.success);
      await _refreshBadge();
      await _load();
    }
  }

  /// 2.5.9 条目三裁定④：全部已读只清非 chat 事件——按当前列表涉及的
  /// 未读事件逐个调 `POST /api/notices/read?event=<e>`；私聊未读只能由
  /// 进入聊天页清除（chat 不进此循环）。单条已读（record_id）行为不变。
  Future<void> _markAllRead() async {
    if (!_active || _busy || _opening || _deleting) return;
    final events = _notices
        .where((n) => !n.seen && n.event != 'chat')
        .map((n) => n.event)
        .toSet();
    if (events.isEmpty) {
      _toast('没有可标记的未读提醒');
      return;
    }
    setState(() {
      _busy = true;
      _actionError = null;
    });
    String? err;
    try {
      final NotifyApi svc = await _service();
      for (final e in events) {
        if (!_active) return;
        err = await svc.markNoticesRead(event: e);
        if (err != null) break;
      }
    } catch (e) {
      err = api.errorDetail(e);
    }
    if (!_active) return;
    setState(() => _busy = false);
    if (err != null) {
      setState(() => _actionError = err);
      _toast(err, tone: ChatToastTone.error);
      return;
    }
    setState(() => _actionError = null);
    _toast('已全部标记为已读', tone: ChatToastTone.success);
    await _refreshBadge();
    await _load();
  }

  /// 分组级快捷已读：只标记当前事件分组，复用后端既有 `POST /api/notices/read?event=<e>`。
  Future<void> _markGroupRead(String event) async {
    if (event == 'chat') return;
    await _runWrite(
      (NotifyApi svc) => svc.markNoticesRead(event: event),
      successText: '已标记本组为已读',
    );
  }

  bool _deleting = false;

  /// 删除已读：乐观先行移除已读项并平滑收拢高度，接口失败立即恢复并给明显错误提示。
  Future<void> _deleteRead() async {
    if (!_active || _busy || _deleting || _opening) return;
    final int count = _readCount;
    if (count == 0) {
      _toast('没有可删除的已读提醒');
      return;
    }
    final List<NoticeItem> prevNotices = List<NoticeItem>.of(_notices);
    final Set<String> prevExpanded = Set<String>.of(_expandedEvents);
    final List<NoticeItem> nextNotices = _notices
        .where((NoticeItem n) => n.event == 'chat' || !n.seen)
        .toList(growable: false);
    final remainingCounts = <String, int>{};
    for (final n in nextNotices) {
      if (n.event != 'chat') {
        remainingCounts[n.event] = (remainingCounts[n.event] ?? 0) + 1;
      }
    }
    setState(() {
      ++_loadSeq;
      _deleting = true;
      _actionError = null;
      _notices = nextNotices;
      _expandedEvents.removeWhere((e) => (remainingCounts[e] ?? 0) <= 1);
    });
    String? err;
    try {
      final NotifyApi svc = await _service();
      if (!_active) return;
      err = await svc.deleteReadNotices();
    } catch (e) {
      err = api.errorDetail(e);
    }
    if (!_active) return;
    if (err != null) {
      setState(() {
        _deleting = false;
        _notices = prevNotices;
        _expandedEvents
          ..clear()
          ..addAll(prevExpanded);
        _actionError = err;
      });
      _toast(err, tone: ChatToastTone.error);
      return;
    }
    setState(() {
      _deleting = false;
      _actionError = null;
    });
    _toast('已删除 $count 条已读提醒', tone: ChatToastTone.success);
  }

  /// 2.8.8 统一通知点击：只转跳对应业务页，绝不在通知页内展开正文/评论或绕过条件锁。
  Future<void> _onTap(NoticeItem n) async {
    if (!_active || _opening || _busy || _deleting) return;
    _opening = true;
    try {
      await _openNotice(n);
    } finally {
      _opening = false;
    }
  }

  Future<void> _openNotice(NoticeItem n) async {
    var target = noticeTargetOf(n.event, n.recordId);
    if (target.kind == NoticeTargetKind.lookup) {
      String? recordKind;
      var gone = false;
      try {
        final dio = await ref.read(api.dioProvider.future);
        if (!_active) return;
        final r = await dio.get('/api/records/${n.recordId}');
        if (r.statusCode == 200 && r.data is Map) {
          recordKind = ((r.data as Map)['kind'] ?? '').toString();
        } else if (r.statusCode == 404) {
          gone = true;
        }
      } catch (_) {
        gone = false;
      }
      if (!_active) return;
      if (recordKind == null) {
        if (gone) {
          _toast('这条记录已不存在', tone: ChatToastTone.warning);
          await _runWrite(
            (NotifyApi svc) => svc.markOneRead(n),
            successText: '已标记为已读',
            silent: true,
          );
          if (_active) {
            await _refreshBadge();
            await _load();
          }
          return;
        }
        target = const NoticeTarget(
            kind: NoticeTargetKind.route, route: '/home', shellTab: 1);
      } else {
        target = noticeTargetOf(n.event, n.recordId, recordKind);
      }
    }
    if (!_active) return;
    await _runWrite(
      (NotifyApi svc) => svc.markOneRead(n),
      successText: '已标记为已读',
    );
    if (!_active) return;
    _navigateTarget(target);
  }

  void _navigateTarget(NoticeTarget target) {
    if (target.shellTab != null) {
      ref.read(shellTabRequestProvider.notifier).state = nextShellTabRequest(
        tab: target.shellTab!,
        personalSubTab: target.personalSubTab,
      );
      context.go('/home');
      return;
    }
    if (target.route.isNotEmpty) {
      context.push(target.route);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(api.sessionScopeProvider) != _scope) {
      return const SizedBox.shrink();
    }
    final List<NoticeItem> visible = _visible;
    final int readCount = _readCount;
    return ApplePageBackground(
      child: GlassPageScaffold(
        wrapBackground: false,
        backgroundColor: Colors.transparent,
        title: '小小的提醒',
        actions: <Widget>[
          WebCapsuleTextButton(
            key: const Key('notices-read-all'),
            label: '全部已读',
            onPressed: _busy ? null : _markAllRead,
          ),
        ],
        body: RefreshIndicator(
          onRefresh: _load,
          edgeOffset: glassPageTopInset(context),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
                16,
                glassPageTopInset(context) + 12,
                16,
                Spacing.pageBottom),
          children: <Widget>[
            const NotifyInfoCard(
              title: '每一份回应，都值得被看见',
              subtitle: '聊天消息不在通知中心呈现，请到私聊中查看。',
              lines: <String>[
                '这里的提醒全部来自服务端：留言、互动、纪念日与生理期提醒等。',
                '浏览器系统通知仅网页端可用，原生端请使用第三方渠道。',
              ],
            ),
            if (readCount > 0)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('notices-delete-read'),
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: (_busy || _deleting) ? null : _deleteRead,
                  child: Text('删除已读提醒（$readCount）'),
                ),
              ),
            if (_pageError != null) NotifyErrorBanner(text: _pageError!),
            if (_actionError != null) NotifyErrorBanner(text: _actionError!),
            if (_busy) const LinearProgressIndicator(),
            if (_loading && visible.isEmpty)
              // G16 收编：统一 spinner 包装（原 Padding(28) 散形态）
              const AppProgress()
            else if (visible.isEmpty)
              const NotifyEmptyCard(
                title: '还没有新的提醒',
                detail:
                    '收到留言、互动和纪念日提醒时，会出现在这里。聊天消息请在私聊中查看。',
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: _noticeGroups(context, visible),
              ),
          ],
        ),
      ),
      ),
    );
  }

  final Set<String> _expandedEvents = {};

  List<Widget> _noticeGroups(BuildContext context, List<NoticeItem> visible) {
    final groups = <String, List<NoticeItem>>{};
    for (final notice in visible) {
      (groups[notice.event] ??= []).add(notice);
    }
    final theme = Theme.of(context);
    final motion = context.motionOn;
    final entries = groups.entries.toList(growable: false);
    return [
      for (final (idx, entry) in entries.indexed)
        Padding(
          key: ValueKey('notices-group-${entry.key}'),
          padding: EdgeInsets.only(bottom: idx == entries.length - 1 ? 0 : 10),
          child: entry.value.length == 1
              ? _singleNoticeCard(theme, entry.value.single)
              : _noticeGroup(theme, entry.key, entry.value, motion),
        ),
    ];
  }

  Widget _singleNoticeCard(ThemeData theme, NoticeItem notice) {
    final colors = theme.colorScheme;
    final borderColor = colors.outlineVariant.withValues(alpha: 0.55);
    return GlassTapScale(
      pressedScale: 0.985,
      child: Material(
        color: colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: borderColor, width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: _noticeRow(theme, notice),
      ),
    );
  }

  Widget _noticeGroup(
    ThemeData theme,
    String event,
    List<NoticeItem> notices,
    bool motion,
  ) {
    final expanded = _expandedEvents.contains(event);
    final colors = theme.colorScheme;
    final unreadCount = notices.where((n) => !n.seen).length;
    // 底牌层数按真实堆叠数量动态决定：2 条画 1 层底牌，3 条及以上画 2 层底牌。
    final stackDepth = (notices.length - 1).clamp(1, 2);
    final bottomInset = expanded ? 0.0 : (stackDepth == 2 ? 12.0 : 6.0);
    final borderColor = colors.outlineVariant.withValues(alpha: 0.55);
    final dividerColor = colors.outlineVariant.withValues(alpha: 0.35);

    return AnimatedSize(
      alignment: Alignment.topCenter,
      duration: motion ? Motion.base : Duration.zero,
      curve: Motion.springCurve,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (!expanded)
            for (var layer = stackDepth; layer >= 1; layer--)
              Positioned(
                key: ValueKey('notices-stack-layer-$event-$layer'),
                left: 10.0 * layer,
                right: 10.0 * layer,
                bottom: (stackDepth - layer) * 6.0,
                height: 22,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: layer == 2
                          ? colors.surfaceContainerHighest.withValues(alpha: 0.72)
                          : colors.surfaceContainerHigh.withValues(alpha: 0.88),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: borderColor.withValues(alpha: layer == 2 ? 0.45 : 0.6),
                        width: 0.8,
                      ),
                    ),
                  ),
                ),
              ),
          Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: GlassTapScale(
              pressedScale: 0.99,
              child: Material(
              color: colors.surfaceContainerLow,
              elevation: expanded ? 0 : 1,
              shadowColor: colors.shadow.withValues(alpha: 0.14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: borderColor, width: 0.8),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _noticeRow(theme, notices.first),
                  if (expanded)
                    for (final (index, notice) in notices.skip(1).indexed) ...[
                      Divider(
                        height: 1,
                        thickness: 0.6,
                        indent: 52,
                        endIndent: 16,
                        color: dividerColor,
                      ),
                      if (index < 8)
                        StaggerIn(
                          key: ValueKey(notice.id),
                          index: index,
                          enable: motion,
                          child: _noticeRow(theme, notice),
                        )
                      else
                        KeyedSubtree(
                          key: ValueKey(notice.id),
                          child: _noticeRow(theme, notice),
                        ),
                    ],
                  Divider(
                    height: 1,
                    thickness: 0.6,
                    color: dividerColor,
                  ),
                  InkWell(
                    key: ValueKey('notices-footer-$event'),
                    onTap: () => setState(() {
                      if (expanded) {
                        _expandedEvents.remove(event);
                      } else {
                        _expandedEvents.add(event);
                      }
                    }),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 4, 8, 4),
                      child: SizedBox(
                        width: double.infinity,
                        child: Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 6,
                          runSpacing: 2,
                          children: [
                            if (unreadCount > 0)
                              Wrap(
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 4,
                                runSpacing: 2,
                                children: [
                                  Container(
                                    key: ValueKey('notices-group-unread-$event'),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: colors.primaryContainer
                                          .withValues(alpha: 0.75),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '$unreadCount 条未读',
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        color: colors.onPrimaryContainer,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  TextButton(
                                    key: ValueKey('notices-group-read-$event'),
                                    style: TextButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                      ),
                                    ),
                                    onPressed: (_busy || _deleting || _opening)
                                        ? null
                                        : () => _markGroupRead(event),
                                    child: const Text('本组已读'),
                                  ),
                                ],
                              )
                            else
                              const SizedBox.shrink(),
                            TextButton(
                              key: ValueKey('notices-expand-$event'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10),
                              ),
                              onPressed: () => setState(() {
                                if (expanded) {
                                  _expandedEvents.remove(event);
                                } else {
                                  _expandedEvents.add(event);
                                }
                              }),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(expanded ? '收起' : '还有 ${notices.length - 1} 条'),
                                  const SizedBox(width: 2),
                                  AnimatedRotation(
                                    turns: expanded ? 0.5 : 0.0,
                                    duration: motion ? Motion.base : Duration.zero,
                                    curve: Motion.springCurve,
                                    child: const Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 18,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _noticeRow(ThemeData theme, NoticeItem n) {
    final ColorScheme cs = theme.colorScheme;
    return ListTile(
      key: Key('notice-card-${n.id}'),
      // 2.8.8：整行可点，统一跳转业务页（绝不在页内展开内容）
      onTap: _busy ? null : () => _onTap(n),
      leading: Icon(
        n.seen ? Icons.notifications_none_rounded : Icons.notifications_rounded,
        size: 20,
        color: n.seen ? cs.outline : cs.primary,
      ),
      title: Text(
        n.title,
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: n.seen ? FontWeight.normal : FontWeight.w600,
        ),
      ),
      subtitle: Text(
        '${eventLabel(n.event)} · ${noticeTimeLabel(n.created)}',
        style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
      ),
      trailing: n.recordId.isEmpty
          ? (n.seen
              ? null
              : Icon(Icons.brightness_1, size: 8, color: cs.primary))
          : TextButton(
              key: Key('notice-detail-${n.id}'),
              onPressed: _busy ? null : () => _onTap(n),
              child: const Text('查看'),
            ),
    );
  }
}
