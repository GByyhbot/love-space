"""通知已读状态和服务端事件流。"""
import asyncio
import logging
import sqlite3
import threading
import time
import weakref

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import StreamingResponse

from . import db
from .db import connect, dumps, now
from .interaction_routes import peer_is_typing
from .security import current_user, digest_token

log = logging.getLogger('love.sse')
router = APIRouter()

SSE_MAX_PER_USER = 8
SSE_MAX_TOTAL = 24


class _SseSlot:
    __slots__ = ('user_id', 'loop', 'ev', 'closed', 'released', '__weakref__')

    def __init__(self, user_id: str, loop: asyncio.AbstractEventLoop, ev: asyncio.Event):
        self.user_id = user_id
        self.loop = loop
        self.ev = ev
        self.closed = False
        self.released = False


_SSE_LOCK = threading.Lock()
_SSE_SLOTS: dict[str, list[_SseSlot]] = {}


def _acquire_sse_slot(user_id: str, loop: asyncio.AbstractEventLoop, ev: asyncio.Event) -> _SseSlot:
    evicted: list[_SseSlot] = []
    with _SSE_LOCK:
        user_list = _SSE_SLOTS.setdefault(user_id, [])
        while len(user_list) >= SSE_MAX_PER_USER:
            old = user_list.pop(0)
            old.closed = True
            old.released = True
            evicted.append(old)
        total = sum(len(v) for v in _SSE_SLOTS.values())
        if total >= SSE_MAX_TOTAL:
            if not user_list:
                _SSE_SLOTS.pop(user_id, None)
            raise HTTPException(503, '实时连接数已达上限，请关闭多余标签页后重试')
        slot = _SseSlot(user_id, loop, ev)
        user_list.append(slot)
    for old in evicted:
        try:
            old.loop.call_soon_threadsafe(old.ev.set)
        except RuntimeError:
            pass
    return slot


def _release_sse_slot(slot: _SseSlot) -> None:
    with _SSE_LOCK:
        if slot.released:
            return
        slot.released = True
        slot.closed = True
        user_list = _SSE_SLOTS.get(slot.user_id)
        if user_list:
            try:
                user_list.remove(slot)
            except ValueError:
                pass
            if not user_list:
                _SSE_SLOTS.pop(slot.user_id, None)


@router.get('/api/notices')
def notices(user=Depends(current_user)):
    with connect() as c:
        return [dict(r) for r in c.execute('SELECT * FROM notices WHERE user_id=? ORDER BY created DESC LIMIT 200', (user['id'],))]


@router.post('/api/notices/{notice_id}/read')
def mark_one_notice_read(notice_id: str, user=Depends(current_user)):
    # 无关联记录的系统提醒也只能按本人的通知编号更新。
    with connect() as c:
        changed = c.execute(
            "UPDATE notices SET seen=1 WHERE id=? AND user_id=? AND event!='chat'",
            (notice_id, user['id']),
        ).rowcount
        if not changed:
            raise HTTPException(404, '提醒不存在')
    return {'ok': True}


@router.post('/api/notices/read')
def mark_read(record_id: str = '', event: str = '', user=Depends(current_user)):
    with connect() as c:
        if record_id:
            # 打开过详情的单条通知即视为已读
            c.execute('UPDATE notices SET seen=1 WHERE user_id=? AND record_id=?', (user['id'], record_id))
        elif event:
            # 按事件类型批量已读（进入私聊页时清空聊天未读红点）
            c.execute('UPDATE notices SET seen=1 WHERE user_id=? AND event=?', (user['id'], event))
        else:
            c.execute('UPDATE notices SET seen=1 WHERE user_id=?', (user['id'],))
    return {'ok': True}


@router.delete('/api/notices/read')
def delete_read_notices(user=Depends(current_user)):
    """删除当前账号通知中心里的已读提醒；聊天记录与未读提醒不受影响。"""
    with connect() as c:
        deleted = c.execute(
            "DELETE FROM notices WHERE user_id=? AND seen=1 AND event!='chat'",
            (user['id'],),
        ).rowcount
    return {'ok': True, 'deleted': deleted}


def _sse_probe(token: str, user_id: str, check_session: bool):
    """SSE 心跳探针：同步 sqlite 查询，必须放到线程里执行。

    返回 (revision, private_revision, unread, chat_revision, other_revision,
    peer_typing)；
    会话失效返回 None。
    chat_revision / other_revision 是「刷新的颗粒度」：聊天变了只重拉聊天窗口，
    别为了一句话把 1000 条非聊天记录和整本相册都搬一遍。
    """
    with connect() as c:
        # session 校验不必每轮都做：这个流只推"该刷新了"，不含任何数据，
        # 晚 45s 发现登出没有代价，却能省掉每连接每 5s 一次查询
        if check_session and not c.execute(
                'SELECT 1 FROM sessions WHERE token=? AND expires>?', (token, now())).fetchone():
            return None
        # 一次查询拿五样东西。revision 由触发器维护，是 O(1)，
        # 与库里有多少年的记录无关。
        row = c.execute(
            "SELECT (SELECT value FROM app_state WHERE key='content_revision'),"
            "       (SELECT value FROM user_revisions WHERE user_id=:u),"
            "       (SELECT count(*) FROM notices WHERE user_id=:u AND seen=0),"
            "       (SELECT value FROM app_state WHERE key='chat_revision'),"
            "       (SELECT value FROM app_state WHERE key='other_revision'),"
            "       (SELECT value FROM app_state WHERE key='peer_revision'),"
            "       (SELECT value FROM app_state WHERE key='watch_revision')",
            {'u': user_id}).fetchone()
        peer_typing = peer_is_typing(user_id)
        return (row[0], row[1] or 0, row[2], row[3] or 0, row[4] or 0, peer_typing, row[5] or 0, row[6] or 0)


