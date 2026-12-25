"""首页、周报、年鉴、日历与共同回忆。"""
import datetime as dt
import re
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, HTTPException, Response

from . import db, memories, rev_cache
from .db import connect
from .security import current_user
from .serializers import serialize_many

router = APIRouter()


@router.get('/api/dashboard')
def dashboard(user=Depends(current_user)):
    """两个人的数据看板：记录、心情、互动与近一年趋势。只统计当前用户可见的内容。

    2.6.0 性能段 P3/P12：revision 键控缓存——键含用户与今天日期
    （days_together 随天变，revision 不变也得换键）。计算体 _dashboard_compute。
    """
    with connect() as c:
        space = db.setting(c, 'space') or {}
    tz = db.space_timezone(space)
    today_iso = dt.datetime.now(tz).date().isoformat()
    return rev_cache.cached(
        ('dashboard', user['id'], today_iso),
        lambda: _dashboard_compute(user['id'], today_iso, space, tz))


def _dashboard_compute(user_id: str, today_iso: str, space: dict, tz=None) -> dict:
    tz = tz or db.space_timezone(space)
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        rows = [r for r in c.execute('SELECT * FROM records WHERE deleted IS NULL')
                if db.visible_record(c, r, user_id, hidden_albums)]
        vis_ids = [r['id'] for r in rows]
        total = len(rows)
        by_kind: dict[str, int] = {}
        month_counts: dict[str, int] = {}
        moods: dict[str, int] = {}
        photo_mids: set[str] = set()
        wishes_done = 0
        for r in rows:
            k = r['kind']
            by_kind[k] = by_kind.get(k, 0) + 1
            m_str = dt.datetime.fromtimestamp(r['created'], tz).strftime('%Y-%m')
            month_counts[m_str] = month_counts.get(m_str, 0) + 1
            if k in {'mood', 'post', 'wish'}:
                body = db.body_decode(r)
                if k == 'mood':
                    emoji = body.get('emoji')
                    if emoji:
                        moods[emoji] = moods.get(emoji, 0) + 1
                elif k == 'post':
                    for mid in body.get('media') or []:
                        photo_mids.add(mid)
                elif k == 'wish' and body.get('done'):
                    wishes_done += 1
        months = [{'month': m, 'count': month_counts[m]} for m in sorted(month_counts.keys())[-12:]]
        likes = comments = 0
        for pos in range(0, len(vis_ids), 500):
            chunk = vis_ids[pos:pos + 500]
            marks = ','.join('?' for _ in chunk)
            likes += c.execute(f'SELECT count(*) FROM likes WHERE record_id IN ({marks})', chunk).fetchone()[0]
            comments += c.execute(f'SELECT count(*) FROM comments WHERE record_id IN ({marks})', chunk).fetchone()[0]
        photos = len(photo_mids)
    days = None
    since = (space.get('since') or '')[:10]
    if since:
        try:
            tz = db.space_timezone(space)
            days = max(0, (dt.datetime.now(tz).date() - dt.date.fromisoformat(since)).days + 1)
        except ValueError:
            days = None
    return {'total': total, 'by_kind': by_kind, 'months': months, 'moods': moods,
            'likes': likes, 'comments': comments, 'photos': photos,
            'days_together': days, 'wishes_total': by_kind.get('wish', 0), 'wishes_done': wishes_done}


