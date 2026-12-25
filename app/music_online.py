"""在线音乐对接（网易云音乐 + 开源音乐 API）与使用后自动下载入库。

支持三种工作模式（通过环境变量配置，零配置即可开箱使用）：
1. 默认模式（无需额外容器）：优先直连网易云公开搜索接口 + 开源音乐解析（GDStudio/Meting）
   + 网易云外链，若均不可达自动回落 iTunes 公开试听接口；
2. 自建开源服务模式：配置 MUSIC_API_BASE（如 NeteaseCloudMusicApiEnhanced / Meting-API
   容器地址 `http://netease-api:3000`），可配合 NETEASE_COOKIE 解锁完整/高音质曲目；
3. 使用后自动下载入库：当用户在歌单、聊天或动态中选用一首在线音乐时，自动将音频下载到
   `media`（zone='music'）并去重写入音乐库，同时回填原记录的 `song.mid`（后续播放直走本地库）。

本模块不 import app.main（遵守 test_import_graph 无环守卫）。
"""
import asyncio
import hashlib
import json
import logging
import os
import re
import shutil
import subprocess
import threading
import time
import unicodedata
from pathlib import Path
from urllib.parse import urlparse

import httpx

from . import db, music_drop, music_lx, lx_runtime, net_guard
from .security import cipher
from .db import connect, dumps, now

log = logging.getLogger('love.music-online')

ITUNES_SEARCH_URL = 'https://itunes.apple.com/search'
NETEASE_SEARCH_URL = 'https://music.163.com/api/cloudsearch/pc'
NETEASE_SEARCH_WEB_URL = 'https://music.163.com/api/search/get/web'
GDSTUDIO_API_URL = 'https://music-api.gdstudio.xyz/api.php'

MUSIC_MEDIA_SUFFIX = (
    '.apple.com',
    '.mzstatic.com',
    '.itunes.apple.com',
    '.music.126.net',
    '.126.net',
    '.163.com',
    '.gdstudio.xyz',
    '.kuwo.cn',
    '.kugou.com',
    '.kugou.net',
    '.migu.cn',
    '.joox.com',
    '.qqmusic.qq.com',
    '.bilivideo.com',
    '.hdslb.com',
)
MUSIC_EXACT_HOSTS = {
    'itunes.apple.com',
    'music.163.com',
    'music-api.gdstudio.xyz',
    'api.i-meto.com',
    'meting.qjqq.cn',
    'lrclib.net',
}

LRCLIB_SEARCH_URL = 'https://lrclib.net/api/search'
UNBLOCK_SOURCES = ('kuwo', 'joox', 'kugou', 'migu')
TRIAL_MAX_BYTES = 950 * 1024  # 30 秒试听 MP3 通常 450–750 KB，完整歌曲通常 > 2 MB

_LYRICS_CACHE: dict[str, tuple[float, dict]] = {}
_LYRICS_CACHE_LOCK = threading.Lock()

MAX_MUSIC_DOWNLOAD_BYTES = 50 * 1024 * 1024  # 50 MB 上限

_SEARCH_CACHE: dict[str, tuple[float, list[dict], str]] = {}
_SEARCH_CACHE_LOCK = threading.Lock()
RESOLVE_CACHE_TTL_SEC = 300.0  # 5 分钟短时缓存：降低重复播/切歌的多源放大开销
_RESOLVE_CACHE_MAX = 256
_RESOLVE_CACHE: dict[tuple, tuple[float, tuple[str, ...]]] = {}
_UNBLOCK_CACHE: dict[tuple, tuple[float, tuple[str, ...]]] = {}
_RESOLVE_CACHE_LOCK = threading.Lock()
_CONFIG_VERSION = 0
_INFLIGHT_DOWNLOADS: set[str] = set()
_INFLIGHT_LOCK = threading.Lock()


def clear_resolve_cache() -> None:
    """清空在线音频地址解析缓存与解灰缓存（配置变更或测试复位用）。"""
    with _RESOLVE_CACHE_LOCK:
        _RESOLVE_CACHE.clear()
        _UNBLOCK_CACHE.clear()

_NETEASE_HEADERS = {
    'User-Agent': (
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
    ),
    'Referer': 'https://music.163.com/',
    'Accept': 'application/json, text/plain, */*',
}


VALID_PROVIDERS = ('netease', 'gdstudio', 'meting', 'itunes', *music_lx.SOURCES)
VALID_QUALITIES = ('standard', 'higher', 'exhigh', 'lossless')
_CONFIG_KEY = 'music_config'


def load_saved_config() -> dict:
    """从 SQLite settings 表读取持久化在线音乐配置（失败静默返回空字典）。"""
    try:
        with connect() as c:
            row = c.execute('SELECT value FROM settings WHERE key=?', (_CONFIG_KEY,)).fetchone()
            if row and row['value']:
                parsed = json.loads(row['value'])
                if isinstance(parsed, dict):
                    return parsed
    except Exception:
        pass
    return {}


def save_config(
    *,
    lx_script: str | None = None,
    provider: str | None = None,
    api_base: str | None = None,
    netease_cookie: str | None = None,
    clear_cookie: bool = False,
    quality: str | None = None,
    auto_download: bool | None = None,
) -> dict:
    """持久化在线音乐配置到 settings 表并清空搜索缓存。"""
    cfg = load_saved_config()
    if lx_script is not None:
        cfg['lx_script'] = lx_script
    if provider is not None:
        p = provider.strip().lower()
        if p in VALID_PROVIDERS:
            cfg['provider'] = p
    if api_base is not None:
        b = api_base.strip().rstrip('/')
        if not b:
            cfg['api_base'] = ''
        else:
            parts = urlparse(b)
            if parts.scheme in ('http', 'https') and parts.hostname and not parts.username and not parts.password:
                host = parts.hostname.lower()
                blocked = host in ('localhost', 'localhost.localdomain', 'metadata.google.internal')
                if not blocked:
                    try:
                        blocked = net_guard.is_loopback_or_metadata_ip(host)
                    except ValueError:
                        blocked = False
                if blocked:
                    raise ValueError('自建音乐 API 地址不允许指向回环或保留地址')
                cfg['api_base'] = b[:300]
    if clear_cookie:
        cfg.pop('sealed_music_cookie', None)
        cfg['netease_cookie'] = ''
    elif netease_cookie is not None and netease_cookie.strip():
        cfg.pop('netease_cookie', None)
        cfg['sealed_music_cookie'] = cipher(b'love-space:music:v1').encrypt(
            netease_cookie.strip()[:4000].encode()).decode()
        cfg['cookie_base'] = cfg.get('api_base') or os.getenv('MUSIC_API_BASE', '').strip().rstrip('/')
    if quality is not None:
        q = quality.strip().lower()
        if q in VALID_QUALITIES:
            cfg['quality'] = q
    if auto_download is not None:
        cfg['auto_download'] = bool(auto_download)
    with connect() as c:
        c.execute(
            'INSERT INTO settings(key, value) VALUES (?, ?)'
            ' ON CONFLICT(key) DO UPDATE SET value=excluded.value',
            (_CONFIG_KEY, dumps(cfg)),
        )
    with _SEARCH_CACHE_LOCK:
        _SEARCH_CACHE.clear()
    global _CONFIG_VERSION
    with _RESOLVE_CACHE_LOCK:
        _CONFIG_VERSION += 1
        _RESOLVE_CACHE.clear()
        _UNBLOCK_CACHE.clear()
    return get_public_config()


def get_provider() -> str:
    saved = load_saved_config().get('provider')
    if isinstance(saved, str) and saved in VALID_PROVIDERS:
        return saved
    return (os.environ.get('MUSIC_PROVIDER') or 'netease').strip().lower()


