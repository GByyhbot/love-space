"""双人回忆只做共享记录的只读索引，详情仍从原记录读取。"""
import datetime as dt
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from fastapi import HTTPException

from . import db, rev_cache
from .serializers import serialize_many

PAGE_DAYS = 16
PAGE_ITEMS = 30


def _date(value, created, tz):
    try:
        return dt.date.fromisoformat(str(value)[:10])
    except ValueError:
        return dt.datetime.fromtimestamp(created, tz).date()


def _brief(text):
    return ' '.join(str(text or '').split())[:60]


def _index(c, user_id, today, tz):
    # 仅允许未上锁的现存相册，删除相册后的悬空引用也不入选。
    albums = {r['id'] for r in c.execute(
        "SELECT * FROM records WHERE kind='album' AND deleted IS NULL")
        if db.body_decode(r).get('lock_mode') in (None, '', 'none')}
    images = {r[0] for r in c.execute("SELECT id FROM media WHERE mime LIKE 'image/%'")}
    groups = {}
    rows = c.execute("""SELECT * FROM records WHERE deleted IS NULL
                        AND kind IN ('post','mood','anniversary','trip')
                        ORDER BY created DESC, id DESC""")
    for row in rows:
        body = db.body_decode(row)
        if body.get('album') and body['album'] not in albums:
            continue
        if not db.visible_record(c, row, user_id, set()):
            continue
        date = _date(body.get('date'), row['created'], tz)
        if date > today:
            continue
        kind = row['kind']
        photos = [mid for mid in body.get('media', []) if mid in images]
        if kind == 'post' and body.get('album_only'):
            if not photos:
                continue
            kind = 'photo'
        stops = []
        if kind == 'trip':
            # 没有到访或照片的计划不能写成已经发生的旅行。
            stops = [_brief(e.get('name')) for e in body.get('entries', [])
                     if e.get('type') == 'stop' and (e.get('done') or e.get('photo'))]
            if not stops and not photos:
                continue
        day = date.isoformat()
        group = groups.setdefault(day, {
            'date': day, 'ids': [], 'counts': {}, 'pictures': {}, 'authors': set(),
            'places': {}, 'moods': [], 'titles': {}, 'quote': '',
        })
        group['ids'].append(row['id'])
        group['authors'].add(row['author'])
        group['pictures'].update(dict.fromkeys(photos))
        group['places'].update(dict.fromkeys(filter(None, stops)))
        counts = group['counts']
        counts[kind] = counts.get(kind, 0) + 1
        if kind == 'mood' and body.get('emoji'):
            group['moods'].append(_brief(body['emoji']))
        if kind in ('anniversary', 'trip') and body.get('title'):
            group['titles'].setdefault(kind, _brief(body['title']))
        if kind in ('post', 'mood') and not group['quote']:
            group['quote'] = _brief(body.get('content') or body.get('title'))
    return dict(sorted(groups.items(), reverse=True))


def _card(group):
    titles, counts = group['titles'], group['counts']
    photos = list(group['pictures'])
    places = list(group['places'])
    title = titles.get('anniversary') or titles.get('trip')
    if not title:
        if len(group['authors']) > 1:
            title = '这一天，我们都留下了记录'
        elif photos:
            title = '镜头里的这一天'
        elif 'mood' in counts:
            title = '那天的心情'
        else:
            title = '时光里的一页'
    facts = []
    for kind, unit in [('anniversary', '个纪念日'), ('trip', '段旅记'),
                       ('post', '条动态'), ('mood', '份心情')]:
        if counts.get(kind):
            facts.append(f'{counts[kind]} {unit}')
    if photos:
        facts.append(f'{len(photos)} 张照片')
    return dict(date=group['date'], title=title, summary=' · '.join(facts),
                quote=group['quote'], moods=group['moods'][:3],
                places=places[:3], covers=photos[:3], count=len(group['ids']))


def page(user_id, month='', day='', before='', offset=0, place=''):
    try:
        for value in (day, before, month + '-01' if month else ''):
            if value and dt.date.fromisoformat(value).isoformat() != value:
                raise ValueError
        if offset < 0 or (offset and not day) or (day and (month or before or place)):
            raise ValueError
    except ValueError:
        raise HTTPException(422, '日期或翻页参数无效')
    with db.connect() as c:
        c.execute('BEGIN')
        try:
            tz = ZoneInfo((db.setting(c, 'space') or {}).get('timezone') or 'Asia/Shanghai')
        except (ZoneInfoNotFoundError, ValueError):
            tz = ZoneInfo('Asia/Shanghai')
        today = dt.datetime.now(tz).date()
        key = ('memories', str(db.DATA), user_id, tz.key, today, rev_cache.current_revision(c))
        groups = rev_cache.cached(key, lambda: _index(c, user_id, today, tz))
        if day:
            group = groups.get(day)
            if not group:
                return {'items': [], 'next': None}
            ids = group['ids'][offset:offset + PAGE_ITEMS]
            rows = {}
            if ids:
                marks = ','.join('?' for _ in ids)
                rows = {r['id']: r for r in c.execute(
                    f'SELECT * FROM records WHERE deleted IS NULL AND id IN ({marks})', ids)}
            items = serialize_many(c, [rows[i] for i in ids if i in rows], user_id)
            end = offset + len(ids)
            return {'items': items, 'next': end if end < len(group['ids']) else None}
        matched = [d for d, g in groups.items() if d.startswith(month)
                   and (not place or place in g['places'])]
        days = [d for d in matched if not before or d < before]
        return {
            'months': list(dict.fromkeys(d[:7] for d in groups)),
            'places': sorted({p for g in groups.values() for p in g['places']}),
            'total': len(matched),
            'days': [_card(groups[d]) for d in days[:PAGE_DAYS]],
            'next': days[PAGE_DAYS - 1] if len(days) > PAGE_DAYS else None,
        }
