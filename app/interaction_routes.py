"""聊天撤回、置顶、输入状态及记录互动。"""
import datetime as dt
import threading
import time
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, Field

from . import db, notice_title
from .db import connect, now, uid
from .record_rules import get_record
from .security import current_user

router = APIRouter()


# ── 2.4.10 第 08 项「正在输入」内存态信号（主人批准的后端小改）──────
# 客户端打字期间 ≥3s 节流上报心跳；服务端只存内存、短 TTL 自动过期，
# 经 SSE 载荷第 6 段带给对方端。🔴 不落库、不写 records、不产生通知；
# 前台服务（notify_task）只消费 chat/unread 字段，对新信号天然忽略。
_TYPING_TTL = 5.0
_typing: dict[str, float] = {}
_typing_lock = threading.Lock()


def peer_is_typing(user_id: str) -> int:
    """与输入上报共用一份内存状态，SSE 读取时清除过期心跳。"""
    with _typing_lock:
        current = time.time()
        expired = [key for key, deadline in _typing.items() if deadline < current]
        for key in expired:
            _typing.pop(key, None)
        return int(any(key != user_id for key in _typing))


@router.post('/api/records/{rid}/recall')
def recall_record(rid: str, user=Depends(current_user)):
    """撤回聊天消息：仅作者本人、2 分钟内；内容与附件清空，保留一条系统提示供双方渲染。"""
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')  # 先读后写，见 update_record 注释
        row = get_record(c, rid, user, True)
        if row['kind'] != 'chat':
            raise HTTPException(400, '只有悄悄话可以撤回')
        if now() - row['created'] > 120:
            raise HTTPException(400, '超过两分钟的消息不能撤回啦')
        data = db.body_decode(row)
        if data.get('recalled'):
            return {'ok': True}
        old_media = data.pop('media', [])
        data['recalled'] = True
        data['content'] = ''
        c.execute('UPDATE records SET body=?,updated=? WHERE id=?', (db.body_encode(row['kind'], rid, data), now(), rid))
        # 被撤回消息的附件回到"未使用"状态，交由孤儿清理回收
        # （media id 为 32 位十六进制，直接全文匹配即可命中数组任意位置；
        #   旧模式只匹配首位元素，非首位引用会被误判为无引用）
        for mid in old_media:
            still_used = c.execute("SELECT 1 FROM records WHERE body LIKE ? LIMIT 1", (f'%{mid}%',)).fetchone()
            if not still_used:
                c.execute('UPDATE media SET attached=0 WHERE id=?', (mid,))
    return {'ok': True}


@router.post('/api/records/{rid}/pin')
def pin_record(rid: str, user=Depends(current_user)):
    """置顶 / 取消置顶一条聊天消息。

    单独开一个端点而不是走整体 PUT：PUT 会经过 clean_body 的白名单，
    `recalled` 这类只由服务端写入的字段会被洗掉——等于顺手把撤回的消息又翻出来了。
    聊天记录仅作者可编辑，置顶沿用同一权限。
    """
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user, True)
        if row['kind'] != 'chat':
            raise HTTPException(400, '只有聊天消息可以置顶')
        data = db.body_decode(row)
        pinned = not data.get('pinned')
        data['pinned'] = pinned
        c.execute('UPDATE records SET body=?,updated=? WHERE id=?',
                  (db.body_encode(row['kind'], rid, data), now(), rid))
    return {'ok': True, 'pinned': pinned}


@router.post('/api/typing')
async def set_typing(request: Request, user=Depends(current_user)):
    """「正在输入」心跳上报（2.4.10 第 08 项）。

    内存态：typing=true 刷新 TTL（5s 自动过期即停）；typing=false 显式停
    （发送消息/退出聊天页时调用）。🔴 不落库、不写 records、不产生通知；
    客户端 ≥3s 节流，服务端写入幂等不再加严格限流。
    """
    try:
        body = await request.json()
    except Exception:
        body = {}
    with _typing_lock:
        if body.get('typing') is False:
            _typing.pop(user['id'], None)
        else:
            _typing[user['id']] = time.time() + _TYPING_TTL
    db.wake_sse()
    return {'ok': True}