def get_api_base() -> str:
    saved = load_saved_config()
    saved_base = str(saved.get('api_base') or '').strip().rstrip('/')
    if saved_base:
        return saved_base
    return (os.environ.get('MUSIC_API_BASE') or '').strip().rstrip('/')


def get_netease_cookie() -> str:
    saved = load_saved_config()
    if saved.get('sealed_music_cookie'):
        if saved.get('cookie_base') != get_api_base():
            return ''
        try:
            return cipher(b'love-space:music:v1').decrypt(saved['sealed_music_cookie'].encode()).decode()
        except Exception:
            return ''
    if 'netease_cookie' in saved:
        return str(saved.get('netease_cookie') or '').strip()
    # 服务器配置的账号不能随 App 中临时改写的 API 地址迁移。
    if get_api_base() != os.getenv('MUSIC_API_BASE', '').strip().rstrip('/'):
        return ''
    return (os.environ.get('NETEASE_COOKIE') or '').strip()


def get_quality() -> str:
    saved = load_saved_config().get('quality')
    if isinstance(saved, str) and saved in VALID_QUALITIES:
        return saved
    return (os.environ.get('MUSIC_QUALITY') or 'standard').strip().lower()


def auto_download_enabled() -> bool:
    saved = load_saved_config()
    if 'auto_download' in saved:
        return bool(saved.get('auto_download'))
    return (os.environ.get('MUSIC_AUTO_DOWNLOAD') or 'true').strip().lower() not in {'0', 'false', 'no', 'off'}


def get_public_config() -> dict:
    saved = load_saved_config()
    saved_base = str(saved.get('api_base') or '').strip().rstrip('/')
    env_base = (os.environ.get('MUSIC_API_BASE') or '').strip().rstrip('/')
    return {
        'provider': get_provider(),
        'lx_script': load_saved_config().get('lx_script', ''),
        'api_base': saved_base,
        'quality': get_quality(),
        'auto_download': auto_download_enabled(),
        'has_cookie': bool(get_netease_cookie()),
        'self_hosted': bool(saved_base or env_base),
        'go_music_configured': bool(music_lx.gateway()),
        'server_managed': bool(env_base) and not saved_base,
    }


def music_transport():
    return net_guard.PublicTransport(private_origins=net_guard.configured(
        'MUSIC_API_BASE', 'MUSIC_GO_API_BASE', 'MUSIC_KUGOU_API_BASE'))


def _configured_api_host() -> str:
    base = get_api_base()
    if not base:
        return ''
    try:
        return (urlparse(base).hostname or '').lower()
    except ValueError:
        return ''


def is_music_host_ok(host: str | None) -> bool:
    h = (host or '').lower()
    if not h:
        return False
    cfg_host = _configured_api_host()
    if cfg_host and h == cfg_host:
        return True
    if h in MUSIC_EXACT_HOSTS:
        return True
    return any(h.endswith(s) for s in MUSIC_MEDIA_SUFFIX)


def music_url(raw, max_len: int = 700, allow_http_cdn: bool = False) -> str:
    """校验并返回可安全存进 body.song 或转发的地址；不合格返回空串。"""
    if not isinstance(raw, str):
        return ''
    raw = raw.strip()
    if not raw or len(raw) > max_len:
        return ''
    # 网易云 CDN 常返回 http:// 链接，统一升级为 https://
    if raw.startswith('http://') and any(
        d in raw[:80].lower() for d in ('music.163.com', '.music.126.net', '.126.net')
    ):
        raw = 'https://' + raw[7:]
    try:
        parts = urlparse(raw)
        if parts.username is not None or parts.port == 0:
            return ''
    except ValueError:
        return ''
    host = (parts.hostname or '').lower()
    if not is_music_host_ok(host):
        return ''
    cfg_host = _configured_api_host()
    if parts.scheme == 'https':
        return raw
    # 仅允许运维在环境变量里显式配置的自建内网服务，或服务端解灰代理直取的合法音频 CDN 使用 http
    if parts.scheme == 'http' and (allow_http_cdn or (cfg_host and host == cfg_host)):
        return raw
    return ''


async def _ncm_api_call(
    client: httpx.AsyncClient,
    api_base: str,
    path: str,
    params: dict,
    cookie: str = '',
) -> httpx.Response:
    """请求自建 NeteaseCloudMusicApi：有 Cookie 时优先 POST JSON，避免 URL 参数截断。"""
    url = f'{api_base.rstrip("/")}{path}'
    headers = dict(_NETEASE_HEADERS)
    if cookie:
        headers['Cookie'] = cookie
        resp = await client.post(url, params=params, json={'cookie': cookie}, headers=headers, follow_redirects=False)
        if resp.status_code != 405:
            return resp
        # 兼容只支持 GET 的服务，Cookie 仅放请求头，避免进入访问日志。
        return await client.get(url, params=params, headers=headers, follow_redirects=False)
    return await client.get(url, params=params, headers=headers)


def _normalize_netease_song(row: dict) -> dict | None:
    song_id = str(row.get('id') or '').strip()
    title = str(row.get('name') or '').strip()[:120]
    if not song_id or not title:
        return None
    artists = row.get('ar') or row.get('artists') or []
    artist = ' / '.join(
        str(a.get('name') or '').strip()
        for a in artists
        if isinstance(a, dict) and str(a.get('name') or '').strip()
    )[:200]
    al = row.get('al') or row.get('album') or {}
    album = str(al.get('name') or '').strip()[:200] if isinstance(al, dict) else ''
    pic = str(al.get('picUrl') or '').strip() if isinstance(al, dict) else ''
    if pic and '?' not in pic:
        pic = pic + '?param=300y300'
    art = music_url(pic)
    try:
        ms = row.get('dt') if row.get('dt') is not None else row.get('duration')
        dur = max(0, min(3600, int((ms or 0) / 1000)))
    except (TypeError, ValueError):
        dur = 0
    try:
        fee = int(row.get('fee') or 0)
    except (TypeError, ValueError):
        fee = 0
    vip = fee in (1, 4)
    downloadable = (not vip) or bool(get_netease_cookie()) or bool(get_api_base())
    preview = f'https://music.163.com/song/media/outer/url?id={song_id}.mp3'
    return {
        'id': song_id,
        'provider': 'netease',
        'title': title,
        'artist': artist,
        'album': album,
        'preview': preview,
        'art': art,
        'dur': dur,
        'vip': vip,
        'downloadable': downloadable,
    }


async def _search_self_hosted(client: httpx.AsyncClient, term: str, limit: int, base: str, provider: str) -> list[dict]:
    """对接自建 NeteaseCloudMusicApi / Meting-API。"""
    headers = dict(_NETEASE_HEADERS)
    cookie = get_netease_cookie()
    if provider == 'meting' or 'meting' in base.lower():
        resp = await client.get(base, params={'server': 'netease', 'type': 'search', 'id': term}, headers=headers)
        resp.raise_for_status()
        rows = resp.json()
        if not isinstance(rows, list):
            return []
        items = []
        for row in rows[:limit]:
            if not isinstance(row, dict):
                continue
            src = music_url(str(row.get('url') or ''))
            if not src:
                continue
            items.append({
                'id': str(row.get('id') or row.get('song_id') or '').strip()[:64],
                'provider': 'meting',
                'title': str(row.get('name') or row.get('title') or '')[:120],
                'artist': str(row.get('artist') or row.get('author') or '')[:200],
                'album': str(row.get('album') or '')[:200],
                'preview': src,
                'art': music_url(str(row.get('pic') or '')),
                'dur': 0,
            })
        return items

    # 默认按 NeteaseCloudMusicApi (/cloudsearch)
    resp = await _ncm_api_call(
        client, base, '/cloudsearch', {'keywords': term, 'limit': limit, 'type': 1}, cookie,
    )
    resp.raise_for_status()
    payload = resp.json()
    songs = (payload.get('result') or {}).get('songs') or []
    items = []
    for row in songs:
        if isinstance(row, dict):
            item = _normalize_netease_song(row)
            if item:
                items.append(item)
        if len(items) >= limit:
            break
    return items