def _sse_payload(revision, private_revision, unread, previous,
                 chat_revision=0, other_revision=0, peer_typing=0,
                 peer_revision=0, watch_revision=0):
    """这一轮 SSE 该推什么。

    refresh —— 整站数据变了（记录/聊天/照片），客户端要重拉一遍；
    chat / other —— 变化具体落在哪一类：
      chat=True 且 other=False 时，客户端只重拉聊天窗口就行（对方发了条消息的场景，
      占全部刷新的绝大多数）；其它组合一律退回整站刷新，宁可多拉不许漏。
    """
    parts = (previous or '').split(':')

    def prev(index):
        try:
            return int(parts[index])
        except (IndexError, ValueError):
            return -1

    changed = (revision != prev(0)) or (private_revision != prev(1)) \
        or (unread != prev(2))
    if len(parts) < 5:
        # 签名只有三段（升级瞬间的旧连接）：拿不到分类计数就当作两类都变了，
        # 让客户端走整站刷新——兼容优先，不能因为缺字段就把变化漏过去。
        chat = other = peer = watch = True
    else:
        chat = chat_revision != prev(3)
        other = other_revision != prev(4)
        # 第 7 段（2.8.0 定位守护）：peer 位置/报备更新——客户端只刷地图
        # 标记与报备动态，不整站刷新；旧签名缺段按「变了」兜底（宁多不漏）。
        peer = len(parts) < 7 or peer_revision != prev(6)
        # 第 8 段：一起看播放状态变化（watch_revision）——客户端只拉一次 /api/watch
        watch = len(parts) < 8 or watch_revision != prev(7)
    # 第 6 段：对方正在输入（2.4.10）。typing 字段 = 当前状态（非变化
    # 标志——变化检测由 6 段 signature 对比承担）；旧签名缺段时推送与
    # 否由 signature 差异决定，这里只如实给状态。旧客户端只解析已知
    # 字段，多余段/字段自然忽略（硬顺序双向兼容）。
    return {'refresh': changed, 'unread': unread,
            'chat': chat, 'other': other, 'typing': bool(peer_typing),
            'peer': peer, 'watch': watch}


@router.get('/api/events')
async def events(request: Request, user=Depends(current_user)):
    token = digest_token(request.cookies.get('love_session', ''))
    ev = asyncio.Event()
    loop = asyncio.get_running_loop()
    slot = _acquire_sse_slot(user['id'], loop, ev)

    async def stream():
        # retry: 浏览器断线后 3s 自动重连（默认值因浏览器而异，显式指定）
        yield 'retry: 3000\n\n'
        previous = None
        rounds = 0
        db.register_sse_waiter(loop, ev)
        try:
            # 长连接循环：靠 is_disconnected（客户端断开）、槽位淘汰与 session 失效退出；
            # db.connect 写提交或 set_typing 调用 wake_sse() 即刻唤醒，空闲 5s 心跳防代理超时
            while True:
                if slot.closed or await request.is_disconnected():
                    break
                ev.clear()
                # 同步 sqlite 查询一律丢进线程池：busy_timeout=30s，一旦遇到写锁，
                # 在事件循环里直接查库会把整个进程（单 uvicorn worker）卡死。
                try:
                    probe = await asyncio.to_thread(_sse_probe, token, user['id'], rounds % 10 == 0)
                except sqlite3.OperationalError:
                    log.warning('SSE 数据库探针暂时繁忙，主动结束流等待客户端重连')
                    break
                if probe is None:
                    break
                revision, private_revision, unread, chat_revision, other_revision, \
                    peer_typing, peer_revision, watch_revision = probe
                signature = (f'{revision}:{private_revision}:{unread}'
                             f':{chat_revision}:{other_revision}:{peer_typing}'
                             f':{peer_revision}:{watch_revision}')
                if previous is None:
                    # 首轮只建立基线，不推 data；发 2KB : padding 注释帧顶破代理首包缓冲
                    previous = signature
                    yield ': padding ' + (' ' * 2048) + '\n\n'
                elif signature != previous:
                    payload = _sse_payload(revision, private_revision, unread,
                                           previous, chat_revision,
                                           other_revision, peer_typing,
                                           peer_revision, watch_revision)
                    payload['rev'] = signature
                    payload['ts'] = int(time.time() * 1000)
                    yield 'data: ' + dumps(payload) + '\n\n'
                    previous = signature
                else:
                    yield ': heartbeat\n\n'
                rounds += 1
                try:
                    await asyncio.wait_for(ev.wait(), timeout=5.0)
                except asyncio.TimeoutError:
                    pass
        finally:
            db.unregister_sse_waiter(loop, ev)
            _release_sse_slot(slot)

    gen = stream()
    weakref.finalize(gen, _release_sse_slot, slot)
    return StreamingResponse(
        gen,
        media_type='text/event-stream',
        headers={'X-Accel-Buffering': 'no', 'Cache-Control': 'no-cache', 'X-Content-Type-Options': 'nosniff'},
    )
