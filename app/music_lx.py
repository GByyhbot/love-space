"""Native subset of pdone/lx-music-source qingliang 2.1.0 (kg/kw).
Only platform IDs are resolved. No downloaded JS or cross-song substitution.
"""
import asyncio
import html
import json
import os
import re
from itertools import zip_longest
from urllib.parse import urlparse

PLATFORMS = ('kugou', 'kuwo')
SOURCES = (*PLATFORMS, 'lx')
HEADERS = {'User-Agent': 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/123.0 Mobile Safari/537.36'}


def gateway():
    return os.getenv('MUSIC_GO_API_BASE', '').strip().rstrip('/')


async def _get(client, url, params, **headers):
    response = await client.get(url, params=params, headers={**HEADERS, **headers},
                                timeout=8, follow_redirects=False)
    response.raise_for_status()
    try:
        return response.json()
    except ValueError:
        if url != 'https://search.kuwo.cn/r.s':
            raise
        return _legacy_search(response.text)


def _legacy_search(text):
    """Convert single-quoted Kuwo string tokens to JSON, never execute the response."""
    if len(text) > 2_000_000:
        raise ValueError('曲库返回内容过大')
    out = []
    quote = None
    escaped = False
    for ch in text:
        if quote is None:
            if ch in ("'", '"'):
                quote = ch
                ch = '"'
        elif escaped:
            escaped = False
            if ch != "'":
                out.append('\\')
        elif ch == '\\':
            escaped = True
            continue
        elif ch == quote:
            quote = None
            ch = '"'
        elif ch == '"':
            out.append('\\')
        out.append(ch)
    return json.loads(''.join(out))


async def _go(client, action, params):
    payload = await _get(client, gateway() + '/api/v1/music/' + action, params)
    if payload.get('code') != 200 or not isinstance(payload.get('data'), dict):
        raise ValueError('音乐服务未返回有效数据')
    return payload['data']


def _id(source, raw):
    sid = str(raw or '').strip()
    if source == 'kuwo':
        sid = sid.removeprefix('MUSIC_')
        return sid if re.fullmatch('[0-9]{1,20}', sid) else ''
    return sid.lower() if re.fullmatch('[0-9a-fA-F]{32}', sid) else ''


def _text(value):
    return html.unescape(re.sub('<[^>]+>', '', str(value or ''))).strip()


async def _search(client, source, term, limit, check_url, direct=False):
    via_go = bool(gateway()) and not direct
    if via_go:
        if '://' in term:
            raise ValueError('请使用歌名或歌手搜索')
        data = await _go(client, 'search', dict(q=term, sources=source, type='song'))
        rows = data.get('songs') or []
    elif source == 'kugou':
        data = await _get(client, 'https://mobilecdn.kugou.com/api/v3/search/song',
                          dict(format='json', keyword=term, page=1, pagesize=limit))
        rows = (data.get('data') or {}).get('info') or []
    else:
        data = await _get(client, 'https://search.kuwo.cn/r.s',
                          dict(all=term, ft='music', client='kt', pn=0, rn=limit,
                               uid='794762570', ver='kwplayer_ar_9.2.2.1', vipver='1',
                               show_copyright_off='1', newver='1', cluster='0', strategy='2012',
                               rformat='json', encoding='utf8', vermerge='1', mobi='1', issubtitle='1'))
        rows = data.get('abslist') or []
    if not isinstance(rows, list):
        raise ValueError('曲库响应格式异常')
    items = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        if via_go:
            if row.get('source') != source or row.get('is_invalid'):
                continue
            raw = str(row.get('id') or '')
            sid = 'go:' + raw if re.fullmatch(r'[A-Za-z0-9_.:-]{1,61}', raw) else ''
        else:
            sid = _id(source, row.get('hash') if source == 'kugou' else row.get('MUSICRID'))
        title = _text(row.get('songname') or row.get('SONGNAME') or row.get('name'))
        if not title or not sid:
            continue
        try:
            duration = int(float(row.get('duration') or row.get('DURATION') or 0))
        except (ValueError, OverflowError, TypeError):
            duration = 0
        art = str(row.get('cover') or row.get('album_img') or row.get('web_albumpic_short') or '')
        if art and source == 'kuwo' and not art.startswith(('http:', 'https:', '//')):
            art = 'https://img1.kuwo.cn/star/albumcover/' + art.lstrip('/')
        items.append(dict(provider=source, id=sid, title=title[:120],
                          artist=_text(row.get('singername') or row.get('ARTIST') or row.get('artist'))[:200],
                          album=_text(row.get('album_name') or row.get('ALBUM') or row.get('album'))[:200],
                          art=check_url(art.replace('{size}', '400')), preview='',
                          dur=max(0, min(duration, 3600)), vip=bool(row.get('is_vip'))))
        if len(items) == limit:
            break
    return items


async def search(client, source, term, limit, check_url, direct=False):
    if source != 'lx':
        return await _search(client, source, term, limit, check_url, direct)
    results = await asyncio.gather(*(_search(client, p, term, limit, check_url, direct)
                                     for p in PLATFORMS), return_exceptions=True)
    groups = [rows for rows in results if isinstance(rows, list)]
    if not any(groups) and len(groups) < len(results):
        raise ValueError('洛雪曲库暂不可用')
    return [item for pair in zip_longest(*groups) for item in pair if item][:limit]


async def resolve(client, source, sid, quality):
    if sid.startswith('go:'):
        if not gateway() or not re.fullmatch(r'[A-Za-z0-9_.:-]{1,61}', sid[3:]):
            return ''
        data = await _go(client, 'url', dict(source=source, id=sid[3:], quality=quality))
    elif not _id(source, sid):
        return ''
    elif source == 'kugou':
        data = await _get(client, 'https://m.kugou.com/app/i/getSongInfo.php',
                          dict(cmd='playInfo', hash=sid), Referer='https://m.kugou.com/')
        if isinstance(data.get('data'), dict):
            data = data['data']
        if data.get('hash') and _id(source, data['hash']) != sid.lower():
            return ''
    else:
        data = await _get(client, 'https://nmobi.kuwo.cn/mobi.s',
                          dict(f='web', user=0, source='kwplayerhd_ar_1.1.4.5_tianbao_T1A_qirui.apk',
                               type='convert_url_with_sign', rid=_id(source, sid),
                               br={'standard': '128kmp3', 'lossless': '2000kflac'}.get(quality, '320kmp3')))
    if data.get('rid') and source == 'kuwo' and not sid.startswith('go:'):
        if _id(source, data['rid']) != _id(source, sid):
            return ''
    url = str(data.get('url') or '').strip()
    host = (urlparse(url).hostname or '').lower()
    suffix = ('.kugou.com', '.kugou.net') if source == 'kugou' else ('.kuwo.cn',)
    return url if host.endswith(suffix) else ''


async def lyrics(client, source, sid):
    if gateway() and sid.startswith('go:'):
        data = await _go(client, 'lyric', dict(source=source, id=sid[3:]))
        return str(data.get('lyric') or '')[:100000]
    return ''
