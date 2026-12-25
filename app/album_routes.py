"""相册查询、地图聚合、重复检查和相册锁。"""
import base64
import hashlib
import hmac
import json
import math
import re
import secrets

from fastapi import APIRouter, Body, Depends, HTTPException, Request

from . import db, exif_meta, rev_cache
from .db import connect
from .security import current_user, rate_limit

router = APIRouter()


def _album_lock_sets(c, user_id: str = '') -> tuple[set[str], set[str]]:
    """返回 (所有加密相册 id 集合, 对当前用户不可见的伴侣个人私密相册 id 集合)。"""
    locked_albums: set[str] = set()
    other_personal: set[str] = set()
    for arow in c.execute("SELECT id,author,body FROM records WHERE kind='album' AND deleted IS NULL"):
        try:
            abody = json.loads(arow['body']) if isinstance(arow['body'], str) else {}
        except Exception:
            abody = {}
        mode = abody.get('lock_mode')
        if mode in {'shared', 'personal'}:
            locked_albums.add(arow['id'])
            if mode == 'personal' and user_id and arow['author'] != user_id:
                other_personal.add(arow['id'])
    return locked_albums, other_personal


def _photo_candidates(c, album: str = '', include_gps: bool = False, user_id: str = '') -> list[dict]:
    """相册候选集：记录引用 → 媒体行，同 mid 只留首次出现（归属口径不变）。

    加密相册规则：
    · 未指定 album（全部照片 / 按时间 / 照片地图）时，彻底隐藏所有加密相册（shared / personal）内的照片；
    · 指定 album 时，若为伴侣的个人私密相册直接返回空列表。
    """
    locked_albums, other_personal = _album_lock_sets(c, user_id)
    if album and album in other_personal:
        return []
    refs = []  # [(mid, record_id, date, caption)]，按记录时间倒序，同一媒体只留首次出现
    seen = set()
    for row in c.execute("SELECT id,body FROM records WHERE kind='post' AND deleted IS NULL ORDER BY created DESC"):
        body = json.loads(row['body'])
        post_album = body.get('album') or ''
        if album:
            if post_album != album:
                continue
        elif post_album and post_album in locked_albums:
            continue
        for mid in body.get('media', []):
            if mid in seen:
                continue
            seen.add(mid)
            refs.append((mid, row['id'], body.get('date', ''), body.get('content', '')))
    if not refs:
        return []
    media_map = {}
    ids = [ref[0] for ref in refs]
    for start in range(0, len(ids), 500):  # SQLite 变量上限 999，分块
        chunk = ids[start:start + 500]
        placeholders = ','.join('?' for _ in chunk)
        for m in c.execute(
                f"SELECT id,name,mime,owner,status,preview,created,taken_at,gps_lat,gps_lng "
                f"FROM media WHERE id IN ({placeholders}) AND mime LIKE 'image/%'", chunk):
            media_map[m['id']] = dict(m)
    out = []
    for mid, record_id, date, caption in refs:
        media = media_map.get(mid)
        if not media:
            continue
        item = {
            **{k: media[k] for k in ('id', 'name', 'mime', 'owner', 'status', 'preview')},
            'record_id': record_id,
            'date': date,
            'caption': caption,
            'created': float(media['created'] or 0.0),
            'taken_at': media['taken_at'],
            'has_gps': media['gps_lat'] is not None and media['gps_lng'] is not None,
        }
        if include_gps:  # 仅 map 聚合用；带下划线=私有键，photos 出口不带
            item['_gps_lat'] = media['gps_lat']
            item['_gps_lng'] = media['gps_lng']
        out.append(item)
    return out


def _cached_photo_candidates(c, album: str = '', include_gps: bool = False, user_id: str = '') -> list[dict]:
    """按 overview_revision + user_revisions 缓存相册候选列表（返回浅拷贝避免原地排序污染）。"""
    if not user_id:
        # 兼容未传 user 的单测（其 monkeypatch _photo_candidates 往往不收 user_id 参数）
        return list(_photo_candidates(c, album, include_gps=include_gps))
    row = c.execute('SELECT COALESCE(SUM(value), 0) FROM user_revisions').fetchone()
    media_rev = int(row[0]) if row else 0
    key = ('photo_candidates', str(db.DATA), user_id, album, include_gps, media_rev)
    return list(rev_cache.cached(
        key,
        lambda: _photo_candidates(c, album, include_gps=include_gps, user_id=user_id),
    ))