async def _search_netease_direct(client: httpx.AsyncClient, term: str, limit: int) -> list[dict]:
    """直连网易云公开搜索接口（无需额外容器）。"""
    headers = dict(_NETEASE_HEADERS)
    cookie = get_netease_cookie()
    if cookie:
        headers['Cookie'] = cookie

    for url in (NETEASE_SEARCH_URL, NETEASE_SEARCH_WEB_URL):
        try:
            resp = await client.post(
                url,
                data={'s': term, 'type': '1', 'limit': str(limit), 'offset': '0', 'total': 'true'},
                headers=headers, follow_redirects=False,
            )
            resp.raise_for_status()
            payload = resp.json()
            songs = (payload.get('result') or {}).get('songs') or []
            items = []
            for row in songs:
                if isinstance(row, dict):
                    item = _normalize_netease_song(row)
                    if item:
                        items.append(item)
                if len(items) >= limit:
                    break
            if items:
                return items
        except Exception as exc:
            log.debug('netease search via %s failed: %s', url, exc)
    return []


async def _search_gdstudio(client: httpx.AsyncClient, term: str, limit: int) -> list[dict]:
    """开源聚合音乐 API（GDStudio，支持网易云曲库）。"""
    resp = await client.get(
        GDSTUDIO_API_URL,
        params={'types': 'search', 'source': 'netease', 'name': term, 'count': limit, 'pages': 1},
        headers={'User-Agent': _NETEASE_HEADERS['User-Agent']},
    )
    resp.raise_for_status()
    rows = resp.json()
    if not isinstance(rows, list):
        return []
    items = []
    for row in rows[:limit]:
        if not isinstance(row, dict):
            continue
        song_id = str(row.get('id') or '').strip()
        title = str(row.get('name') or '').strip()[:120]
        if not song_id or not title:
            continue
        raw_artist = row.get('artist')
        if isinstance(raw_artist, list):
            artist = ' / '.join(str(a) for a in raw_artist if a)[:200]
        else:
            artist = str(raw_artist or '')[:200]
        album = str(row.get('album') or '')[:200]
        preview = f'https://music.163.com/song/media/outer/url?id={song_id}.mp3'
        items.append({
            'id': song_id,
            'provider': 'gdstudio',
            'title': title,
            'artist': artist,
            'album': album,
            'preview': preview,
            'art': '',
            'dur': 0,
        })
    return items


async def _search_itunes(client: httpx.AsyncClient, term: str, limit: int) -> list[dict]:
    """iTunes 公开试听兜底。"""
    params = {'term': term, 'media': 'music', 'entity': 'song', 'limit': limit,
              'country': 'us', 'lang': 'zh_cn'}
    resp = await client.get(ITUNES_SEARCH_URL, params=params)
    resp.raise_for_status()
    payload = resp.json()
    items = []
    for row in payload.get('results') or []:
        preview = music_url(row.get('previewUrl'))
        if not preview:
            continue
        artwork = music_url(row.get('artworkUrl100'))
        try:
            dur = int((row.get('trackTimeMillis') or 0) / 1000)
        except (TypeError, ValueError):
            dur = 0
        items.append({
            'id': str(row.get('trackId') or '').strip()[:64],
            'provider': 'itunes',
            'title': str(row.get('trackName') or '')[:120],
            'artist': str(row.get('artistName') or '')[:200],
            'album': str(row.get('collectionName') or '')[:200],
            'preview': preview,
            'art': artwork,
            'dur': max(0, min(3600, dur)),
        })
        if len(items) >= limit:
            break
    return items


def _annotate_library_status(items: list[dict]) -> list[dict]:
    """标记搜索结果中哪些曲目已下载到本地音乐库（in_library）与是否可直接下载（downloadable）。"""
    if not items:
        return []
    unlocked = bool(get_netease_cookie()) or bool(get_api_base())
    existing_keys: set[str] = set()
    try:
        with connect() as c:
            media_ids = {row[0] for row in c.execute("SELECT id FROM media WHERE mime LIKE 'audio/%'")}
            for r in c.execute("SELECT body FROM records WHERE kind='music' AND deleted IS NULL"):
                try:
                    body = json.loads(r['body'])
                except (TypeError, ValueError):
                    continue
                song = body.get('song') if isinstance(body.get('song'), dict) else {}
                mids = body.get('media') if isinstance(body.get('media'), list) else []
                mid = str(song.get('mid') or (mids[0] if mids else '') or '').strip()
                if not mid or mid not in media_ids:
                    continue
                ek = str(song.get('source_key') or '').strip()
                if not ek:
                    ek = song_source_key(
                        str(song.get('provider') or ''),
                        str(song.get('song_id') or ''),
                        str(song.get('title') or body.get('title') or ''),
                        str(song.get('artist') or body.get('content') or ''),
                    )
                if ek:
                    existing_keys.add(ek)
    except Exception:
        return [dict(raw) for raw in items]

    out = []
    for raw in items:
        it = dict(raw)
        prov = str(it.get('provider') or '').strip().lower()
        base_prov = prov.split(':')[2] if prov.startswith('lx:') and len(prov.split(':')) >= 3 else prov
        skey = song_source_key(
            prov,
            str(it.get('id') or ''),
            str(it.get('title') or ''),
            str(it.get('artist') or ''),
        )
        in_lib = skey in existing_keys
        vip = bool(it.get('vip', False))
        it['in_library'] = in_lib
        it['vip'] = vip
        it['downloadable'] = in_lib or (not vip) or prov.startswith('lx:') or (unlocked and base_prov == 'netease')
        out.append(it)
    return out


async def _fetch_netease_lyric_by_id(client: httpx.AsyncClient, sid: str) -> dict | None:
    """按网易云数字 ID 拉取歌词（自建 API → 网易云官方 → 开源 GDStudio）。"""
    sources = []
    base = get_api_base()
    if base and get_provider() != 'meting' and 'meting' not in base.lower():
        sources.append(('netease', base.rstrip('/') + '/lyric', {'id': sid}))
    sources.append(('netease', 'https://music.163.com/api/song/lyric',
                    {'id': sid, 'lv': -1, 'kv': -1, 'tv': -1}))
    sources.append(('gdstudio', GDSTUDIO_API_URL,
                    {'types': 'lyric', 'source': 'netease', 'id': sid}))
    for kind, url, params in sources:
        try:
            hdrs = {'Referer': 'https://music.163.com/', 'User-Agent': _NETEASE_HEADERS['User-Agent']}
            response = await client.get(url, params=params, headers=hdrs)
            response.raise_for_status()
            body = response.json()
            if not isinstance(body, dict):
                continue
            if kind == 'gdstudio':
                orig = str(body.get('lyric') or '').strip()[:100000]
                trans = str(body.get('tlyric') or '').strip()[:100000]
                if orig:
                    return {'lrc': orig, 'translation': trans}
                continue
            if body.get('code', 200) != 200:
                continue
            def lyric(key):
                entry = body.get(key)
                text = entry.get('lyric') if isinstance(entry, dict) else None
                return text.strip()[:100000] if isinstance(text, str) else ''
            original = lyric('lrc')
            if original:
                return {'lrc': original, 'translation': lyric('tlyric')}
            if body.get('nolyric') or body.get('uncollected'):
                return {'lrc': '', 'translation': ''}
        except (httpx.HTTPError, ValueError):
            continue
    return None