@router.get('/api/weekly')
def weekly(offset: int = 0, user=Depends(current_user)):
    """回忆周报：最近一周（或往前第 N 周）的回忆小结。只统计当前用户可见的内容。"""
    if offset > 0 or offset < -52:
        raise HTTPException(422, '只能查看最近一年的周报')
    with connect() as c:
        space = db.setting(c, 'space') or {}
    tz = db.space_timezone(space)
    today = dt.datetime.now(tz).date()
    monday = today - dt.timedelta(days=today.weekday()) + dt.timedelta(weeks=offset)
    sunday = monday + dt.timedelta(days=6)

    def stamp(day):
        return int(dt.datetime.combine(day, dt.time.min, tzinfo=tz).timestamp())

    start, end = stamp(monday), stamp(sunday + dt.timedelta(days=1))
    vis = db.VISIBLE_SQL
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user['id'])
        raw_rows = c.execute(f'SELECT * FROM records WHERE {vis} AND created>=? AND created<? ORDER BY created',
                             (user['id'], start, end)).fetchall()
        rows = [r for r in raw_rows if db.visible_record(c, r, user['id'], hidden_albums)]
        prev_raw = c.execute(f'SELECT * FROM records WHERE {vis} AND created>=? AND created<?',
                             (user['id'], start - 7 * 86400, start)).fetchall()
        prev_total = sum(1 for r in prev_raw if db.visible_record(c, r, user['id'], hidden_albums))
        ids = [row['id'] for row in rows]
        likes, comments = {}, {}
        for pos in range(0, len(ids), 500):
            chunk = ids[pos:pos + 500]
            marks = ','.join('?' for _ in chunk)
            for row in c.execute(f'SELECT record_id, count(*) n FROM likes WHERE record_id IN ({marks}) GROUP BY record_id', chunk):
                likes[row['record_id']] = row['n']
            for row in c.execute(f'SELECT record_id, count(*) n FROM comments WHERE record_id IN ({marks}) GROUP BY record_id', chunk):
                comments[row['record_id']] = row['n']
        bodies = {row['id']: db.body_decode(row) for row in rows}
        media_ids = []
        for row in rows:
            for mid in bodies[row['id']].get('media') or []:
                if mid not in media_ids:
                    media_ids.append(mid)
        photos = 0
        for pos in range(0, len(media_ids), 500):
            chunk = media_ids[pos:pos + 500]
            marks = ','.join('?' for _ in chunk)
            photos += c.execute(f"SELECT count(*) FROM media WHERE id IN ({marks}) AND mime LIKE 'image/%'",
                                chunk).fetchone()[0]
        by_kind, moods, days = {}, {}, set()
        # 传照片专属动态只进相册（2.4.2）：不进动态分类计数与本周精选；
        # 天数活跃格（days/streak）保留——传照片也是当天的真实活动。
        presentable = [r for r in rows
                       if not (r['kind'] == 'post' and bodies[r['id']].get('album_only'))]
        for row in rows:
            by_kind[row['kind']] = by_kind.get(row['kind'], 0) + 1
            days.add(dt.datetime.fromtimestamp(row['created'], tz).date())
            if row['kind'] == 'mood':
                emoji = bodies[row['id']].get('emoji')
                if emoji:
                    moods[emoji] = moods.get(emoji, 0) + 1
        # 修正 post 计数：album_only 的 post 不算"动态"
        if 'post' in by_kind:
            hidden = sum(1 for r in rows
                         if r['kind'] == 'post' and bodies[r['id']].get('album_only'))
            by_kind['post'] -= hidden
            if by_kind['post'] <= 0:
                by_kind.pop('post')
        # 挑最有内容的几条做"本周精选"：有图优先，再看互动（album_only 除外）
        def weight(row):
            return ((2 if bodies[row['id']].get('media') else 0)
                    + 2 * likes.get(row['id'], 0) + comments.get(row['id'], 0))

        picked = sorted(sorted(presentable, key=weight, reverse=True)[:4], key=lambda row: row['created'])
        highlights = serialize_many(c, picked, user['id'])

    # streak：从今天往前数连续有记录的天数（上限 365 天，够用即可）
    streak = 0
    last_record_days_ago = None
    cutoff = stamp(today)
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user['id'])
        # 取最近一年所有可见记录的日期（去重），按天倒序
        day_rows = [
            r for r in c.execute(
                f'SELECT * FROM records WHERE {vis} AND created>=? ORDER BY created DESC',
                (user['id'], cutoff - 365 * 86400)).fetchall()
            if db.visible_record(c, r, user['id'], hidden_albums)
        ]
    active_days = set()
    for r in day_rows:
        active_days.add(dt.datetime.fromtimestamp(r['created'], tz).date())
    d = today
    while d in active_days and streak < 365:
        streak += 1
        d -= dt.timedelta(days=1)
    # 若今天没记录，则从昨天开始往回找"最近一次记录是几天前"
    if streak == 0:
        for r in day_rows:
            day = dt.datetime.fromtimestamp(r['created'], tz).date()
            diff = (today - day).days
            if diff >= 0:
                last_record_days_ago = diff
                break

    total = len(rows)
    label = '这一周' if offset == 0 else ('上一周' if offset == -1 else f'{-offset} 周前')
    if total:
        message = f'{label}，你们一起写下了 {total} 段回忆'
        if photos:
            message += f'、{photos} 张照片'
        if days:
            message += f'，有 {len(days)} 天留下了痕迹'
        message += '。'
    else:
        message = f'{label}还没有记录，一起去写一点吧。'
    top_mood = max(moods.items(), key=lambda kv: kv[1])[0] if moods else None
    return {'offset': offset, 'label': label,
            'start': monday.isoformat(), 'end': sunday.isoformat(),
            'total': total, 'prev_total': prev_total, 'delta': total - prev_total,
            'days_active': len(days), 'photos': photos,
            'by_kind': by_kind, 'moods': moods, 'top_mood': top_mood,
            'likes': sum(likes.values()), 'comments': sum(comments.values()),
            'streak': streak, 'last_record_days_ago': last_record_days_ago,
            'highlights': highlights, 'message': message}