@router.post('/api/records/{rid}/like')
def like(rid: str, user=Depends(current_user)):
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user)
        if c.execute('SELECT 1 FROM likes WHERE record_id=? AND user_id=?', (rid, user['id'])).fetchone():
            c.execute('DELETE FROM likes WHERE record_id=? AND user_id=?', (rid, user['id']))
        else:
            c.execute('INSERT INTO likes VALUES (?,?)', (rid, user['id']))
            # 2.4.10 第 09 项（主人批准一行特化）：聊天点赞不发通知——
            # 对方就在聊天页（爱心回应即时可见），「喜欢了你的记录」这类
            # 文案对聊天场景违和；其余 kind 照旧。
            if row['kind'] not in db.PRIVATE and row['kind'] != 'chat':
                # 同一条记录的点赞只提醒一次：反复点赞/取消不再刷屏（dedupe 全局唯一）
                db.notice(c, 'comment', '对方喜欢了你的记录', rid, user['id'], recipient=row['author'],
                          dedupe=f'like:{rid}')
        # 2.6.0 P10：likes/comments 表没有 revision 触发器——yearbook 聚合
        # 含赞/评计数（rev_cache 键控缓存），写路径必须显式推进 content_revision
        # 失效缓存（机主口径「写路径显式失效」的同族落地）。
        db.bump_shared(c, chat_only=(row['kind'] == 'chat'))
    return {'ok': True}


class TextInput(BaseModel):
    content: str = Field(min_length=1, max_length=5000)


@router.post('/api/records/{rid}/comments')
def comment(rid: str, body: TextInput, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        cid = uid()
        c.execute('INSERT INTO comments VALUES (?,?,?,?,?)', (cid, rid, user['id'], body.content, now()))
        # 2.6.0 P10：同上——comments 无触发器，显式失效聚合缓存
        db.bump_shared(c, chat_only=(row['kind'] == 'chat'))
        if row['kind'] not in db.PRIVATE:
            # 2.8.1 明文：带评论摘录；只通知被评论的记录作者——
            # 自己评论自己的记录时 recipient 命中 actor，db.notice 自然跳过
            db.notice(c, 'comment',
                      notice_title.build_title('comment', None, comment_text=body.content),
                      rid, user['id'], recipient=row['author'])
    return {'id': cid}


@router.delete('/api/comments/{cid}')
def delete_comment(cid: str, user=Depends(current_user)):
    with connect() as c:
        if not c.execute('DELETE FROM comments WHERE id=? AND author=?', (cid, user['id'])).rowcount:
            raise HTTPException(404, '评论不存在或不是你发布的')
    return {'ok': True}


@router.post('/api/records/{rid}/answer')
def answer(rid: str, body: TextInput, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        if row['kind'] != 'question':
            raise HTTPException(422, '这不是问答')
        c.execute('INSERT INTO answers VALUES (?,?,?) ON CONFLICT(record_id,author) DO UPDATE SET content=excluded.content',
                  (rid, user['id'], body.content))
        # 2.8.1 补通知覆盖：问答回答此前完全静默。dedupe 按「记录+人+日」——
        # 首次回答必发；同日反复修改答案只提醒一次（避免边改边炸）
        day = dt.datetime.now(db.space_timezone(db.setting(c, 'space'))).date().isoformat()
        db.notice(c, 'activity',
                  notice_title.build_title('answer', None, answer_text=body.content),
                  rid, user['id'], dedupe=f'answer:{rid}:{user["id"]}:{day}')
    return {'ok': True}


@router.post('/api/records/{rid}/check')
def check(rid: str, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        if row['kind'] != 'habit':
            raise HTTPException(422, '这不是打卡目标')
        day = dt.datetime.now(db.space_timezone(db.setting(c, 'space'))).date().isoformat()
        inserted = c.execute('INSERT OR IGNORE INTO checks VALUES (?,?,?)',
                             (rid, user['id'], day)).rowcount
        # 2.8.1 补通知覆盖：打卡此前完全静默。只在**真正插入**时发（重复打卡
        # 走 IGNORE，rowcount=0，不许轰炸）；dedupe 再按「记录+人+日」兜一层，
        # 并发重复请求也只会有一条通知
        if inserted:
            db.notice(c, 'activity',
                      notice_title.build_title('check', db.body_decode(row)),
                      rid, user['id'], dedupe=f'check:{rid}:{user["id"]}:{day}')
    return {'ok': True}