def _music_name(value: str) -> str:
    # 保留版本、伴奏、翻唱、现场等后缀，不能只看标题子串。
    return ' '.join(unicodedata.normalize('NFKC', value or '').casefold().split())


def _artist_set(value) -> frozenset[str]:
    names = set()
    for artist in value if isinstance(value, list) else [value]:
        if isinstance(artist, dict):
            artist = artist.get('name')
        if isinstance(artist, str):
            names.update(part.strip() for part in re.split(r'[/&、,;]', _music_name(artist)) if part.strip())
    return frozenset(names)


def _same_song(title: str, artist: str, other_title, other_artist) -> bool:
    if not title or not isinstance(other_title, str) or _music_name(title) != _music_name(other_title):
        return False
    artists = _artist_set(artist)
    return bool(artists) and artists == _artist_set(other_artist)


def _unique_match(rows, title: str, artist: str) -> str:
    ids = {
        str(row['id']).strip() for row in rows
        if isinstance(row, dict) and row.get('id') and _same_song(
            title, artist, row.get('name'), row.get('ar') or row.get('artists') or row.get('artist'),
        )
    }
    return ids.pop() if len(ids) == 1 else ''


async def _fetch_lrclib_lyric(client: httpx.AsyncClient, title: str, artist: str) -> dict | None:
    """开源 LRCLIB 同步歌词库兜底（覆盖无网易云 ID 的本地上传/英文/华语曲目）。"""
    params = {'track_name': title}
    if artist:
        params['artist_name'] = artist
    try:
        resp = await client.get(
            LRCLIB_SEARCH_URL,
            params=params,
            headers={'User-Agent': 'LoveSpace/3.1 (https://github.com/GByyhbot/love-space)'},
        )
        resp.raise_for_status()
        rows = resp.json()
        if not isinstance(rows, list):
            return None
        rows = [row for row in rows if isinstance(row, dict) and _same_song(
            title, artist, row.get('trackName'), row.get('artistName'))]
        for row in rows:
            if not isinstance(row, dict):
                continue
            synced = str(row.get('syncedLyrics') or '').strip()[:100000]
            if synced:
                return {'lrc': synced, 'translation': ''}
        for row in rows:
            if not isinstance(row, dict):
                continue
            plain = str(row.get('plainLyrics') or '').strip()[:100000]
            if plain:
                return {'lrc': plain, 'translation': ''}
    except (httpx.HTTPError, ValueError):
        pass
    return None


async def fetch_lyrics(provider: str, song_id: str = '', title: str = '', artist: str = '') -> dict:
    """多源获取同步歌词：网易云 ID → 歌名+歌手匹配网易云歌词 → 开源 LRCLIB 兜底。"""
    sid = (song_id or '').strip()
    clean_title = (title or '').strip()[:120]
    clean_artist = (artist or '').strip()[:120]
    if (provider or '').startswith('lx:'):
        provider = provider.split(':')[-1]
    valid_sid = (
        (provider or '').lower() in ('netease', 'gdstudio', 'meting', '')
        and sid.isascii() and sid.isdecimal() and 1 <= len(sid) <= 20
    )
    via_go = provider in music_lx.PLATFORMS and sid.startswith('go:')
    if not valid_sid and not via_go and not clean_title:
        return {'lrc': '', 'translation': ''}

    cache_key = f'{provider}|{sid}|{clean_title.lower()}|{clean_artist.lower()}'
    stamp = time.time()
    with _LYRICS_CACHE_LOCK:
        hit = _LYRICS_CACHE.get(cache_key)
        if hit and stamp - hit[0] < 600:
            return hit[1]

    result = None
    async with httpx.AsyncClient(transport=music_transport(), timeout=8.0, trust_env=False, follow_redirects=True) as client:
        if via_go:
            try:
                lyric = await music_lx.lyrics(client, provider, sid)
                if lyric:
                    result = {'lrc': lyric, 'translation': ''}
            except Exception:
                log.debug('平台歌词暂不可用')
        # 1. 有网易云数字 ID：直查网易云/自建/GDStudio 歌词
        if valid_sid:
            result = await _fetch_netease_lyric_by_id(client, sid)

        # 2. 无 ID 或未查到歌词，但有歌名：通过网易云/GDStudio 按歌名+歌手反查 ID 再取歌词
        if (result is None or not result.get('lrc')) and clean_title:
            query = f'{clean_title} {clean_artist}'.strip()
            try:
                found = await _search_netease_direct(client, query, 3)
                if not found:
                    found = await _search_gdstudio(client, query, 3)
                for cand in found:
                    cid = str(cand.get('id') or '').strip()
                    if not _same_song(clean_title, clean_artist, cand.get('title'), cand.get('artist')):
                        continue
                    if cid.isdecimal() and cid != sid:
                        r2 = await _fetch_netease_lyric_by_id(client, cid)
                        if r2 and r2.get('lrc'):
                            result = r2
                            break
            except Exception:
                pass

        # 3. 开源 LRCLIB 同步歌词兜底
        if (result is None or not result.get('lrc')) and clean_title:
            r3 = await _fetch_lrclib_lyric(client, clean_title, clean_artist)
            if r3 and r3.get('lrc'):
                result = r3

    if result is None:
        if valid_sid and not clean_title:
            raise RuntimeError('歌词服务暂时不可用')
        final = {'lrc': '', 'translation': ''}
    else:
        final = result
    with _LYRICS_CACHE_LOCK:
        _LYRICS_CACHE[cache_key] = (stamp, final)
        if len(_LYRICS_CACHE) > 200:
            for old in sorted(_LYRICS_CACHE, key=lambda k: _LYRICS_CACHE[k][0])[:100]:
                _LYRICS_CACHE.pop(old, None)
    return final


async def check_song_downloadable(
    *,
    provider: str = 'netease',
    song_id: str = '',
    fallback_url: str = '',
) -> dict:
    """实际探测一首歌是否能拉取到有效音频流（非 HTML/404 拦截页）。"""
    async with httpx.AsyncClient(
        transport=music_transport(),
        timeout=httpx.Timeout(12.0, connect=6.0),
        trust_env=False,
        follow_redirects=True,
    ) as client:
        candidates = await resolve_audio_candidates(
            client, provider=provider, song_id=song_id, fallback_url=fallback_url,
        )
        for url in candidates:
            try:
                hdrs = dict(_NETEASE_HEADERS) if ('163.com' in url or '126.net' in url) else {'User-Agent': 'LoveSpace/1.0'}
                async with client.stream('GET', url, headers=hdrs) as resp:
                    if resp.status_code >= 400:
                        continue
                    ct = (resp.headers.get('content-type') or '').lower()
                    if 'text/html' in ct or 'application/json' in ct:
                        continue
                    head = b''
                    async for chunk in resp.aiter_bytes(4096):
                        head += chunk
                        if len(head) >= 64:
                            break
                    fmt = sniff_audio_format(head[:32], ct)
                    if fmt:
                        return {'downloadable': True, 'mime': fmt[0], 'reason': '可下载完整音频'}
            except Exception:
                continue
    return {
        'downloadable': False,
        'mime': '',
        'reason': '当前线路无法下载（可能为 VIP 专属曲目，请在「音乐设置」配置自建 API 或网易云 Cookie）',
    }