def _photo_sort_key(item: dict, sort: str):
    """全序键（规格 §2.1，逐字实现；降序即返回负值后的元组）。"""
    if sort == 'taken':
        has_taken = 1 if item['taken_at'] is not None else 0
        taken = item['taken_at'] if item['taken_at'] is not None else -1.0
        return (-has_taken, -taken, -item['created'], item['id'])
    return (-item['created'], item['id'])


def _encode_cursor(sort: str, item: dict) -> str:
    payload = {
        's': sort,
        'ht': 1 if item['taken_at'] is not None else 0,
        't': item['taken_at'],
        'c': item['created'],
        'id': item['id'],
    }
    raw = json.dumps(payload, separators=(',', ':')).encode()
    return base64.urlsafe_b64encode(raw).decode().rstrip('=')


def _decode_cursor(cursor: str) -> dict | None:
    try:
        pad = '=' * (-len(cursor) % 4)
        obj = json.loads(base64.urlsafe_b64decode(cursor + pad).decode())
        if not isinstance(obj, dict):
            return None
        c_val = float(obj.get('c') or 0.0)
        if not math.isfinite(c_val):
            return None
        if obj.get('ht') is not None:
            int(obj['ht'])
        if obj.get('t') is not None and not math.isfinite(float(obj['t'])):
            return None
        return obj
    except Exception:
        return None


def _after_cursor(item: dict, sort: str, cur: dict) -> bool:
    """item 是否严格排在游标之后（即下一页该取的那一侧）。规格 §2.1 三段判定。"""
    cur_id = str(cur.get('id') or '')
    cur_c = float(cur.get('c') or 0.0)
    if sort != 'taken':
        return (-item['created'], item['id']) > (-cur_c, cur_id)
    item_ht = 1 if item['taken_at'] is not None else 0
    cur_ht = int(cur.get('ht') or 0)
    if cur_ht == 1:
        cur_t = float(cur.get('t') if cur.get('t') is not None else -1.0)
        if item_ht == 1:
            item_t = float(item['taken_at'])
            return (-item_t, -item['created'], item['id']) > (-cur_t, -cur_c, cur_id)
        return True  # 有时间照片翻完，进入无时间区间
    if item_ht == 1:
        return False
    return (-item['created'], item['id']) > (-cur_c, cur_id)


@router.post('/api/photos/duplicates')
def duplicate_photos(body: dict, user=Depends(current_user)):
    # 只比较普通相册内可见的照片。不返回原图、文件名、相册或未请求的摘要。
    files = body.get('files')
    if not isinstance(files, list) or not 1 <= len(files) <= 100:
        raise HTTPException(422, '请提供需要检查的照片')
    wanted = {}
    for item in files:
        if (not isinstance(item, dict) or type(item.get('size')) is not int or item['size'] <= 0
                or not isinstance(item.get('digest'), str)
                or not re.fullmatch('[0-9a-f]{64}', item['digest'])):
            raise HTTPException(422, '照片校验信息不完整')
        wanted.setdefault(item['size'], set()).add(item['digest'])
    with connect() as c:
        visible = {item['id'] for item in _photo_candidates(c, user_id=user['id'])}
        args = ','.join('?' for _ in wanted)
        rows = [row for row in c.execute(f'SELECT * FROM media WHERE size IN ({args})', tuple(wanted))
                if row['id'] in visible]
    found = set()
    budget = 512 * 1024**2
    complete = True
    for row in rows:
        targets = wanted[row['size']] - found
        if not targets:
            continue
        if row['size'] > budget:
            complete = False
            continue
        budget -= row['size']
        try:
            with db.original_path(row).open('rb') as src:
                h = hashlib.sha256()
                for block in iter(lambda: src.read(1024 * 1024), b''):
                    h.update(block)
        except OSError:
            complete = False
            continue
        if h.hexdigest() in targets:
            found.add(h.hexdigest())
    return {'duplicates': sorted(found), 'complete': complete}