_WORD_STOP = set('''我们 你们 他们 她们 它们 自己 这个 那个 什么 怎么 就是 还是 因为 所以 但是 然后 如果
这样 那样 可以 已经 没有 真的 其实 不是 这就 是那 都很 也很 不会 觉得 时候 现在 今天 昨天 明天
一下 一点 一些 有点 好多 一直 知道 看到 感觉 心里 开心 喜欢 一个 两个 咱们 大家 东西 事情
还是 就会 就是 可是 而且 或者 虽然 不过 只是 有点 一样 也是 都是'''.split())


def _year_words(texts, limit=8):
    """年度关键词：中文按 2-gram 切词统计，配停用表过滤。

    不引第三方分词库——两个人一年的记录量级上，2-gram + 停用表已经够看出
    "这一年反复在写什么"，而多一个依赖就多一份装不上/升不动的风险。
    """
    counter = {}
    for text in texts:
        for seg in re.findall(r'[\u4e00-\u9fa5]{2,}', str(text or '')[:2000]):
            for i in range(len(seg) - 1):
                word = seg[i:i + 2]
                if word in _WORD_STOP or word[0] == word[1]:
                    continue
                counter[word] = counter.get(word, 0) + 1
    ranked = sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))
    return [{'w': w, 'n': n} for w, n in ranked[:limit] if n >= 2]


@router.get('/api/yearbook')
def yearbook(year: int = 0, user=Depends(current_user)):
    """小年报：指定年份的统计聚合，默认取当前年。

    除了基础计数，还给几项"留得住人"的：连续记录天数、最活跃的月份与星期、
    最常记的类型、心情 Top、年度关键词、这一年收到的赞与评论。

    2.6.0 性能段 P3：revision 键控缓存——键含用户/年份；计算体在
    _yearbook_compute，与缓存前逐字对等（护栏 tests/test_rev_cache_260.py）。
    """
    with connect() as c:
        space = db.setting(c, 'space')
    tz = db.space_timezone(space)
    current_year = dt.datetime.now(tz).year
    if year != 0 and not (1970 <= year <= current_year + 5):
        raise HTTPException(422, '年份超出有效范围')
    y = year or current_year
    return rev_cache.cached(
        ('yearbook', user['id'], y),
        lambda: _yearbook_compute(user['id'], y, tz, current_year))


