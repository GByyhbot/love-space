"""记录查询、写入与回收站，包括记账、心愿和生理期记录。"""
import datetime as dt
import json
import math
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, Field

from . import auto_ledger, db, music_online, notice_title, period
from .channel_routes import nudge_worker
from .db import connect, dumps, now, uid
from .record_rules import clean_body, get_record
from .security import (
    current_user, open_sealed, password_hash, password_ok, personal_wish_decrypt,
    personal_wish_encrypt, rate_limit, seal_for_owner,
)
from .serializers import serialize, serialize_many

router = APIRouter()


class RecordInput(BaseModel):
    # 客户端打开编辑器时看到的原始正文。旧客户端可省略。
    base_body: dict | None = None
    kind: str
    body: dict
    client_id: str | None = Field(default=None, max_length=100)


class PersonalWishInput(BaseModel):
    title: str = Field(min_length=1, max_length=100)
    content: str = Field(min_length=1, max_length=20000)
    password: str = Field(min_length=6, max_length=128)
    client_id: str | None = Field(default=None, max_length=100)


class PersonalWishUnlockInput(BaseModel):
    password: str = Field(min_length=1, max_length=128)


@router.get('/api/records')
def records(kind: str = '', q: str = '', author: str = '', date: str = '', media_type: str = '',
            trash: bool = False, limit: int = 0, before: float = 0, before_id: str = '',
            exclude: str = '', include_album_only: bool = False, user=Depends(current_user)):
    if not math.isfinite(before):
        raise HTTPException(422, '分页参数无效')
    with connect() as c:
        # 上限 1000：首屏要把「除聊天外」的记录一次拿全（纪念日、清单、账本这些增长很慢），
        # 聊天自己有独立的 200 条窗口。原来卡在 200，聊天一多就把老纪念日挤出窗口。
        limit = min(max(limit, 0), 1000)
        clauses, params = [], []
        if trash:
            clauses.extend(['author=?', 'deleted IS NOT NULL'])
            params.append(user['id'])
        else:
            clauses.append('deleted IS NULL')
            if not kind:
                clauses.append("kind NOT IN ('diary','draft','surprise')")
        kinds = [value for value in kind.split(',') if value]
        if kinds:
            clauses.append('kind IN (' + ','.join('?' for _ in kinds) + ')')
            params.extend(kinds)
        # 传照片专属动态（album_only=true 的 post）只进相册（2.4.2）：
        # 动态列表/搜索的唯一收口在这里过滤一次，App 时光、Web 时光、
        # 站内搜索全部覆盖；回收站（trash）不过滤，删除/恢复链路照常。
        # SQLite `x IS NOT 1`：键不存在（NULL）与非 1 值都算未标记。
        # 只在可能含 post 的查询上加条件（未指定 kind 或显式含 post）。
        if not trash and not include_album_only and (not kinds or 'post' in kinds):
            clauses.append("json_extract(body,'$.album_only') IS NOT 1")
        # 独立的排除列表：比让前端把十几个类型名拼进 kind 更好读，也不会漏
        excluded = [value for value in exclude.split(',') if value]
        # 生理期在独立的 period.db 里：列表要把它并进来，前端不必知道换了库。
        # 只有 period 一种类型时直接查分库，别白跑一遍主库。
        only_period = kinds == ['period']
        merge_period = (not only_period and (not kinds or 'period' in kinds)
                        and 'period' not in excluded and not media_type)
        # 还有没搬完的旧行（迁移失败/正在迁移）时，让主库查询照旧兜住它，别返回空列表
        if only_period and not period.pending_count():
            return period.rows_for(user['id'], author=author, date=date, q=q, trash=trash,
                                   before=before, before_id=before_id, limit=limit)
        if excluded:
            clauses.append('kind NOT IN (' + ','.join('?' for _ in excluded) + ')')
            params.extend(excluded)
        if author:
            clauses.append('author=?')
            params.append(author)
        date_in_python = bool(date and (trash or any(value in db.PRIVATE for value in kinds)))
        if date and not date_in_python:
            clauses.append("json_extract(body,'$.date')=?")
            params.append(date)
        other_personal_albums = set()
        if not trash:
            for arow in c.execute("SELECT id,author,body FROM records WHERE kind='album' AND deleted IS NULL"):
                try:
                    abody = json.loads(arow['body']) if isinstance(arow['body'], str) else {}
                except Exception:
                    abody = {}
                if abody.get('lock_mode') == 'personal' and arow['author'] != user['id']:
                    other_personal_albums.add(arow['id'])
        result, cursor_time, cursor_id = [], before, before_id
        while True:
            page_clauses, page_params = list(clauses), list(params)
            if cursor_time:
                page_clauses.append('(created<? OR (created=? AND id<?))')
                page_params.extend([cursor_time, cursor_time, cursor_id])
            sql = 'SELECT * FROM records WHERE ' + ' AND '.join(page_clauses) + ' ORDER BY created DESC,id DESC LIMIT ?'
            batch_size = 500 if not limit else min(500, max(100, (limit + 1 - len(result)) * 4))
            rows = c.execute(sql, (*page_params, batch_size)).fetchall()
            if not rows:
                break
            cursor_time, cursor_id = rows[-1]['created'], rows[-1]['id']
            candidates = []
            for row in rows:
                if not trash and not db.visible(row, user['id']):
                    continue
                body = db.body_decode(row)
                if not trash and other_personal_albums and body.get('album') in other_personal_albums:
                    continue
                if date_in_python and body.get('date') != date:
                    continue
                if q:
                    searchable = str(body.get('content') or '') + str(body.get('title') or '')
                    if row['kind'] == 'chat':
                        if body.get('recalled'):
                            continue
                        reply = body.get('reply_to')
                        if isinstance(reply, dict):
                            searchable += ' ' + str(reply.get('text') or '')
                    if q.casefold() not in searchable.casefold():
                        continue
                candidates.append(row)
            items = serialize_many(c, candidates, user['id'])
            if media_type:
                items = [item for item in items if any(m['mime'].startswith(media_type + '/') for m in item['media'])]
            result.extend(items)
            if limit and len(result) > limit:
                break
            if len(rows) < batch_size:
                break
        if limit:
            result = result[:limit]
        if merge_period:
            # 分库的记录并进同一个倒序列表——前端 recordsOf('period') 照旧能拿到
            result.extend(period.rows_for(user['id'], author=author, date=date, q=q, trash=trash,
                                          before=before, before_id=before_id, limit=limit))
            result.sort(key=lambda item: (item['created'], item['id']), reverse=True)
            if limit:
                result = result[:limit]
    return result