async def search_online_music(q: str, limit: int = 20, source: str = '') -> dict:
    """统一在线搜歌入口：按配置优先网易云/开源服务，失败自动降级兜底。"""
    term = (q or '').strip()[:80]
    if not term:
        return {'items': [], 'provider': get_provider()}
    limit = max(1, min(30, limit))
    provider = (source or get_provider()).strip().lower()
    if provider not in VALID_PROVIDERS:
        return {'provider': provider, 'items': [], 'error': '不支持的曲库来源'}
    api_base = get_api_base()
    automatic = (not source and provider == 'netease' and not load_saved_config().get('provider')
                 and not os.getenv('MUSIC_PROVIDER'))
    script = load_saved_config().get('lx_script', '')
    key = f'{script}|{provider}|{automatic}|{api_base}|{music_lx.gateway()}|{term}|{limit}'
    stamp = time.time()
    with _SEARCH_CACHE_LOCK:
        hit = _SEARCH_CACHE.get(key)
    if hit and stamp - hit[0] < 600:
        _, cached_items, cached_provider = hit
        return {'items': _annotate_library_status(cached_items), 'provider': cached_provider}

    items: list[dict] = []
    used_provider = provider
    last_err = None
    try:
        async with httpx.AsyncClient(transport=music_transport(), timeout=10.0, trust_env=False, follow_redirects=True) as client:
            if provider in music_lx.SOURCES:
                items = await music_lx.search(client, provider, term, limit, music_url, direct=bool(script))
            elif provider == 'meting':
                if not api_base:
                    return {'provider': provider, 'items': [], 'error': '请先配置 Meting 接口地址'}
                items = await _search_self_hosted(client, term, limit, api_base, provider)
            elif provider == 'gdstudio':
                items = await _search_gdstudio(client, term, limit)
            elif provider == 'itunes':
                items = await _search_itunes(client, term, limit)
            else:
                # Explicit searches stay on the selected platform, even on empty results.
                if api_base and 'meting' not in api_base.lower():
                    try:
                        items = await _search_self_hosted(client, term, limit, api_base, provider)
                    except Exception as exc:
                        last_err = exc
                if not items:
                    try:
                        items = await _search_netease_direct(client, term, limit)
                    except Exception as exc:
                        last_err = exc
                if automatic and not items:
                    try:
                        items = await _search_gdstudio(client, term, limit)
                        if items:
                            used_provider = 'gdstudio'
                    except Exception as exc:
                        last_err = exc
                if automatic and not items:
                    items = await _search_itunes(client, term, limit)
                    if items:
                        used_provider = 'itunes'
    except Exception as exc:
        last_err = exc
        log.warning('music search client error: %s', exc)

    if not items and last_err is not None:
        return {'items': [], 'provider': used_provider,
                'error': '在线音乐暂时连不上，请稍后重试或从歌单里挑一首'}

    if script in lx_runtime.SCRIPTS:
        for item in items:
            platform = item.get('provider')
            if platform in lx_runtime.PLATFORMS:
                item['provider'] = f'lx:{script}:{platform}'
                item['preview'] = ''
    with _SEARCH_CACHE_LOCK:
        _SEARCH_CACHE[key] = (stamp, items, used_provider)
        if len(_SEARCH_CACHE) > 200:
            for old in sorted(_SEARCH_CACHE, key=lambda k: _SEARCH_CACHE[k][0])[:100]:
                _SEARCH_CACHE.pop(old, None)
    return {'items': _annotate_library_status(items), 'provider': used_provider}