def _yearbook_compute(user_id: str, y: int, tz, current_year: int) -> dict:
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        # 先按可见性过滤、再批量取关联数据：逐行 serialize 会让每条记录各查 4 次，
        # 年报这类全表扫的场景是 O(4N) 次查询。serialize_many 按 300 条分批，O(N/300)。
        candidates = [r for r in c.execute('SELECT * FROM records ORDER BY created')
                      if db.visible_record(c, r, user_id, hidden_albums) and r['kind'] not in {'chat', 'album'}]
        rows = serialize_many(c, candidates, user_id)
        like_count = dict(c.execute('SELECT record_id, count(*) FROM likes GROUP BY record_id').fetchall())
        comment_count = dict(c.execute('SELECT record_id, count(*) FROM comments GROUP BY record_id').fetchall())

    # 按"这条记录属于哪天"归年：优先 body.date（用户填的事发日），没有就用创建时间
    in_year = []
    for r in rows:
        # 传照片专属动态只进相册：年报统计不捞回（2.4.2 album_only 口径对齐，
        # 与 /api/on-this-day main.py 同规则；否则 total/photos 会混入专属照片）
        if r['kind'] == 'post' and r['body'].get('album_only'):
            continue
        day = (r['body'].get('date') or '')[:10]
        if not day:
            try:
                day = dt.datetime.fromtimestamp(r['created'], tz).strftime('%Y-%m-%d')
            except (TypeError, ValueError, OSError):
                day = ''
        if day[:4] == str(y):
            r['_day'] = day
            in_year.append(r)

    by_kind, by_month, by_weekday, moods = {}, {}, {}, {}
    photos = 0
    for r in in_year:
        by_kind[r['kind']] = by_kind.get(r['kind'], 0) + 1
        by_month[r['_day'][5:7]] = by_month.get(r['_day'][5:7], 0) + 1
        try:
            weekday = dt.date.fromisoformat(r['_day']).weekday()
        except ValueError:
            weekday = None
        if weekday is not None:
            by_weekday[weekday] = by_weekday.get(weekday, 0) + 1
        if r['kind'] == 'mood':
            emoji = r['body'].get('emoji') or '☀️'
            moods[emoji] = moods.get(emoji, 0) + 1
        photos += len([m for m in r.get('media', []) if (m.get('mime') or '').startswith('image/')])

    days = sorted({r['_day'] for r in in_year if r['_day']})
    streak = run = 0
    prev = None
    for day in days:
        try:
            run = run + 1 if prev and (dt.date.fromisoformat(day) - dt.date.fromisoformat(prev)).days == 1 else 1
        except ValueError:
            run = 1
        streak = max(streak, run)
        prev = day

    def top(counter, limit=1):
        return sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))[:limit]

    best_month = top(by_month)
    best_weekday = top(by_weekday)
    top_kind = top(by_kind)
    return {'year': y, 'is_current': y == current_year,
            'total': len(in_year), 'by_kind': by_kind, 'photos': photos,
            'moods': sum(1 for r in in_year if r['kind'] == 'mood'),
            # 2.4.3 四格「天心情」：今年有 mood 记录的去重天数（App 端 records
            # 列表 limit=1000 无法证明拉全，口径单一事实源放在这里算）
            'mood_days': len({r['_day'] for r in in_year
                              if r['kind'] == 'mood' and r['_day']}),
            'wishes_done': sum(1 for r in in_year if r['kind'] == 'wish' and r['body'].get('done')),
            'anniversaries': sum(1 for r in in_year if r['kind'] == 'anniversary'),
            'active_days': len(days), 'streak': streak,
            'best_month': {'month': int(best_month[0][0]), 'count': best_month[0][1]} if best_month else None,
            'best_weekday': {'weekday': best_weekday[0][0], 'count': best_weekday[0][1]} if best_weekday else None,
            'top_kind': {'kind': top_kind[0][0], 'count': top_kind[0][1]} if top_kind else None,
            'mood_top': [{'emoji': e, 'n': n} for e, n in top(moods, 3)],
            'words': _year_words([(r['body'].get('title') or '') + ' ' + (r['body'].get('content') or '')
                                  for r in in_year]),
            'interactions': sum(like_count.get(r['id'], 0) + comment_count.get(r['id'], 0) for r in in_year)}


@router.get('/api/calendar')
def calendar(month: str = '', user=Depends(current_user)):
    """共同年历：某月每天的心情/纪念日/打卡/动态聚合。

    2.6.0 性能段 P3：revision 键控缓存——键含用户/月份（计算体 _calendar_compute）。
    """
    valid_month = bool(re.fullmatch(r'\d{4}-\d{2}', month)) and 1 <= int(month[5:7]) <= 12 and 1 <= int(month[:4]) <= 9999
    if not valid_month:
        with connect() as c:
            space = db.setting(c, 'space')
        month = dt.datetime.now(db.space_timezone(space)).strftime('%Y-%m')
    return rev_cache.cached(
        ('calendar', user['id'], month),
        lambda: _calendar_compute(user['id'], month))


