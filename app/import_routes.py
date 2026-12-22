"""聊天记录导入、预览与历史查询。"""
import datetime as dt
import io
import logging
import os
import re
import zipfile
from pathlib import Path
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, File, Form, HTTPException, Request, UploadFile

from . import db, importers
from .db import connect, dumps, now, uid
from .security import current_user, rate_limit

router = APIRouter()


# ── 聊天记录导入（微信 / QQ / 抖音）──────────────────────────

IMPORT_PLATFORMS = {'auto', 'wechat', 'qq', 'douyin'}


def read_import_file(file: UploadFile) -> bytes:
    limit = int(os.getenv('MAX_IMPORT_MB', '50')) * 1024 * 1024
    raw = file.file.read(limit + 1)
    if not raw:
        raise HTTPException(422, '文件为空')
    if len(raw) > limit:
        raise HTTPException(413, f'文件超过 {limit // 1024 // 1024}MB，请拆分后导入')
    return raw


def parse_import_file(filename, raw):
    """统一入口：zip 走带媒体解析，其余走文本解析。返回 (messages, title_hint)。"""
    if (filename or '').lower().endswith('.zip'):
        return importers.parse_zip(raw)
    return importers.parse_file(filename, raw)


def parse_import_or_fail(filename, raw):
    """解析导入文件：已知的约束违规直接给用户可操作提示，其余记录日志后给通用提示。

    不要在这里用  except Exception: 一律吞掉  ——  那样用户永远只能看到一句
    「无法识别」，而真实原因（ZIP 损坏 / 条目超限 / 编码异常）只存在于服务器的记忆里。
    """
    generic = '无法识别这个文件，请确认是微信、QQ 或抖音导出的 txt / csv / json / zip'
    try:
        return parse_import_file(filename, raw)
    except HTTPException:
        raise
    except ValueError as exc:
        message = str(exc).strip()
        if message.startswith('ZIP '):
            raise HTTPException(422, message + '，请拆分或压缩后再导入')
        raise HTTPException(422, generic)
    except zipfile.BadZipFile:
        raise HTTPException(422, 'ZIP 文件已损坏，或实际上不是压缩包，请重新导出后再试')
    except Exception:
        logging.getLogger('love.space').exception('聊天记录解析失败：%s', filename)
        raise HTTPException(422, generic)


def save_import_media(user_id, name, data: bytes):
    """把导入 zip 里的图片保存为正式媒体文件（attached=1，避免被孤儿清理）。"""
    suffix = Path(name).suffix.lower()
    mime_map = {'.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
                '.gif': 'image/gif', '.webp': 'image/webp', '.bmp': 'image/bmp'}
    mime = mime_map.get(suffix)
    if not mime:
        return None
    from PIL import Image as PILImage
    try:
        with PILImage.open(io.BytesIO(data)) as im:
            im.verify()
    except Exception:
        return None
    mid = uid()
    folder = db.media_dir('chat', mime, now())   # 导入聊天媒体定区 chat
    folder.mkdir(parents=True, exist_ok=True)
    (folder / (mid + suffix)).write_bytes(data)
    with connect() as c:
        c.execute('INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone) VALUES (?,?,?,?,?,?,?,?,?)',
                  (mid, user_id, Path(name).name[:200], mime, len(data), suffix, now(), 1, 'chat'))
        # 共享 revision 不用在这里推：imports 的 INSERT 触发器已经推过了
        # （见 db.py 的 revision_imports_insert），对端会收到 refresh 并拉到这些图
    return mid


@router.post('/api/imports/preview')
def import_preview(request: Request, file: UploadFile = File(...), user=Depends(current_user)):
    rate_limit(request, 'import', 30, 300)
    raw = read_import_file(file)
    messages, title_hint = parse_import_or_fail(file.filename, raw)
    if not messages:
        raise HTTPException(422, '没有解析到聊天记录，请确认文件里是微信、QQ 或抖音导出的对话内容')
    summary = importers.summarize(messages)
    media_count = sum(1 for m in messages if m.get('media_bytes'))
    sample = [{k: v for k, v in m.items() if not k.endswith('_bytes')} for m in messages[:5]]
    return {**summary, 'title_hint': title_hint, 'sample': sample, 'media_count': media_count}