@router.get('/api/photos')
def photos(album: str = '', sort: str = 'upload', limit: int = 0, cursor: str = '',
           user=Depends(current_user)):
    """相册汇总：先收集记录里的媒体引用，再批量取媒体，消除逐张查询的 N+1。

    2.9.2 起支持 `sort=upload|taken` 与游标分页（`paged=1` 形态）：
    · limit=0（默认）保持**老行为**——直接返回 List，老 App / 老单测零破坏；
    · limit=1..200 返回 {items, next_cursor, has_more, total}；
    · 排序在**全量候选集**上统一做后再按游标切片，绝不允许按页各自排。
    """
    if sort not in ('upload', 'taken'):
        raise HTTPException(422, 'sort 只支持 upload / taken')
    limit = max(0, min(200, limit))
    uid_val = user['id'] if isinstance(user, dict) else ''
    with connect() as c:
        items = _cached_photo_candidates(c, album, user_id=uid_val) if uid_val else _cached_photo_candidates(c, album)
    if not items:
        return [] if limit == 0 else {'items': [], 'next_cursor': None, 'has_more': False, 'total': 0}
    items.sort(key=lambda it: _photo_sort_key(it, sort))
    if limit == 0:
        return items  # 老调用：全量 List，字段只增不改
    total_all = len(items)  # total 是全量候选总数（游标过滤前），供前端显示
    cur = None
    if cursor:
        cur = _decode_cursor(cursor)
        if cur is None:
            raise HTTPException(422, '游标格式无效')
    if cur is not None:
        cur_sort = cur.get('s')
        if cur_sort and cur_sort != sort:
            raise HTTPException(422, 'cursor 与 sort 不匹配')
        items = [it for it in items if _after_cursor(it, sort, cur)]
    page = items[:limit]
    has_more = len(items) > limit
    next_cursor = _encode_cursor(sort, page[-1]) if has_more and page else None
    return {
        'items': page,
        'next_cursor': next_cursor,
        'has_more': has_more,
        'total': total_all,
    }