# ── 生理期：独立库的读写入口 ────────────────────────────────────────
# 生理期在你们两个人之间没有"共享/私密"之分：谁都能记、谁都能改，
# 页面看到的也是同一份周期。这里只管"写哪个库"以及跨库副作用的顺序：
# 先提交分库，再回主库推 revision / 发通知。

def _period_touch():
    """分库写完之后回主库推进版本号：两边都要刷新。"""
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        db.bump_shared(c)


def _notice_meta(c, body):
    """给通知标题用的旁证：首个附件的 mime + 所属相册名（2.8.1）。

    只读两条轻查询，取不到一律给空值——标题构造必须容错，不许因旁证失败
    让整条记录的创建路径报错。
    """
    mime = None
    media_ids = body.get('media') or []
    if media_ids:
        row = c.execute('SELECT mime FROM media WHERE id=?', (media_ids[0],)).fetchone()
        if row:
            mime = row['mime']
    album_name = ''
    aid = body.get('album')
    if aid:
        arow = c.execute("SELECT kind, body FROM records WHERE id=? AND kind='album'", (aid,)).fetchone()
        if arow:
            album_name = notice_title.plain(db.body_decode(arow).get('title'))
    return mime, album_name


def create_period_record(body, user):
    with connect() as c:
        existing = period.find_by_client(user['id'], body.client_id)
        if existing:
            return period.serialize(existing, user['id'])
        cleaned = clean_body(c, 'period', body.body, user['id'])
    rid = uid()
    period.insert(rid, user['id'], cleaned, body.client_id)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        db.bump_shared(c)
        db.notice(c, 'activity', notice_title.build_title('period', cleaned), rid, user['id'])
    nudge_worker()
    return period.serialize(period.get(rid), user['id'])