@router.post('/api/imports')
def import_create(request: Request, file: UploadFile = File(...), platform: str = Form('auto'),
                  title: str = Form(''), me: str = Form(''), user=Depends(current_user)):
    rate_limit(request, 'import', 30, 300)
    platform = platform.strip().lower()
    if platform not in IMPORT_PLATFORMS:
        raise HTTPException(422, '不支持的平台')
    raw = read_import_file(file)
    messages, title_hint = parse_import_or_fail(file.filename, raw)
    if not messages:
        raise HTTPException(422, '没有解析到聊天记录，请确认文件里是微信、QQ 或抖音导出的对话内容')
    media_count = 0
    for m in messages:
        data = m.pop('media_bytes', None)
        if data is None:
            continue
        mid = save_import_media(user['id'], m.get('media_name', 'image.jpg'), data)
        if mid:
            m['media_id'] = mid
            media_count += 1
    summary = importers.summarize(messages)
    if platform == 'auto':
        platform = 'wechat'  # 自动识别时按微信样式展示
    title = (title.strip() or title_hint or (file.filename or '聊天记录').rsplit('.', 1)[0])[:60]
    me = me.strip()[:50]
    iid = uid()
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        # 消息按日分组须用空间时区：容器系统时区多为 UTC，直接 fromtimestamp 会把
        # 中国用户晚上 8 点前的消息归到前一天
        tz = ZoneInfo((db.setting(c, 'space') or {}).get('timezone', 'Asia/Shanghai'))
        c.execute('INSERT INTO imports VALUES (?,?,?,?,?,?,?,?,?,?)',
                  (iid, platform, title, user['id'], dumps(summary['participants']), me,
                   summary['count'], summary['start_at'], summary['end_at'], now()))
        c.executemany('INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id) VALUES (?,?,?,?,?,?,?,?)',
                      [(iid, m['sender'], m['content'], m['kind'], m['sent_at'],
                        dt.datetime.fromtimestamp(m['sent_at'], tz).date().isoformat() if m['sent_at'] else '',
                        1 if me and m['sender'] == me else 0, m.get('media_id', '')) for m in messages])
        # 对方可能正停在别的页面，靠 SSE 只能刷新出数据、说不清发生了什么，
        # 所以额外留一条提醒，让 TA 知道这份记录是谁放进去的
        db.notice(c, 'activity', f'对方导入了一份聊天记录：{title}', actor=user['id'])
    return {'id': iid, 'title': title, 'media_count': media_count, **summary}


def get_import(c, iid):
    """只校验存在性，不校验归属——聊天记录是两人共享的，另一半也必须能打开。

    author 字段保留下来只是用于在列表上显示「由谁导入」。
    """
    row = c.execute('SELECT * FROM imports WHERE id=?', (iid,)).fetchone()
    if not row:
        raise HTTPException(404, '聊天记录不存在')
    return row


@router.get('/api/imports')
def import_list(user=Depends(current_user)):
    """共享列表：不做 author 过滤，两人看到的是同一份。

    「最后一条消息」原来在 Python 里逐行查，有多少个导入批次就多打多少次库；
    现在交给相关子查询，走 import_messages(import_id, id) 索引，一次往返取全。
    """
    with connect() as c:
        return [dict(r) for r in c.execute(
            "SELECT i.*, COALESCE((SELECT m.content FROM import_messages m "
            "WHERE m.import_id=i.id ORDER BY m.id DESC LIMIT 1), '') AS last "
            "FROM imports i ORDER BY i.created DESC")]


@router.get('/api/imports/{iid}/messages')
def import_messages(iid: str, cursor: int = 0, direction: str = 'before', limit: int = 100,
                    q: str = '', day: str = '', user=Depends(current_user)):
    limit = min(max(limit, 1), 500)
    with connect() as c:
        get_import(c, iid)
        filters, params = ['import_id=?'], [iid]
        if q:
            filters.append('content LIKE ?')
            params.append(f'%{q[:100]}%')
        if day and re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
            filters.append('day=?')
            params.append(day)
        where = ' AND '.join(filters)
        if direction == 'after':
            rows = c.execute(f'SELECT * FROM import_messages WHERE {where} AND id>? ORDER BY id LIMIT ?',
                             (*params, cursor, limit + 1)).fetchall()
        elif cursor:
            rows = c.execute(f'SELECT * FROM import_messages WHERE {where} AND id<? ORDER BY id DESC LIMIT ?',
                             (*params, cursor, limit + 1)).fetchall()
            rows.reverse()
        else:
            rows = c.execute(f'SELECT * FROM import_messages WHERE {where} ORDER BY id DESC LIMIT ?',
                             (*params, limit + 1)).fetchall()
            rows.reverse()
        total = c.execute(f'SELECT count(*) FROM import_messages WHERE {where}', params).fetchone()[0]
    has_more = len(rows) > limit
    rows = rows[:limit]
    return {'messages': [dict(r) for r in rows], 'total': total, 'has_more': has_more,
            'earliest': rows[0]['id'] if rows else None, 'latest': rows[-1]['id'] if rows else None}


@router.delete('/api/imports/{iid}')
def import_delete(iid: str, user=Depends(current_user)):
    """两人共享同一份聊天记录，所以不区分是谁导入的——谁都能删。

    消息行靠 import_messages.import_id 的外键 ON DELETE CASCADE 一起清掉。
    zip 里带进来的图片会留着：它们在 media 表里是 attached=1，删掉会让对方
    刚看过的图突然 404，而孤儿清理任务也不会动它们，代价只是一点磁盘。
    """
    with connect() as c:
        get_import(c, iid)
        c.execute('DELETE FROM imports WHERE id=?', (iid,))
    return {'ok': True}