def _calendar_compute(user_id: str, month: str) -> dict:
    year, mon = int(month[:4]), int(month[5:7])
    first, last = dt.date(year, mon, 1), (dt.date(year, mon + 1, 1) if mon < 12 else dt.date(year + 1, 1, 1))
    days = {}
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        candidates = [r for r in c.execute('SELECT * FROM records') if db.visible_record(c, r, user_id, hidden_albums)]
        rows = serialize_many(c, candidates, user_id)
    for r in rows:
        if r['kind'] == 'mood' and (r['body'].get('date') or '').startswith(month):
            days.setdefault(r['body']['date'][8:10], {}).setdefault('moods', []).append(
                {'author': r['author'], 'emoji': r['body'].get('emoji', '☀️')})
        elif r['kind'] == 'post' and (r['body'].get('date') or '').startswith(month):
            # 传照片专属动态只进相册：月历 dashboard 的动态点不呈现（2.4.2）
            if r['body'].get('album_only'):
                continue
            days.setdefault(r['body']['date'][8:10], {}).setdefault('posts', []).append(
                {'id': r['id'], 'title': r['body'].get('title') or (r['body'].get('content') or '')[:40]})
        elif r['kind'] == 'anniversary':
            due = None
            body = r['body']
            if body.get('annual') == 'lunar':
                try:
                    from . import lunar_compat
                    base = dt.date.fromisoformat(body['date'])
                    lunar = lunar_compat.from_solar(base)
                    for y in (year, year + 1):
                        candidate = lunar_compat.anniversary(lunar, y)
                        if candidate is not None and first <= candidate <= last:
                            due = candidate
                            break
                except Exception:
                    due = None
            elif body.get('annual', True):
                try:
                    candidate = dt.date.fromisoformat(body['date']).replace(year=year)
                    due = candidate if candidate >= first else candidate.replace(year=year + 1)
                except ValueError:
                    due = None
            else:
                due = dt.date.fromisoformat(body['date']) if body.get('date') else None
            if due and first <= due <= last:
                days.setdefault(f'{due.day:02d}', {}).setdefault('anniversaries', []).append(
                    {'id': r['id'], 'title': body.get('title', '纪念日')})
    for r in rows:
        if r['kind'] == 'habit':
            for check in r.get('checks', []):
                if check['day'].startswith(month):
                    days.setdefault(check['day'][8:10], {}).setdefault('checks', []).append({'author': check['author']})
    return {'month': month, 'days': {k: v for k, v in sorted(days.items())}}


@router.get('/api/memories')
def shared_memories(response: Response, month: str = '', day: str = '', before: str = '',
                    offset: int = 0, place: str = '', user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    return memories.page(user['id'], month, day, before, offset, place)


@router.get('/api/memories/stories')
def memory_stories(response: Response, month: str = '', place: str = '', user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    return memories.page(user['id'], month=month, place=place, stories=True)


@router.get('/api/memories/annual')
def annual_memories(response: Response, year: int | None = None, user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    return memories.page(user['id'], year=year if year is not None else 0)


@router.get('/api/on-this-day')
def on_this_day(date: str = '', user=Depends(current_user)):
    """历史上的今天：返回指定月-日（默认今天）匹配的所有可见记录，按年份分组。

    2.6.0 性能段 P3：revision 键控缓存——键含用户与目标月日/年份
    （is_today 随天变，revision 不变也得换键）。计算体 _on_this_day_compute。
    """
    with connect() as c:
        space = db.setting(c, 'space')
    now_local = dt.datetime.now(db.space_timezone(space))
    today_md = now_local.strftime('-%m-%d')
    today_year = now_local.year
    raw = (date or '').strip()
    if not raw:
        return rev_cache.cached(
            ('on-this-day', user['id'], today_md, today_year),
            lambda: _on_this_day_compute(user['id'], today_md, today_year))
    if re.fullmatch(r'\d{2}-\d{2}', raw):
        mm, dd = int(raw[:2]), int(raw[3:5])
    elif re.fullmatch(r'\d{4}-\d{2}-\d{2}', raw):
        mm, dd = int(raw[5:7]), int(raw[8:10])
    else:
        raise HTTPException(422, '日期格式应为 MM-DD 或 YYYY-MM-DD')
    try:
        # 用闰年 2024 校验，允许合法的 02-29 跨年回看
        dt.date(2024, mm, dd)
    except ValueError:
        raise HTTPException(422, '日期格式应为 MM-DD 或 YYYY-MM-DD')
    target_md = f'-{mm:02d}-{dd:02d}'
    return rev_cache.cached(
        ('on-this-day', user['id'], target_md, today_year),
        lambda: _on_this_day_compute(user['id'], target_md, today_year))


def _on_this_day_compute(user_id: str, today_md: str, today_year: int) -> list:
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        candidates = [r for r in c.execute('SELECT * FROM records ORDER BY created')
                      if db.visible_record(c, r, user_id, hidden_albums) and r['kind'] not in {'chat', 'album'}]
        rows = serialize_many(c, candidates, user_id)
    groups = {}
    for r in rows:
        # 传照片专属动态只进相册：历史上的今天不呈现（2.4.2）
        if r['kind'] == 'post' and r['body'].get('album_only'):
            continue
        date = (r['body'].get('date') or '')[:10]
        if date.endswith(today_md):
            groups.setdefault(int(date[:4]), []).append(r)
    return [{'year': y, 'is_today': y == today_year, 'items': groups[y]}
            for y in sorted(groups.keys(), reverse=True)]