def update_period_record(rid, body, row, user):
    if body.kind != 'period':
        raise HTTPException(422, '已发布内容不能改变可见范围，请另建记录')
    with connect() as c:
        old_body = db.body_decode(row)
        cleaned = clean_body(c, 'period', body.body, user['id'], old_body)
    period.update(rid, cleaned)
    _period_touch()
    return period.serialize(period.get(rid), user['id'])


def delete_period_record(rid, row, user):
    # period 在 SHARED_EDIT 里：谁都能删，恢复只有本人能做（回收站是按人分的）
    period.soft_delete(rid)
    _period_touch()
    return {'ok': True}


def restore_period_record(rid, row, user):
    if row['author'] != user['id']:
        raise HTTPException(404, '记录不存在')
    period.restore(rid)
    _period_touch()
    return {'ok': True}


@router.post('/api/records')
def create_record(body: RecordInput, user=Depends(current_user)):
    if body.kind == 'period':
        return create_period_record(body, user)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        author_id = user['id']
        if body.client_id:
            existing = c.execute('SELECT * FROM records WHERE author=? AND client_id=?', (author_id, body.client_id)).fetchone()
            if existing:
                return serialize(c, existing, user['id'])
        cleaned = clean_body(c, body.kind, body.body, user['id'])
        rid = uid()
        timestamp = now()
        c.execute('INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)',
                  (rid, body.kind, author_id, db.body_encode(body.kind, rid, cleaned), timestamp, timestamp,
                   timestamp if body.kind not in db.PRIVATE else None, body.client_id))
        if body.kind not in db.PRIVATE and not (body.kind == 'ledger' and cleaned.get('scope') == 'personal'):
            event = 'chat' if body.kind == 'chat' else ('note' if body.kind == 'note' else 'activity')
            if body.kind == 'chat':
                # 红线：聊天不解密，标题恒不带内容
                title = ('TA 邀请你一起看视频，快来' if cleaned.get('watch_invite')
                         else '收到一条新消息')
            else:
                n_mime, n_album = _notice_meta(c, cleaned)
                title = notice_title.build_title(body.kind, cleaned,
                                                 first_media_mime=n_mime, album_name=n_album)
            db.notice(c, event, title, rid, user['id'])
            # 新通知已入队：立即唤醒后台投递循环，推送不再等下一个轮询周期
            nudge_worker()
        res = serialize(c, c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone(), user['id'])
    # 使用在线音乐（加入歌单 / 聊天发歌 / 动态配乐）后自动下载到音乐库并回填 mid
    if body.kind in {'music', 'chat', 'post'} and isinstance(cleaned.get('song'), dict):
        music_online.schedule_auto_download(
            owner_id=user['id'],
            target_record_id=rid,
            record_kind=body.kind,
            song=cleaned['song'],
        )
    return res


class AutoLedgerInput(BaseModel):
    amount: float = Field(ge=0, le=100000000)
    category: str = Field(default='', max_length=32)
    date: str = Field(default='', max_length=16)
    content: str = Field(default='', max_length=20000)
    order_no: str = Field(default='', max_length=100)
    merchant: str = Field(default='', max_length=120)
    item_name: str = Field(default='', max_length=200)
    source_app: str = Field(default='', max_length=64)
    pay_mode: str = Field(default='normal', max_length=32)
    daifu_role: str = Field(default='', max_length=32)
    scope: str = Field(default='personal', max_length=16)
    occurred_at: float | None = None
    client_id: str | None = Field(default=None, max_length=100)


