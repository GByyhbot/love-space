"""双人回忆只做共享记录的只读索引，详情仍从原记录读取。"""
import datetime as dt
from collections import Counter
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
            'journeys': [], 'trip_photos': {}, 'places': {}, 'moods': [], 'titles': {}, 'quote': '',
        })
        if kind == 'trip':
            # 旅记按出发日归档。只有到访勾选算一站，不能用照片推断到访。
            visits = [e['name'] for e in body.get('entries', [])
                      if e.get('type') == 'stop' and e.get('done') and e.get('name')
                      and (e.get('day') or 1) <= (today - date).days + 1]
            if photos:
                group['trip_photos'][row['id']] = list(dict.fromkeys(photos))
            group['journeys'].append({
                'id': row['id'], 'date': day, 'title': _brief(body.get('title')),
                'visits': visits, 'photos': len(set(photos)),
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


def _annual(groups, year, today):
    years = list(dict.fromkeys(int(day[:4]) for day in groups))
    if not year:
        year = years[0] if years else today.year
    if not 1 <= year <= 9999:
        raise HTTPException(422, '年份无效')
    days = [g for day, g in groups.items() if day.startswith(f'{year:04d}-')]
    months = [0] * 12
    counts = Counter()
    moods = Counter()
    pictures = set()
    journeys = []
    visits = Counter()
    both = 0
    for group in days:
        months[int(group['date'][5:7]) - 1] += 1
        counts.update(group['counts'])
        moods.update(group['moods'])
        pictures.update(group['pictures'])
        both += len(group['authors']) > 1
        for trip in group['journeys']:
            visits.update(trip['visits'])
            journeys.append(dict(trip, visits=len(trip['visits'])))
    # 同样多的记录优先展示较近的一天，沿用每日卡片与权限口径。
    highlight = max(days, key=lambda g: len(g['ids']), default=None)
    return {
        'year': year, 'years': years, 'months': months, 'days': len(days),
        'both_days': both, 'photos': len(pictures), 'posts': counts['post'],
        'moods': counts['mood'], 'anniversaries': counts['anniversary'],
        'top_moods': [{'emoji': e, 'count': n} for e, n in moods.most_common(3)],
        'journeys': journeys, 'visits': sum(visits.values()),
        'top_places': [{'name': p, 'count': n} for p, n in visits.most_common(3)],
        'highlight': _card(highlight) if highlight else None,
    }


def _stories(c, groups, month, place):
    # 地点和月筛选沿用每日回忆语义；旅记相册仅引用该旅记的照片。
    matching = [g for g in groups.values() if not place or place in g['places']]
    months = list(dict.fromkeys(g['date'][:7] for g in matching))
    selected = month or (months[0] if months else '')
    chapters, trips, pictures = [], [], {}
    for group in reversed(matching):
        if group['date'][:7] != selected:
            continue
        ids = list(group['pictures'])
        chapters.append(dict(_card(group), pictures=ids))
        pictures.update(dict.fromkeys(ids))
        for trip in group['journeys']:
            photos = group['trip_photos'].get(trip['id'])
            if photos:
                trips.append({'id': trip['id'], 'date': trip['date'],
                              'title': trip['title'], 'pictures': photos})
    # 仅补充查看器所需的文件类型，不返回原文件名或位置。
    ids = list(pictures)
    for start in range(0, len(ids), 500):
        batch = ids[start:start + 500]
        marks = ','.join('?' for _ in batch)
        pictures.update(c.execute(f'SELECT id,mime FROM media WHERE id IN ({marks})', batch))
    return {'months': months, 'month': selected, 'chapters': chapters, 'trips': trips,
            'images': [{'id': mid, 'mime': mime} for mid, mime in pictures.items()]}


def page(user_id, month='', day='', before='', offset=0, place='', *, year=None, stories=False):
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
        if stories:
            return _stories(c, groups, month, place)
        if year is not None:
            return _annual(groups, year, today)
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