async def _resolve_unblock_candidates(
    client: httpx.AsyncClient,
    title: str,
    artist: str = '',
) -> list[str]:
    """借鉴 UnblockNeteaseMusic 多源解灰思路：按歌名+歌手在开源聚合多源（酷我/JOOX/酷狗/咪咕）匹配完整版直链。"""
    clean_title = (title or '').strip()
    if not clean_title or not _artist_set(artist):
        return []
    term = f'{clean_title} {artist.strip()}'
    cache_key = (_CONFIG_VERSION, clean_title.lower(), artist.strip().lower())
    now_mono = time.monotonic()
    with _RESOLVE_CACHE_LOCK:
        hit = _UNBLOCK_CACHE.get(cache_key)
    if hit and (now_mono - hit[0]) < RESOLVE_CACHE_TTL_SEC:
        return list(hit[1])

    urls: list[str] = []
    for src in UNBLOCK_SOURCES:
        try:
            resp = await client.get(
                GDSTUDIO_API_URL,
                params={'types': 'search', 'source': src, 'name': term, 'count': 5, 'pages': 1},
                headers={'User-Agent': _NETEASE_HEADERS['User-Agent']},
            )
            if resp.status_code != 200:
                continue
            rows = resp.json()
            if not isinstance(rows, list) or not rows:
                continue
            best = _unique_match(rows, clean_title, artist)
            if not best:
                continue
            u_resp = await client.get(
                GDSTUDIO_API_URL,
                params={'types': 'url', 'source': src, 'id': best, 'br': '320'},
                headers={'User-Agent': _NETEASE_HEADERS['User-Agent']},
            )
            if u_resp.status_code == 200:
                payload = u_resp.json()
                u = music_url(str(payload.get('url') or ''), allow_http_cdn=True) if isinstance(payload, dict) else ''
                if u:
                    urls.append(u)
                    # 早停：拿到首个可用完整候选即停止请求后续解灰源
                    break
        except Exception as exc:
            log.debug('unblock candidate (%s) failed: %s', src, exc)
    if urls:
        with _RESOLVE_CACHE_LOCK:
            _UNBLOCK_CACHE[cache_key] = (time.monotonic(), tuple(urls))
            if len(_UNBLOCK_CACHE) > _RESOLVE_CACHE_MAX:
                for old in sorted(_UNBLOCK_CACHE, key=lambda k: _UNBLOCK_CACHE[k][0])[:_RESOLVE_CACHE_MAX // 2]:
                    _UNBLOCK_CACHE.pop(old, None)
    return urls


def _looks_like_trial_clip(audio_bytes: bytes, expected_dur: int) -> bool:
    """判定是否为 30 秒 VIP 试听片段（期望时长 >=90s 但音频体积 < 950KB）。"""
    if expected_dur >= 90 and len(audio_bytes) < TRIAL_MAX_BYTES:
        return True
    return False


async def _find_netease_song_id_via_api(
    client: httpx.AsyncClient,
    api_base: str,
    title: str,
    artist: str = '',
) -> str:
    """当旧歌曲缺少 song_id（如历史 iTunes 试听入库）时，通过自建 API 反查最匹配的网易云 ID。"""
    clean_title = (title or '').strip()
    if not clean_title or not _artist_set(artist):
        return ''
    queries = [f'{clean_title} {artist.strip()}', clean_title]
    cookie = get_netease_cookie()
    for q in queries:
        try:
            resp = await _ncm_api_call(
                client, api_base, '/cloudsearch', {'keywords': q, 'limit': 5, 'type': 1}, cookie,
            )
            if resp.status_code != 200:
                continue
            songs = (resp.json().get('result') or {}).get('songs') or []
            best_id = _unique_match(songs, clean_title, artist)
            if best_id:
                return best_id
        except Exception as exc:
            log.debug('cloudsearch song_id lookup failed (%s): %s', q, exc)
    return ''


async def resolve_audio_candidates(
    client: httpx.AsyncClient,
    *,
    provider: str = '',
    song_id: str = '',
    fallback_url: str = '',
    title: str = '',
    artist: str = '',
    include_unblock: bool = False,
) -> list[str]:
    """解析歌曲的可播放/可下载音频地址候选列表（完整源优先，试听源垫底，支持多源解灰）。"""
    full_candidates: list[str] = []
    fallback_candidates: list[str] = []
    api_base = get_api_base()
    prov = (provider or get_provider()).strip().lower()
    sid = (song_id or '').strip()

    def _add(target: list[str], u: str):
        if u and u not in full_candidates and u not in fallback_candidates:
            target.append(u)

    if prov.startswith('lx:'):
        try:
            _, name, platform = prov.split(':')
            raw = await lx_runtime.resolve(name, platform, sid, title, artist, get_quality())
            parsed = urlparse(raw)
            cdns = ('.kuwo.cn', '.kugou.com', '.kugou.net', '.126.net', '.163.com',
                    '.qqmusic.qq.com', '.migu.cn', '.tc.qq.com', '.bilivideo.com',
                    '.haitangw.net', '.haitangw.cc', '.nxinxz.com', '.sayqz.com')
            if (parsed.scheme in ('http', 'https') and parsed.username is None
                    and parsed.port in (None, 80, 443) and (parsed.hostname or '').endswith(cdns)
                    and len(raw) <= 4096):
                return [raw]
        except Exception:
            log.info('LX 解析不可用: %s', prov)
        return []

    if prov in music_lx.PLATFORMS:
        try:
            resolved = await music_lx.resolve(client, prov, sid, get_quality())
            url = music_url(resolved, max_len=4096, allow_http_cdn=True)
            return [url] if url else []
        except Exception:
            log.debug('平台音源暂不可用: %s', prov)
            return []

    quality = get_quality()
    has_cookie = bool(get_netease_cookie())
    cache_key = (
        _CONFIG_VERSION,
        prov,
        sid,
        title.strip().lower(),
        artist.strip().lower(),
        fallback_url,
        bool(include_unblock),
        api_base,
        quality,
        has_cookie,
    )
    now_mono = time.monotonic()
    with _RESOLVE_CACHE_LOCK:
        cached = _RESOLVE_CACHE.get(cache_key)
    if cached and (now_mono - cached[0]) < RESOLVE_CACHE_TTL_SEC:
        return list(cached[1])

    # 0. 旧歌缺少网易云 ID（例如早期 iTunes 30 秒试听记录）时，先通过自建 API 反查网易云 ID
    if not sid and title.strip() and api_base and prov in ('netease', 'itunes', ''):
        sid = await _find_netease_song_id_via_api(client, api_base, title, artist)
        if sid and prov == 'itunes':
            prov = 'netease'

    # 1. 按请求 ID 取原曲，不能直接取批量响应中的第一首。
    if api_base and sid and prov in ('netease', ''):
        cookie = get_netease_cookie()
        try:
            resp = await _ncm_api_call(
                client, api_base, '/song/url/v1', {'id': sid, 'level': get_quality()}, cookie,
            )
            if resp.status_code == 200:
                data = resp.json().get('data') or []
                entry = next((item for item in data if isinstance(item, dict)
                              and str(item.get('id')) == sid), None)
                if entry:
                    u = music_url(str(entry.get('url') or ''), allow_http_cdn=True)
                    try:
                        size_bytes = int(entry.get('size') or 0)
                    except (TypeError, ValueError):
                        size_bytes = 0
                    is_trial = bool(entry.get('freeTrialInfo')) or (0 < size_bytes < TRIAL_MAX_BYTES)
                    if u and not is_trial:
                        _add(full_candidates, u)
                    elif u:
                        _add(fallback_candidates, u)
        except Exception as exc:
            log.debug('self-hosted song url resolve failed: %s', type(exc).__name__)

    # /song/url/match 仅返回其他平台的裸链接，无法确认演唱者和版本，跳过。
    # 3. 开源 GDStudio 网易云解析（仅当自建源未拿到完整音频时才请求，避免无谓阻塞）
    if not full_candidates and sid and prov in ('netease', 'gdstudio', ''):
        try:
            resp = await client.get(
                GDSTUDIO_API_URL,
                params={'types': 'url', 'source': 'netease', 'id': sid, 'br': '320'},
                headers={'User-Agent': _NETEASE_HEADERS['User-Agent']},
            )
            if resp.status_code == 200:
                payload = resp.json()
                u = music_url(str(payload.get('url') or ''), allow_http_cdn=True) if isinstance(payload, dict) else ''
                _add(full_candidates, u)
        except Exception as exc:
            log.debug('gdstudio url resolve failed: %s', exc)

    # 原平台候选排在前面。仅当主源未拿到完整音频时才触发多源解灰（酷我/JOOX/酷狗/咪咕），优先于外链 30 秒试听
    if include_unblock and title and not full_candidates:
        for u in await _resolve_unblock_candidates(client, title, artist):
            _add(full_candidates, u)

    # 4. 网易云官方外链（VIP 曲目会返回 30 秒试听，放在完整解灰源之后兜底）
    if sid and prov in ('netease', ''):
        _add(fallback_candidates, f'https://music.163.com/song/media/outer/url?id={sid}.mp3')

    # 5. 传入的 fallback_url（如历史 iTunes preview 或已知直链）
    outer = re.search(r'music\.163\.com/song/media/outer/url\?[^#]*?\bid=(\d+)', fallback_url or '')
    if not outer or not sid or (prov in ('netease', 'gdstudio', '') and outer.group(1) == sid):
        _add(fallback_candidates, music_url(fallback_url, allow_http_cdn=True))

    result = full_candidates + fallback_candidates
    if full_candidates:
        with _RESOLVE_CACHE_LOCK:
            _RESOLVE_CACHE[cache_key] = (time.monotonic(), tuple(result))
            if len(_RESOLVE_CACHE) > _RESOLVE_CACHE_MAX:
                for old in sorted(_RESOLVE_CACHE, key=lambda k: _RESOLVE_CACHE[k][0])[:_RESOLVE_CACHE_MAX // 2]:
                    _RESOLVE_CACHE.pop(old, None)
    return result


def sniff_audio_format(head: bytes, content_type: str = '') -> tuple[str, str] | None:
    """通过魔数嗅探音频格式，返回 (mime, ext)；HTML/非音频返回 None。"""
    if not head or len(head) < 4:
        return None
    # 明确拦截 HTML / JSON / XML 错误页
    stripped = head.lstrip()[:16].lower()
    if stripped.startswith((b'<!doctype', b'<html', b'<?xml', b'{', b'[')):
        return None
    if head[:3] == b'ID3' or (len(head) > 1 and head[0] == 0xFF and (head[1] & 0xE0) == 0xE0):
        return ('audio/mpeg', '.mp3')
    if len(head) >= 8 and head[4:8] == b'ftyp':
        return ('audio/mp4', '.m4a')
    if head[:4] == b'fLaC':
        return ('audio/flac', '.flac')
    if head[:4] == b'OggS':
        return ('audio/ogg', '.ogg')
    if len(head) >= 12 and head[:4] == b'RIFF' and head[8:12] == b'WAVE':
        return ('audio/wav', '.wav')
    if head[:4] == b'\x1a\x45\xdf\xa3':
        return ('audio/webm', '.webm')
    if len(head) > 1 and head[0] == 0xFF and (head[1] & 0xF0) == 0xF0:
        return ('audio/aac', '.aac')
    ct = (content_type or '').split(';')[0].strip().lower()
    if ct in ('audio/mpeg', 'audio/mp3'):
        return ('audio/mpeg', '.mp3')
    if ct in ('audio/mp4', 'audio/x-m4a', 'audio/m4a'):
        return ('audio/mp4', '.m4a')
    if ct == 'audio/flac':
        return ('audio/flac', '.flac')
    if ct == 'audio/ogg':
        return ('audio/ogg', '.ogg')
    if ct == 'audio/aac':
        return ('audio/aac', '.aac')
    return None


def _probe_music(path: Path) -> tuple[int, str, str]:
    if shutil.which('ffprobe'):
        try:
            out = subprocess.run(
                ['ffprobe', '-v', 'error', '-show_entries', 'format=duration:format_tags=title,artist',
                 '-of', 'json', str(path)],
                capture_output=True, encoding='utf-8', timeout=20, check=False)
            if out.returncode == 0:
                fmt = json.loads(out.stdout).get('format') or {}
                tags = {k.lower(): str(v).strip() for k, v in (fmt.get('tags') or {}).items()}
                duration = str(fmt.get('duration') or '')
                seconds = int(float(duration)) if re.fullmatch(r'\d+(?:\.\d+)?', duration) else 0
                return min(86400, seconds), tags.get('title', ''), tags.get('artist', '')
        except (OSError, subprocess.SubprocessError, ValueError, TypeError):
            pass
    return 0, '', ''


def _check_music_identity(title: str, artist: str, dur: int, actual: tuple[int, str, str]):
    seconds, tagged_title, tagged_artist = actual
    if tagged_title and _music_name(title) != _music_name(tagged_title):
        raise RuntimeError('音频文件中的歌名不符，已停止入库')
    if artist and tagged_artist:
        expected_artists = _artist_set(artist)
        actual_artists = _artist_set(tagged_artist)
        if expected_artists and actual_artists and not (expected_artists & actual_artists):
            raise RuntimeError('音频文件中的歌手不符，已停止入库')
    if dur >= 90 and seconds and abs(seconds - dur) > max(8, dur * 0.04):
        raise RuntimeError('音频时长与所选曲目不符，已停止入库，请换一个版本')


def song_source_key(provider: str, song_id: str, title: str, artist: str) -> str:
    prov = (provider or '').strip().lower()
    if prov.startswith('lx:'):
        parts = prov.split(':')
        if len(parts) >= 3 and parts[2]:
            prov = parts[2]
    sid = (song_id or '').strip()
    if prov == 'gdstudio':
        # GDStudio search is pinned to NetEase IDs. Reuse existing library entries.
        prov = 'netease'
    if prov and sid:
        return f'{prov}:{sid}'
    return f'meta:{(title or "").strip().lower()}|{(artist or "").strip().lower()}'


def find_existing_library_song(c, *, source_key: str, sha256: str = '') -> dict | None:
    """在音乐（kind='music'）中查找已入库的同一首歌（含有效本地媒体）。"""
    rows = c.execute(
        "SELECT id, body FROM records WHERE kind='music' AND deleted IS NULL ORDER BY created DESC"
    ).fetchall()
    for r in rows:
        try:
            body = json.loads(r['body'])
        except (TypeError, ValueError):
            continue
        song = body.get('song') if isinstance(body.get('song'), dict) else {}
        mids = body.get('media') if isinstance(body.get('media'), list) else []
        mid = str(song.get('mid') or (mids[0] if mids else '') or '').strip()
        if not mid:
            continue
        existing_key = str(song.get('source_key') or '').strip()
        if not existing_key:
            existing_key = song_source_key(
                str(song.get('provider') or ''),
                str(song.get('song_id') or ''),
                str(song.get('title') or body.get('title') or ''),
                str(song.get('artist') or body.get('content') or ''),
            )
        if (source_key and existing_key == source_key) or (sha256 and song.get('sha256') == sha256):
            media = c.execute("SELECT * FROM media WHERE id=? AND zone='music' AND attached=1",
                              (mid,)).fetchone()
            if not media or not music_drop.valid_original(media, song.get('sha256')):
                continue
            return {
                'record_id': r['id'], 'mid': mid, 'sha256': song.get('sha256') or '',
                'dur': int(body.get('dur') or song.get('dur') or 0),
                'title': str(song.get('title') or body.get('title') or ''),
                'artist': str(song.get('artist') or body.get('content') or ''),
            }
    return None


def _attach_mid_to_record(c, rid: str, mid: str, dur: int, source_key: str, sha256: str):
    """把下载好的本地媒体 mid 回填到发起记录（music / chat / post）。"""
    row = c.execute('SELECT * FROM records WHERE id=? AND deleted IS NULL', (rid,)).fetchone()
    if not row:
        return
    body = db.body_decode(row)
    changed = False
    if isinstance(body.get('song'), dict):
        if body['song'].get('mid') != mid:
            body['song'].pop('sha256', None)
            body['song']['mid'] = mid
            changed = True
        if dur > 0 and body['song'].get('dur') != dur:
            body['song']['dur'] = dur
            changed = True
        if source_key and not body['song'].get('source_key'):
            body['song']['source_key'] = source_key
            changed = True
        if sha256 and body['song'].get('sha256') != sha256:
            body['song']['sha256'] = sha256
            changed = True
    if row['kind'] == 'music':
        mids = list(body.get('media') or [])
        if mid not in mids:
            mids.insert(0, mid)
            body['media'] = mids
            changed = True
        if dur > 0 and body.get('dur') != dur:
            body['dur'] = dur
            changed = True
    if changed:
        c.execute(
            'UPDATE records SET body=?, updated=? WHERE id=?',
            (db.body_encode(row['kind'], row['id'], body), now(), rid),
        )


async def import_song_to_library(
    *,
    owner_id: str,
    title: str,
    artist: str = '',
    album: str = '',
    provider: str = '',
    song_id: str = '',
    src: str = '',
    art: str = '',
    dur: int = 0,
    add_to_playlist: bool = True,
    target_record_id: str = '',
    audition: bool = False,
) -> dict:
    """下载在线音乐到媒体库（zone='music'）并自动去重写入音乐。"""
    clean_title = (title or '').strip()[:120] or '未命名'
    clean_artist = (artist or '').strip()[:200]
    prov = (provider or '').strip().lower()
    sid = (song_id or '').strip()[:64]
    safe_src = music_url(src)
    safe_art = music_url(art)
    skey = song_source_key(prov, sid, clean_title, clean_artist)

    def reuse(c, existing):
        _check_music_identity(clean_title, clean_artist, dur,
                              (existing['dur'], existing['title'], existing['artist']))
        if target_record_id and target_record_id != existing['record_id']:
            _attach_mid_to_record(c, target_record_id, existing['mid'], existing['dur'], skey,
                                  existing['sha256'])
            db.bump_shared(c)
        length = existing['dur'] or dur
        return {
            'mid': existing['mid'], 'record_id': existing['record_id'], 'dur': length,
            'deduplicated': True,
            'song': {'title': clean_title, 'artist': clean_artist, 'mid': existing['mid'],
                     'src': safe_src, 'art': safe_art, 'dur': length,
                     'provider': prov, 'song_id': sid},
        }

    # 1. 无需下载的命中直接复用。回填记录时，查重和写入共用事务。
    if not audition:
        with connect() as c:
            if target_record_id:
                c.execute('BEGIN IMMEDIATE')
            existing = find_existing_library_song(c, source_key=skey)
            if existing:
                return reuse(c, existing)

    # 2. 解析并下载音频（检测到 30 秒试听片段时自动触发多源解灰拿完整版）
    audio_bytes: bytes | None = None
    detected: tuple[str, str] | None = None
    trial_backup: tuple[bytes, tuple[str, str]] | None = None

    async def _try_download_list(client: httpx.AsyncClient, urls: list[str]):
        nonlocal audio_bytes, detected, trial_backup
        for url in urls:
            try:
                headers = dict(_NETEASE_HEADERS) if ('163.com' in url or '126.net' in url) else {'User-Agent': _NETEASE_HEADERS['User-Agent']}
                async with client.stream('GET', url, headers=headers) as resp:
                    if resp.status_code >= 400:
                        continue
                    buf = bytearray()
                    too_big = False
                    async for chunk in resp.aiter_bytes(64 * 1024):
                        buf.extend(chunk)
                        if len(buf) > MAX_MUSIC_DOWNLOAD_BYTES:
                            too_big = True
                            break
                    if too_big or len(buf) < 1024:
                        continue
                    fmt = sniff_audio_format(bytes(buf[:32]), resp.headers.get('content-type') or '')
                    if not fmt:
                        continue
                    raw = bytes(buf)
                    if (url == safe_src and prov == 'itunes') or (urlparse(url).hostname or '').endswith('.itunes.apple.com'):
                        # Apple 搜索只提供试听，不能以文件大小认定为完整曲目。
                        continue
                    if _looks_like_trial_clip(raw, dur):
                        if trial_backup is None:
                            trial_backup = (raw, fmt)
                        continue
                    audio_bytes = raw
                    detected = fmt
                    return
            except Exception as exc:
                log.debug('music download candidate failed: %s', type(exc).__name__)

    async with httpx.AsyncClient(
        transport=music_transport(),
        timeout=httpx.Timeout(30.0, connect=10.0),
        trust_env=False,
        follow_redirects=True,
    ) as client:
        candidates = await resolve_audio_candidates(
            client, provider=prov, song_id=sid, fallback_url=safe_src,
            title=clean_title, artist=clean_artist, include_unblock=False,
        )
        await _try_download_list(client, candidates)
        # 若主源失败或仅返回 30 秒 VIP 试听，自动走多源解灰（酷我/JOOX/酷狗/咪咕）拿完整版
        if not audio_bytes and clean_title and prov not in music_lx.PLATFORMS and not prov.startswith('lx:'):
            unblock_urls = await _resolve_unblock_candidates(client, clean_title, clean_artist)
            if unblock_urls:
                await _try_download_list(client, unblock_urls)

    if not audio_bytes and prov.startswith('lx:'):
        raise RuntimeError('该洛雪脚本未能获取完整音频，请切换脚本或选择平台直连后重新搜索')
    if not audio_bytes and prov in music_lx.PLATFORMS:
        raise RuntimeError('该版本暂时无法获取完整音频，请检查平台权限或手动更换音源')
    if not audition and not audio_bytes and trial_backup is not None:
        audio_bytes, detected = trial_backup

    if not audio_bytes or not detected:
        raise RuntimeError('未能获取到可下载的完整音频（可在「音乐设置」配置自建网易云 API 与 Cookie）')

    mime, ext = detected
    digest = hashlib.sha256(audio_bytes).hexdigest()

    # 3. 先检测临时文件，避免在数据库写锁内等待 ffprobe。
    ts = now()
    mid = db.uid()
    folder = db.media_dir('' if audition else 'music', mime, ts)
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / ("." + mid + ".part")
    try:
        target.write_bytes(audio_bytes)
        actual = await asyncio.to_thread(_probe_music, target)
        if _looks_like_trial_clip(audio_bytes, dur) and not actual[0]:
            raise RuntimeError('音频疑似试听片段，无法确认完整时长，已停止入库')
        _check_music_identity(clean_title, clean_artist, dur, actual)
    except BaseException:
        target.unlink(missing_ok=True)
        raise
    final_dur = actual[0] or max(0, min(86400, int(dur or 0)))
    safe_filename = ((clean_artist + ' - ' if clean_artist else '') + clean_title).replace('/', '_').replace('\\', '_') + ext

    song_meta = {
        'title': clean_title,
        'artist': clean_artist,
        'mid': mid,
        'src': safe_src,
        'art': safe_art,
        'dur': final_dur,
        'provider': prov,
        'song_id': sid,
        'source_key': skey,
        'sha256': digest,
    }

    if audition:
        # 试听只写入本人未挂载的临时区，取消后由现有孤儿附件清理任务回收。
        staged = folder / (mid + ext)
        try:
            target.rename(staged)
        finally:
            target.unlink(missing_ok=True)
        try:
            with connect() as c:
                c.execute('INSERT INTO media(id,owner,name,mime,size,ext,created,duration) VALUES (?,?,?,?,?,?,?,?)',
                          (mid, owner_id, safe_filename, mime, len(audio_bytes), ext, ts, final_dur))
        except Exception:
            staged.unlink(missing_ok=True)
            raise
        return {'mid': mid, 'song': song_meta}

    published = None
    try:
        with connect() as c:
            c.execute('BEGIN IMMEDIATE')
            # 下载期间另一请求可能已完成提交。拿到写锁后再按来源和内容确认。
            existing = find_existing_library_song(c, source_key=skey, sha256=digest)
            if existing:
                return reuse(c, existing)
            published = db.publish_music(c, target, safe_filename, ext)
            c.execute(
                'INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone,music_file,duration)'
                ' VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                (mid, owner_id, published.name, mime, len(audio_bytes), ext, ts, 1, 'music', published.name, final_dur or None),
            )
            playlist_rid = ''
            if target_record_id:
                _attach_mid_to_record(c, target_record_id, mid, final_dur, skey, digest)
                trow = c.execute('SELECT kind FROM records WHERE id=?', (target_record_id,)).fetchone()
                if trow and trow['kind'] == 'music':
                    playlist_rid = target_record_id

            if add_to_playlist and not playlist_rid:
                playlist_rid = db.uid()
                body = {
                    'title': clean_title,
                    'content': clean_artist,
                    'media': [mid],
                    'dur': final_dur,
                    'song': song_meta,
                }
                c.execute(
                    'INSERT INTO records(id,kind,author,body,created,updated,deleted,published)'
                    ' VALUES (?,?,?,?,?,?,NULL,?)',
                    (playlist_rid, 'music', owner_id, dumps(body), ts, ts, ts),
                )
            db.bump_shared(c)
    except BaseException:
        if published is not None and published.exists() and db.same_music(published, target):
            published.unlink()
        raise
    finally:
        target.unlink(missing_ok=True)

    log.info('在线音乐已自动下载入库：%s - %s (mid=%s, record=%s)', clean_title, clean_artist, mid, playlist_rid)
    return {
        'mid': mid,
        'record_id': playlist_rid,
        'dur': final_dur,
        'deduplicated': False,
        'song': {
            'title': clean_title,
            'artist': clean_artist,
            'mid': mid,
            'src': safe_src,
            'art': safe_art,
            'dur': final_dur,
            'provider': prov,
            'song_id': sid,
        },
    }


def schedule_auto_download(
    *,
    owner_id: str,
    target_record_id: str,
    record_kind: str,
    song: dict,
) -> bool:
    """在后台线程触发在线音乐自动下载入库（防并发重复下载）。"""
    if not auto_download_enabled():
        return False
    if not isinstance(song, dict) or song.get('mid'):
        return False
    src = str(song.get('src') or '').strip()
    sid = str(song.get('song_id') or '').strip()
    if not src and not sid:
        return False
    skey = song_source_key(
        str(song.get('provider') or ''),
        sid,
        str(song.get('title') or ''),
        str(song.get('artist') or ''),
    )
    inflight_key = f'{target_record_id}:{skey}'
    with _INFLIGHT_LOCK:
        if inflight_key in _INFLIGHT_DOWNLOADS:
            return False
        _INFLIGHT_DOWNLOADS.add(inflight_key)

    def _run():
        try:
            asyncio.run(import_song_to_library(
                owner_id=owner_id,
                title=str(song.get('title') or ''),
                artist=str(song.get('artist') or ''),
                provider=str(song.get('provider') or ''),
                song_id=sid,
                src=src,
                art=str(song.get('art') or ''),
                dur=int(song.get('dur') or 0),
                add_to_playlist=(record_kind != 'music'),
                target_record_id=target_record_id,
            ))
        except Exception as exc:
            log.warning('后台自动下载在线音乐失败 (%s): %s', song.get('title'), exc)
        finally:
            with _INFLIGHT_LOCK:
                _INFLIGHT_DOWNLOADS.discard(inflight_key)

    t = threading.Thread(target=_run, name=f'music-dl-{target_record_id[:8]}', daemon=True)
    t.start()
    return True