class AutoLedgerParseInput(BaseModel):
    text: str = Field(min_length=1, max_length=20000)
    source_app: str = Field(default='', max_length=64)


@router.post('/api/ledger/parse')
def parse_auto_ledger(body: AutoLedgerParseInput, user=Depends(current_user)):
    """解析账单/屏幕文本/代付消息，返回结构化消费字段与建议分类。"""
    with connect() as c:
        tz = db.space_timezone(db.setting(c, 'space'))
    return auto_ledger.parse_bill_text(body.text, source_app=body.source_app, tz=tz)


@router.post('/api/ledger/auto')
def create_auto_ledger(body: AutoLedgerInput, user=Depends(current_user)):
    """自动记账入账端点：内置三层防重（订单号 / 指纹 / 短时间窗）与信息自动补全。"""
    with connect() as c:
        tz = db.space_timezone(db.setting(c, 'space'))
    today_str = dt.datetime.now(tz).date().isoformat()
    date_str = body.date.strip() or today_str
    try:
        dt.date.fromisoformat(date_str)
    except ValueError:
        raise HTTPException(422, '日期格式不正确')

    amount = round(float(body.amount), 2)
    norm_order = auto_ledger.normalize_order_no(body.order_no)
    pay_mode = (body.pay_mode or 'normal').strip().lower()
    if pay_mode not in auto_ledger.PAY_MODES:
        pay_mode = 'normal'
    daifu_role = (body.daifu_role or '').strip().lower()
    if daifu_role not in {'payer', 'requester'}:
        daifu_role = ''
    scope = 'personal' if (body.scope or '').strip().lower() == 'personal' else 'shared'
    merchant = (body.merchant or '').strip()[:120]
    item_name = (body.item_name or '').strip()[:200]
    category = (body.category or '').strip()
    if category not in auto_ledger.LEDGER_CATEGORIES:
        category = auto_ledger.infer_category(f'{merchant} {item_name} {body.content}', pay_mode=pay_mode)
    content = auto_ledger.build_ledger_content(
        merchant=merchant,
        item_name=item_name,
        pay_mode=pay_mode,
        daifu_role=daifu_role,
        order_no=norm_order,
        fallback_content=body.content,
    )
    dedup_key = auto_ledger.make_dedup_key(
        date_str=date_str,
        amount=amount,
        order_no=norm_order,
        merchant=merchant,
        item_name=item_name,
        pay_mode=pay_mode,
    )

    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        author_id = user['id']
        if body.client_id:
            existing = c.execute('SELECT * FROM records WHERE author=? AND client_id=?', (author_id, body.client_id)).fetchone()
            if existing:
                return {'duplicate': True, 'reason': 'client_id', 'enriched': False,
                        'record': serialize(c, existing, user['id'])}
        dup_row, reason = auto_ledger.find_duplicate_ledger(
            c,
            amount=amount,
            date_str=date_str,
            order_no=norm_order,
            dedup_key=dedup_key,
            merchant=merchant,
            item_name=item_name,
            pay_mode=pay_mode,
            occurred_at=body.occurred_at,
            author_id=author_id,
            scope=scope,
        )
        if dup_row is not None:
            enriched = auto_ledger.enrich_existing_ledger(
                c,
                dup_row,
                order_no=norm_order,
                merchant=merchant,
                item_name=item_name,
                pay_mode=pay_mode,
                daifu_role=daifu_role,
                dedup_key=dedup_key,
            )
            refreshed = c.execute('SELECT * FROM records WHERE id=?', (dup_row['id'],)).fetchone()
            return {'duplicate': True, 'reason': reason, 'enriched': enriched,
                    'record': serialize(c, refreshed, user['id'])}

        raw_body = {
            'amount': amount,
            'category': category,
            'date': date_str,
            'content': content,
            'order_no': norm_order,
            'merchant': merchant,
            'item_name': item_name,
            'source_app': (body.source_app or '').strip().lower()[:64],
            'pay_mode': pay_mode,
            'daifu_role': daifu_role,
            'auto_captured': True,
            'dedup_key': dedup_key,
            'scope': scope,
        }
        cleaned = clean_body(c, 'ledger', raw_body, author_id)
        rid = uid()
        timestamp = now()
        c.execute('INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)',
                  (rid, 'ledger', author_id, db.body_encode('ledger', rid, cleaned),
                   timestamp, timestamp, timestamp, body.client_id))
        if scope == 'shared':
            title = notice_title.build_title('ledger', cleaned)
            db.notice(c, 'activity', title, rid, author_id)
            nudge_worker()
        created_row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
        return {'duplicate': False, 'reason': '', 'enriched': False,
                'record': serialize(c, created_row, user['id'])}