@router.get('/api/photos/map')
def photos_map(min_lat: float | None = None, max_lat: float | None = None,
               min_lng: float | None = None, max_lng: float | None = None,
               zoom: float = 4.0, album: str = '', user=Depends(current_user)):
    """图片地图：服务端网格聚合（B1 + 补令一裁定）。

    · 数据范围同 /api/photos（记录引用、未删、去重、仅 image），并强制双 GPS 非空——
      无 GPS 的图永不进返回集，不用轨迹/上传位置冒充；
    · 库里存 WGS-84，**只在这里转一次 GCJ-02**（境外原样），再用 GCJ-02 bbox 过滤；
    · 聚合网格 cell_deg = 360 / 2**zoom * 0.14；zoom >= 16 时只合并 15m 内重叠点；
    · 簇位置严格锚定在封面照片（members[0]，按拍摄时间最新）的真实 GCJ-02 坐标，
      禁止使用算术平均质心或网格几何中心，彻底消除跨公里偏差。
    """
    for val in (zoom, min_lat, max_lat, min_lng, max_lng):
        if val is not None and not math.isfinite(val):
            raise HTTPException(422, '地图参数无效')
    zoom = max(1.0, min(20.0, float(zoom)))
    uid_val = user['id'] if isinstance(user, dict) else ''
    with connect() as c:
        items = (
            _cached_photo_candidates(c, album, include_gps=True, user_id=uid_val)
            if uid_val
            else _cached_photo_candidates(c, album, include_gps=True)
        )
    with_gps = []
    for it in items:
        lat, lng = it.get('_gps_lat'), it.get('_gps_lng')
        if lat is None or lng is None:
            continue
        gcj_lat, gcj_lng = exif_meta.wgs84_to_gcj02(float(lat), float(lng))
        if min_lat is not None and gcj_lat < min_lat:
            continue
        if max_lat is not None and gcj_lat > max_lat:
            continue
        if min_lng is not None and gcj_lng < min_lng:
            continue
        if max_lng is not None and gcj_lng > max_lng:
            continue
        with_gps.append({'id': it['id'], 'lat': gcj_lat, 'lng': gcj_lng,
                         'taken_at': it['taken_at'], 'created': it['created']})
    total = len(with_gps)
    if not with_gps:
        return {'coord_sys': 'gcj02', 'total_with_gps': 0, 'bounds': None, 'clusters': []}

    lats = [p_['lat'] for p_ in with_gps]
    lngs = [p_['lng'] for p_ in with_gps]
    bounds = {'min_lat': min(lats), 'max_lat': max(lats),
              'min_lng': min(lngs), 'max_lng': max(lngs)}
    cell = 360.0 / (2 ** zoom) * 0.14
    groups: dict[tuple, list[dict]] = {}
    if zoom >= 16:
        # 近逐点：只合并 15 m 内重叠点（按 taken/created 倒序贪心归并）
        with_gps.sort(key=lambda x: (-(x['taken_at'] or -1), -x['created'], x['id']))
        for p_ in with_gps:
            placed = False
            for key, members in groups.items():
                head = members[0]
                if _haversine_m(head['lat'], head['lng'], p_['lat'], p_['lng']) <= 15.0:
                    members.append(p_)
                    placed = True
                    break
            if not placed:
                groups[(p_['id'],)] = [p_]
    else:
        for p_ in with_gps:
            key = (int(p_['lat'] // cell), int(p_['lng'] // cell))
            groups.setdefault(key, []).append(p_)

    clusters = []
    for key, members in groups.items():
        members.sort(key=lambda x: (-(x['taken_at'] or -1), -x['created'], x['id']))
        c_lat = members[0]['lat']
        c_lng = members[0]['lng']
        cid = f'g_{key[0]}_{key[1]}' if len(key) == 2 else f'p_{key[0]}'
        clusters.append({
            'id': cid,
            'lat': c_lat,
            'lng': c_lng,
            'count': len(members),
            'cover_id': members[0]['id'],
            'photo_ids': [m['id'] for m in members],
        })
    clusters.sort(key=lambda c_: (-c_['count'], c_['id']))
    return {'coord_sys': 'gcj02', 'total_with_gps': total, 'bounds': bounds, 'clusters': clusters}


def _haversine_m(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = p2 - p1
    dl = math.radians(lng2 - lng1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(a)))


@router.post('/api/photos/by-ids')
def photos_by_ids(body: dict = Body(default=...), user=Depends(current_user)):
    """簇详情取图：按拍摄时间新→旧（无时间按上传新→旧）返回，直接喂现有查看器。"""
    ids = body.get('ids') or []
    if not isinstance(ids, list):
        raise HTTPException(422, 'ids 必须是数组')
    ids = [str(i) for i in ids][:500]
    if not ids:
        return []
    uid_val = user['id'] if isinstance(user, dict) else ''
    with connect() as c:
        items = _photo_candidates(c, '', user_id=uid_val) if uid_val else _photo_candidates(c, '')
    index = {it['id']: it for it in items}
    picked = [index[i] for i in ids if i in index]
    picked.sort(key=lambda it: (
        -(1 if it['taken_at'] is not None else 0),
        -(it['taken_at'] if it['taken_at'] is not None else -1.0),
        -it['created'], it['id']))
    return picked


def _album_lock_hash(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac('sha256', password.encode('utf-8'), salt, 200_000)
    return f'pbkdf2_sha256$200000${salt.hex()}${dk.hex()}'


def _album_lock_verify_hash(password: str, stored: str) -> bool:
    try:
        scheme, iters, salt_hex, dk_hex = stored.split('$', 3)
        if scheme != 'pbkdf2_sha256':
            return False
        dk = hashlib.pbkdf2_hmac(
            'sha256', password.encode('utf-8'), bytes.fromhex(salt_hex), int(iters)
        )
        return hmac.compare_digest(dk.hex(), dk_hex)
    except Exception:
        return False


def _album_lock_setting_key(scope: str, user_id: str) -> str:
    s = (scope or '').strip().lower()
    if s == 'shared':
        return 'album_lock_shared_hash'
    if s == 'personal':
        return f'album_lock_personal_hash_{user_id}'
    raise HTTPException(422, '加密作用域只支持 shared 或 personal')


@router.get('/api/album-lock/status')
def album_lock_status(user=Depends(current_user)):
    """查询共享加密相册与当前用户个人私密相册是否已设置密码（绝不返回哈希）。"""
    with connect() as c:
        shared_set = bool(db.setting(c, _album_lock_setting_key('shared', user['id'])))
        personal_set = bool(db.setting(c, _album_lock_setting_key('personal', user['id'])))
    return {
        'shared_configured': shared_set,
        'personal_configured': personal_set,
    }


@router.post('/api/album-lock/password')
def album_lock_set_password(request: Request, body: dict = Body(default=...), user=Depends(current_user)):
    """设置或修改加密相册密码（共享 / 个人私密分作用域独立管理）。"""
    rate_limit(request, f'album-lock-pwd:{user["id"]}', 20, 300)
    scope = str(body.get('scope') or '').strip().lower()
    key = _album_lock_setting_key(scope, user['id'])
    password = str(body.get('password') or '')
    old_password = str(body.get('old_password') or '')
    if len(password) < 4 or len(password) > 32:
        raise HTTPException(422, '密码长度需在 4 到 32 位之间')
    with connect() as c:
        existing = db.setting(c, key)
        if existing:
            if not old_password or not _album_lock_verify_hash(old_password, existing):
                raise HTTPException(403, '原密码不正确')
        db.set_setting(c, key, _album_lock_hash(password))
        shared_set = bool(db.setting(c, _album_lock_setting_key('shared', user['id'])))
        personal_set = bool(db.setting(c, _album_lock_setting_key('personal', user['id'])))
    return {
        'ok': True,
        'shared_configured': shared_set,
        'personal_configured': personal_set,
    }


@router.post('/api/album-lock/verify')
def album_lock_verify(request: Request, body: dict = Body(default=...), user=Depends(current_user)):
    """校验共享或个人私密相册密码。"""
    rate_limit(request, f'album-lock-verify:{user["id"]}', 20, 300)
    scope = str(body.get('scope') or '').strip().lower()
    key = _album_lock_setting_key(scope, user['id'])
    password = str(body.get('password') or '')
    with connect() as c:
        existing = db.setting(c, key)
    if not existing:
        raise HTTPException(422, '尚未设置加密密码')
    if not password or not _album_lock_verify_hash(password, existing):
        return {'ok': False, 'detail': '密码不正确'}
    return {'ok': True}


@router.get('/api/media/images')
def media_images(limit: int = 200, user=Depends(current_user)):
    """选图面板用：我能看见的图片，最近上传的排在前面。

    首页封面和聊天背景都想「从相册里挑一张」，但相册页只列记录引用过的图——聊天里
    发过、当过头像、合成台出的图都不在里面。这里直接扫 media 表，再用 media_visible
    兜可见性（另一半私密日记里的图不会漏出来）。
    """
    limit = max(1, min(400, limit))
    with connect() as c:
        rows = c.execute(
            "SELECT id,name,owner,created FROM media WHERE mime LIKE 'image/%' "
            "ORDER BY created DESC LIMIT ?", (limit * 4,)).fetchall()
        out = []
        for row in rows:
            if row['owner'] == user['id'] or db.media_visible(c, row['id'], user['id']):
                out.append({'id': row['id'], 'name': row['name'], 'created': row['created']})
                if len(out) >= limit:
                    break
    return out


@router.get('/api/media/videos')
def media_videos(limit: int = 60, user=Depends(current_user)):
    """一起看选片用：我能看见的视频，最近上传的排在前面。

    片源必须是服务器上的媒体，「一起看」才谈得上同步 —— 各自打开本机文件的话，
    两边是不是同一部片、时长对不对得上，前端无从判断。走 media 则天然同源。
    """
    limit = max(1, min(200, limit))
    with connect() as c:
        rows = c.execute(
            "SELECT id,name,owner,created,status FROM media WHERE mime LIKE 'video/%' "
            "ORDER BY created DESC LIMIT ?", (limit * 4,)).fetchall()
        out = []
        for row in rows:
            if row['owner'] == user['id'] or db.media_visible(c, row['id'], user['id']):
                out.append({'id': row['id'], 'name': row['name'],
                            'created': row['created'], 'status': row['status']})
                if len(out) >= limit:
                    break
    return out