@router.post('/api/personal-wishes')
def create_personal_wish(body: PersonalWishInput, user=Depends(current_user)):
    title, content = body.title.strip(), body.content.strip()
    if not title or not content or not body.password.strip():
        raise HTTPException(422, '请填写心愿名称、具体内容和独立密码')
    with connect() as c:
        if body.client_id:
            existing = c.execute('SELECT * FROM records WHERE author=? AND client_id=?',
                                 (user['id'], body.client_id)).fetchone()
            if existing:
                if existing['kind'] != 'personal_wish':
                    raise HTTPException(409, '请求标识已被其他记录使用，请重新提交')
                return serialize(c, existing, user['id'])
        # Each wish in the shared space must have its own password, including the partner's wishes.
        for row in c.execute("SELECT body FROM records WHERE kind='personal_wish'").fetchall():
            existing = json.loads(row['body']).get('password_hash')
            if existing and password_ok(body.password, existing):
                raise HTTPException(422, '这个密码已经用于另一条个人心愿，请为每条心愿设置不同密码')
        encoded_password = password_hash(body.password, 6)
        rid, timestamp = uid(), now()
        # sealed：凭密码解密（对方凭密码首次解锁用）；owner_sealed：服务端主密钥封存的副本，作者回看不必再输密码
        stored = {'title': title, 'sealed': personal_wish_encrypt(body.password, content),
                  'owner_sealed': seal_for_owner(content), 'password_hash': encoded_password}
        c.execute('INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)',
                  (rid, 'personal_wish', user['id'], dumps(stored), timestamp, timestamp, timestamp, body.client_id))
        db.notice(c, 'activity', '对方许下了一份个人心愿', rid, user['id'])
        return serialize(c, c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone(), user['id'])


@router.post('/api/personal-wishes/{rid}/unlock')
def unlock_personal_wish(rid: str, body: PersonalWishUnlockInput, request: Request, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        if row['kind'] != 'personal_wish':
            raise HTTPException(404, '心愿不存在')
        stored = json.loads(row['body'])
        author = row['author'] == user['id']
        readers = stored.get('readers_sealed') or {}
        # 作者本人、以及已经解锁过的一方，都不必再输密码
        if author and stored.get('owner_sealed'):
            return {'content': open_sealed(stored['owner_sealed'])}
        if user['id'] in readers:
            return {'content': open_sealed(readers[user['id']])}
        # 只有密码错误才计入限流；正确密码不该被拦截。key 带上用户，避免两人共用出口 IP 时挤占同一配额
        if not password_ok(body.password, stored.get('password_hash', '')):
            rate_limit(request, 'personal-wish-unlock:%s:%s' % (rid, user['id']))
            raise HTTPException(403, '密码不正确，请向心愿本人确认')
        content = personal_wish_decrypt(body.password, stored.get('sealed', {}))
        # 解锁一次后永久可见：为这一方留一份主密钥封存的副本（旧心愿由作者凭密码补一份，之后同样免密）
        if author:
            stored['owner_sealed'] = seal_for_owner(content)
        else:
            readers[user['id']] = seal_for_owner(content)
            stored['readers_sealed'] = readers
            unlocked_by = stored.get('unlocked_by') or []
            if user['id'] not in unlocked_by:
                unlocked_by.append(user['id'])
            stored['unlocked_by'] = unlocked_by
        c.execute('UPDATE records SET body=? WHERE id=?', (dumps(stored), rid))
        return {'content': content}


@router.get('/api/records/{rid}')
def record_detail(rid: str, user=Depends(current_user)):
    with connect() as c:
        if c.execute('SELECT 1 FROM records WHERE id=?', (rid,)).fetchone():
            return serialize(c, get_record(c, rid, user), user['id'])
    prow = period.get(rid)
    if not prow:
        raise HTTPException(404, '记录不存在')
    return period.serialize(prow, user['id'])


def _merge_edit(base, proposed, current):
    """在写锁下做三方合并。列表和嵌套对象整体比较，删除与置空分别处理。"""
    if base is None or base == current:
        return proposed
    merged = current.copy()
    missing = object()
    for key in base.keys() | proposed.keys():
        previous = base.get(key, missing)
        value = proposed.get(key, missing)
        if previous == value:
            continue
        latest = current.get(key, missing)
        if latest != previous and latest != value:
            raise HTTPException(409, '对方也修改了同一项，请保留你的修改，刷新后核对再保存')
        if value is missing:
            merged.pop(key, None)
        else:
            merged[key] = value
    return merged


@router.put('/api/records/{rid}')
def update_record(rid: str, body: RecordInput, user=Depends(current_user)):
    prow = period.get(rid)
    if prow:
        return update_period_record(rid, body, prow, user)
    with connect() as c:
        # 先读后写（读记录 → 读其他记录判断附件引用 → 写）：不先拿写锁，
        # 锁升级时会直接 SQLITE_BUSY 而不是等待
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user, True)
        if body.kind != row['kind'] and not (row['kind'] == 'draft' and body.kind in {'post', 'diary', 'surprise'}):
            raise HTTPException(422, '已发布内容不能改变可见范围，请另建记录')
        old_body = db.body_decode(row)
        proposed = body.body
        if body.kind == row['kind'] and body.kind != 'trip':
            proposed = _merge_edit(body.base_body, proposed, old_body)
        cleaned = clean_body(c, body.kind, proposed, user['id'], old_body)
        if body.kind == 'period' and row['author'] != user['id']:
            # 另一半可以帮忙改内容（她说难受的时候你替她补一条症状），
            # 但「共享给 TA」是隐私开关，只能由记录本人改。
            cleaned['shared'] = old_body.get('shared', True)
        if body.kind == 'album' and row['author'] != user['id']:
            if old_body.get('lock_mode') in {'shared', 'personal'} and cleaned.get('lock_mode') != old_body.get('lock_mode'):
                raise HTTPException(403, '只有相册创建者可以修改加密保护模式')
        publish = now() if row['kind'] == 'draft' and body.kind == 'post' else row['published']
        c.execute('UPDATE records SET kind=?,body=?,updated=?,published=? WHERE id=?',
                  (body.kind, db.body_encode(body.kind, rid, cleaned), now(), publish, rid))
        # 编辑后失去引用的附件回到"未使用"状态，交由孤儿清理及时回收
        for mid in old_body.get('media', []):
            if mid in cleaned.get('media', []):
                continue
            still_used = any(mid in db.body_decode(other).get('media', [])
                             for other in c.execute('SELECT id,kind,body FROM records WHERE id<>?', (rid,)))
            if not still_used:
                c.execute('UPDATE media SET attached=0 WHERE id=?', (mid,))
        if row['kind'] == 'draft' and body.kind == 'post':
            # 草稿发布：与新建动态同口径（2.8.1 明文标题）
            pub_mime, pub_album = _notice_meta(c, cleaned)
            db.notice(c, 'activity',
                      notice_title.build_title('post', cleaned,
                                                first_media_mime=pub_mime, album_name=pub_album),
                      rid, user['id'])
        res = serialize(c, c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone(), user['id'])
    # 使用在线音乐（加入歌单 / 聊天发歌 / 动态配乐）后自动下载到音乐库并回填 mid
    if body.kind in {'music', 'chat', 'post'} and isinstance(cleaned.get('song'), dict):
        music_online.schedule_auto_download(
            owner_id=user['id'],
            target_record_id=rid,
            record_kind=body.kind,
            song=cleaned['song'],
        )
    return res


@router.delete('/api/trips/{rid}/revisions/{revision}')
def delete_trip_revision(rid: str, revision: int, user=Depends(current_user)):
    # 独立路径让旧服务端明确拒绝，避免忽略新参数后执行无条件删除。
    return _delete_record(rid, user, revision)


@router.delete('/api/records/{rid}')
def delete_record(rid: str, user=Depends(current_user)):
    prow = period.get(rid)
    if prow:
        return delete_period_record(rid, prow, user)
    return _delete_record(rid, user)


def _delete_record(rid, user, trip_revision=None):
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')  # 版本检查和移入回收站必须在同一写事务
        row = get_record(c, rid, user, True)
        if trip_revision is not None:
            if row['kind'] != 'trip':
                raise HTTPException(404, '旅记不存在')
            if trip_revision < 1 or db.body_decode(row).get('revision') != trip_revision:
                raise HTTPException(409, '对方或其他设备已更新旅记，请刷新核对后再删除')
        if row['kind'] == 'music' and row['author'] != user['id']:
            raise HTTPException(403, '只有添加者可以删除歌曲')
        c.execute('UPDATE records SET deleted=?,updated=? WHERE id=?', (now(), now(), rid))
        if row['kind'] == 'album':
            album_body = db.body_decode(row)
            is_personal_album = album_body.get('lock_mode') == 'personal'
            del_ts = now()
            for item in c.execute("SELECT id,kind,body FROM records WHERE deleted IS NULL AND kind NOT IN ('diary','draft','surprise')").fetchall():
                data = db.body_decode(item)
                if data.get('album') == rid:
                    if is_personal_album:
                        # 删除个人私密相册时一并软删旗下动态进作者回收站，避免清除 album 字段后意外向伴侣公开
                        c.execute('UPDATE records SET deleted=?,updated=? WHERE id=?', (del_ts, del_ts, item['id']))
                    else:
                        data['album'] = ''
                        c.execute('UPDATE records SET body=? WHERE id=?',
                                  (db.body_encode(item['kind'], item['id'], data), item['id']))
    return {'ok': True}


@router.post('/api/records/{rid}/restore')
def restore_record(rid: str, user=Depends(current_user)):
    prow = period.get(rid, include_deleted=True)
    if prow:
        return restore_period_record(rid, prow, user)
    with connect() as c:
        # 和相册删除共用写事务，不能在检查归属后被并发删除。
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user, include_deleted=True)
        if row['kind'] == 'post' and row['deleted']:
            album_id = db.body_decode(row).get('album')
            if album_id:
                parent = c.execute(
                    "SELECT * FROM records WHERE kind='album' AND id=?", (album_id,)
                ).fetchone()
                if not parent:
                    raise HTTPException(409, '原相册不存在，无法确认隐私设置，已保留在回收站')
                if parent['deleted'] and db.body_decode(parent).get('lock_mode') == 'personal':
                    raise HTTPException(409, '请先恢复个人私密相册，再恢复其中的内容')
        c.execute('UPDATE records SET deleted=NULL,updated=? WHERE id=?', (now(), rid))
    return {'ok': True}


def _find_shared_mids_excluding(c, rid, mids: set[str]) -> set[str]:
    """一次扫描判定 mids 中除记录 rid 外仍被引用的媒体集合（O(N) 替代 O(M*N)）。"""
    if not mids:
        return set()
    shared: set[str] = set()
    ph = ','.join('?' * len(db.PRIVATE))
    for row in c.execute(f'SELECT id,body FROM records WHERE kind NOT IN ({ph}) AND id!=?', (*db.PRIVATE, rid)):
        parsed = json.loads(row['body'])
        for m in parsed.get('media', []):
            if m in mids:
                shared.add(m)
        song = parsed.get('song')
        if isinstance(song, dict) and song.get('mid') in mids:
            shared.add(song['mid'])
        if len(shared) == len(mids):
            return shared
    for row in c.execute(f'SELECT id,kind,body FROM records WHERE kind IN ({ph}) AND id!=?', (*db.PRIVATE, rid)):
        body = db.body_decode(row)
        for m in body.get('media', []):
            if m in mids:
                shared.add(m)
        song = body.get('song')
        if isinstance(song, dict) and song.get('mid') in mids:
            shared.add(song['mid'])
        if len(shared) == len(mids):
            return shared
    space = db.setting(c, 'space', {})
    setting_mids = set(
        [space.get('cover'), space.get('chat_bg_media')]
        + db.chat_bg_media_ids(space)
        + list(db.pose_ai_media_ids(c))
    )
    shared |= (mids & setting_mids)
    remaining = list(mids - shared)
    if remaining:
        marks = ','.join('?' * len(remaining))
        for r in c.execute(f'SELECT avatar FROM users WHERE avatar IN ({marks})', remaining):
            shared.add(r['avatar'])
    remaining = list(mids - shared)
    if remaining:
        marks = ','.join('?' * len(remaining))
        for r in c.execute(f'SELECT media_id FROM import_messages WHERE media_id IN ({marks})', remaining):
            shared.add(r['media_id'])
    return shared


def _other_refs_excluding(c, rid, mid):
    """除记录 rid 外，mid 是否还被别人引用（精确判定，含 song.mid 与各设置）。"""
    return mid in _find_shared_mids_excluding(c, rid, {mid})


@router.post('/api/records/{rid}/purge')
def purge_record(rid: str, user=Depends(current_user)):
    """手动彻底删除（2.4.11）：仅作者本人、仅已在回收站（两步制，活记录 4xx）。

    · 主库裸 DELETE 让 SQLite 按 FK 级联 likes/comments/answers/checks——与旧
      cleanup 30 天自动 purge 的级联语义完全一致（不碰 notices / media）；
    · 独占媒体（除待删记录外无任何引用）同步删行 + 删文件（原图/preview/poster），
      共享媒体一律保留；
    · period 按作者 + deleted 校验硬删单条（无子表、无媒体引用）。
    """
    prow = period.get(rid, include_deleted=True)
    if prow:
        if prow['author'] != user['id'] or not prow['deleted']:
            raise HTTPException(404, '记录不存在')
        if not period.purge_one(rid, user['id']):
            raise HTTPException(404, '记录不存在')
        return {'ok': True}
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
        if not row or row['author'] != user['id'] or not row['deleted']:
            raise HTTPException(404, '记录不存在')
        if row['kind'] == 'album' and db.body_decode(row).get('lock_mode') == 'personal':
            # 保留子记录恢复所需的隐私归属，不能留下无相册可恢复的私密内容。
            linked = c.execute(
                "SELECT 1 FROM records WHERE kind='post' AND json_extract(body, '$.album')=? LIMIT 1",
                (rid,),
            ).fetchone()
            if linked:
                raise HTTPException(409, '私密相册仍有关联内容，请先恢复相册或处理回收站中的内容')
        own = set(db.media_ids(db.body_decode(row)))
        shared = _find_shared_mids_excluding(c, rid, own)
        for mid in own - shared:
            db.purge_media_files(c, mid)
        c.execute('DELETE FROM records WHERE id=?', (rid,))  # FK 级联四张关联表
    return {'ok': True}
