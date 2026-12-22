"""在线片源：把 NAS 上 happy-capy（:8788）这类 Capy Backend 的内容接进一起看。

那台服务本身是个**组件聚合器** —— `GET /api/v1/providers` 会列出它代理的全部内容源，
每个源都遵循同一套协议：

    /api/v1/providers/<源>/browse?category=…&page=1   → items[] + page/pageCount/total
    /api/v1/providers/<源>/search?q=…&page=1          → 同上
    /api/v1/providers/<源>/items/<id>                 → seasons[].episodes[].streamUrl
    /api/v1/stream/<签名>                              → video/mp4（红果）或 HLS（多数其它源）

所以这里不写死任何一家：服务地址由主人自己加，能用哪些源由主人自己勾。

**三层分工**（这是 2026-11 重构后的结构，别再把它们混回一坨）
  ① 契约层 `app/widgets.py`：上游字段 → 内部字段的归一化，纯函数、零状态。
     所有「猜字段」的规则只许写在那边，规范改别名时只改一处。
  ② 本文件：传输与编排 —— 请求、重试、缓存、健康度、签名分片代理。
  ③ 覆盖层 `drama_overlay`（settings 里另一张表）：本地改名/隐藏/排序/标签。
     上游负责「发现有哪些组件」，本地负责「怎么整理」，两者分开存才不会互冲。

上游 `hongguo.js` 之类只是 Capy 宿主的适配器（依赖 `Widget.*` 运行时），不是播放器，
前端完全不需要它 —— 只认本站的 `/api/dramas/…`。

**只有红果吐 mp4，其余多数是 HLS**。浏览器原生 <video> 播不了 m3u8（mpv 这类自带
解复用内核的才行），所以这层还要把播放列表里的分片/密钥/子列表 URI 改写成走本站的
签名代理，再交给前端的 hls.js 用 MSE 播。改写后的地址带 HMAC 签名，客户端无法伪造
成任意 URL —— 否则这个「分片代理」就成了一台人形 SSRF。

三个约束决定了这层必须留在服务端：

① **直链带签名且会过期**（token 里 `exp` 约 24 小时）。所以直链既不落库也不下发，
   只按「剧集号」现换现用 —— 客户端状态里只留服务、源、id 和集数。
② **服务只有内网入口**。手机在外网时连不到它，HTTPS 页面也不能直接播 http 视频。
   经本站转发后是同源，CSP 用 'self' 就够，也不必为它单独放开 media-src。
③ **服务地址是主人填的**。所以 base 要卡协议、卡长度、拒 userinfo，还要拦住回环地址，
   免得这个接口变成一台人形代理。
"""
import asyncio
import base64
import hashlib
import hmac
import ipaddress
import json
import logging
import os
import re
import threading
import time
from urllib.parse import quote, urljoin, urlsplit

import httpx

from . import db, watch_shared, widgets
from .security import secret_key

log = logging.getLogger('love.space')

DEFAULT_BASE = os.environ.get('CAPY_BASE', 'http://192.168.31.95:8788').rstrip('/')
DEFAULT_TOKEN = os.environ.get('CAPY_TOKEN', '').strip()
DEFAULT_SERVICE_ID = 'capy'
DEFAULT_SERVICE_NAME = 'Capy'
DEFAULT_ENABLED = [f'{DEFAULT_SERVICE_ID}:hongguo']

SETTING_KEY = 'drama_sources'
# 本地覆盖层：上游负责「发现有哪些组件」，这里负责「怎么整理」。两者分开存，
# 上游增删组件不会冲掉主人的改名/隐藏/排序。
SETTING_OVERLAY = 'drama_overlay'

# 标识与上限的唯一定义搬到了 widgets（契约层），这里只做转发，
# 免得 main.py 的 `dramas.ITEM_RE` 等引用要跟着改。
ITEM_RE = widgets.ITEM_RE
SID_RE = widgets.SID_RE
PROVIDER_RE = widgets.PROVIDER_RE
EPISODE_MAX = widgets.EPISODE_MAX

# 详情里带全部分集的直链，一集 300KB 起步：缓存五分钟，够一轮播放反复换集
DETAIL_TTL = 300
# 组件清单变得少，但探测一次要等上游，缓存长一点
PROVIDERS_TTL = 300
# 列表页缓存：上游对同一分类连拉两次要 4 秒，来回翻页时不该再等一遍
LIST_TTL = 60
# 上游的诊断快照缓存。这份数据本身是上游**上一次全量诊断**的结果，变化很慢，
# 缓存两分钟纯粹是为了别在每次打开组件列表时都去要一遍。
DIAG_TTL = 120
# 诊断快照只是读一份本地 JSON，理论上百毫秒级；给 3 秒是为了跟组件探测
# 共用同一个「最坏等多久」上限 —— 两者是并发的，总上限不该因此变长。
DIAG_TIMEOUT = 3.0
# 一台服务最多等这么久；主人加的地址可能是台关着的机器
PROBE_TIMEOUT = 3.0
# 组件目录（含内建组件）跟组件清单一样，只有装/卸组件时才会变
COMPONENTS_TTL = 300
# 分片代理的签名有效期：一集通常几分钟，留足余量又不至于永久有效
PART_TTL = 6 * 3600
PART_PATH = '/api/drama-part?t='
PURPOSE_HLS_PART = b'love-space:hls-part:v1'
# 有些 CDN 会看 UA / Referer，不给就是 403
HLS_UA = ('Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36')
MAX_PLAYLIST = 2 * 1024 * 1024

_core = {}          # (base, provider, item_id) -> (expire_ts, detail)
_providers = {}     # base -> (expire_ts, [provider])
_list_cache = {}    # (base, provider, category, page, q, rank, use_proxy, plugin_key) -> (expire_ts, payload)
_stream_probe = {}  # (base, provider, item_id, ep) -> (expire_ts, url, is_hls)
# 组件健康度：(base, provider) -> {'ok','error','at','ms'}。只记最近一次结果，
# 不落库 —— 上游本来就是「说挂就挂、过会儿又好了」，历史留着没有意义。
_health = {}
# 上游诊断快照：(base) -> (expire_ts, {provider_id: net})。见 `diagnostics()`。
_diagnostics = {}
_components = {}    # base -> (expire_ts, [component])  组件目录（含内建）
_lock = threading.Lock()
_transport = None   # 测试注入 httpx.MockTransport
_part_key_cache = None


class DramaError(Exception):
    """上游不可用或返回了看不懂的东西；status 给调用方转成 HTTP 状态码。"""

    def __init__(self, message, status=502):
        super().__init__(message)
        self.status = status


def _validate_drama_redirect(target_url: str) -> None:
    from . import net_guard
    parts = urlsplit(target_url)
    host = (parts.hostname or '').lower()
    if parts.scheme not in ('http', 'https') or host in ('localhost', '::1', '0.0.0.0', 'metadata.google.internal'):
        raise DramaError('上游重定向到不安全地址', 403)
    try:
        if net_guard.is_loopback_or_metadata_ip(host):
            raise DramaError('上游重定向到不安全地址', 403)
    except ValueError:
        pass


def _client(proxy_url=None, *, capy=False, **kw):
    from . import net_guard
    kw.setdefault('timeout', httpx.Timeout(15.0, connect=8.0))
    kw.setdefault('follow_redirects', True)
    if kw.get('follow_redirects'):
        kw.setdefault('event_hooks', {'response': [net_guard.make_redirect_guard(_validate_drama_redirect)]})
    try:
        transport = _transport if _transport is not None else net_guard.watch_transport(proxy_url, capy=capy)
    except ValueError:
        raise DramaError('请检查服务端 WATCH_PROXY 配置', 403) from None
    return httpx.AsyncClient(trust_env=False, transport=transport, **kw)


def _with_token(url, token):
    if not token:
        return url
    sep = '&' if '?' in url else '?'
    return f'{url}{sep}token={quote(str(token), safe="")}'


def _note_health(base, provider, ok, message='', started=0.0):
    """记下某个组件最近一次请求的结果，给管理界面显示「这个源现在什么状态」。

    只留最后一次：上游的可用性是分钟级的，历史数据只会误导人。
    """
    if not provider:
        return
    with _lock:
        _health[(base, provider)] = {
            'ok': bool(ok),
            'error': '' if ok else str(message)[:120],
            'at': int(time.time()),
            'ms': int((time.time() - started) * 1000) if started else 0,
        }


def health_of(base, provider):
    with _lock:
        return dict(_health.get((base, provider)) or {})


async def _get_json(base, path, provider=None, token=''):
    """取一份 JSON。失败重试一次。

    上游是个爬虫聚合器，同一分类连拉两次，一次 4.5 秒一次 504 是常态。而这些都是
    GET、幂等、失败无副作用，所以「失败等 250ms 再试一次」的收益远大于成本：
    实测能把偶发 504 挡在用户看不到的地方。仍失败才向上抛。
    """
    started = time.time()
    last = None
    headers = {'Authorization': f'Bearer {token}'} if token else {}
    target = _with_token(base + path, token)
    for attempt in (0, 1):
        try:
            async with _client(capy=True, follow_redirects=False) as c:
                r = await c.get(target, headers=headers)
        except Exception as exc:                  # 上游没起来 / 网络不通
            last = ('连不上', exc)
            log.warning('drama upstream failed: %s%s (try %s) %s',
                        base, path, attempt + 1, exc)
        else:
            if 200 <= r.status_code < 300:
                try:
                    payload = r.json()
                except Exception:
                    _note_health(base, provider, False, '返回了非 JSON', started)
                    raise DramaError('片源服务返回了非 JSON 内容')
                _note_health(base, provider, True, started=started)
                return payload
            last = (f'HTTP {r.status_code}', r)
            log.warning('drama upstream %s%s -> %s', base, path, r.status_code)
            # 4xx 是「这条路本来就不通」，重试没有意义；5xx 才值得再敲一次
            if r.status_code < 500:
                _note_health(base, provider, False, f'HTTP {r.status_code}', started)
                raise DramaError('片源服务返回异常', 404)
        if attempt == 0:
            await asyncio.sleep(0.25)
    _note_health(base, provider, False, last[0] if last else '连不上', started)
    if last and isinstance(last[1], httpx.Response):
        raise DramaError('片源服务返回异常', 502)
    raise DramaError('片源服务暂时连不上')


async def _open_media(url, proxy_url=None, *, base='', token='', headers=None, timeout=12):
    """Re-evaluate routing on every hop. Never forward service credentials to a CDN."""
    service_chain = bool(base)
    for _ in range(6):
        parsed = urlsplit(url)
        own = service_chain and watch_shared._same_origin(url, base)
        service_chain = own
        local = watch_shared.is_private_or_lan_host(url)
        if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username is not None or (local and not own):
            raise DramaError('片源地址无效')
        request_headers = {'User-Agent': HLS_UA, 'Accept-Encoding': 'identity', **(headers or {})}
        if not own:
            request_headers = {k: v for k, v in request_headers.items()
                               if k.lower() not in ('authorization', 'proxy-authorization', 'host')}
        target = url
        if own and token:
            request_headers['Authorization'] = f'Bearer {token}'
            if 'token' not in httpx.URL(url).params:
                target = _with_token(url, token)
        client = _client(proxy_url=None if local or own else proxy_url, capy=own, follow_redirects=False,
                         timeout=httpx.Timeout(timeout, connect=8.0))
        try:
            resp = await client.send(client.build_request('GET', target, headers=request_headers), stream=True)
            if resp.status_code not in (301, 302, 303, 307, 308):
                return resp, client
            location = resp.headers.get('location')
            await resp.aclose()
            if not location:
                raise DramaError('片源跳转缺少地址')
            url = urljoin(url, location)
        except BaseException:
            await client.aclose()
            raise
        await client.aclose()
    raise DramaError('片源跳转次数过多')


async def _read_limited(chunks, limit=MAX_PLAYLIST):
    body = bytearray()
    async for chunk in chunks:
        if len(body) + len(chunk) > limit:
            raise DramaError('播放列表过大')
        body.extend(chunk)
    return bytes(body)


async def _read_media(url, proxy_url=None, **kw):
    resp, client = await _open_media(url, proxy_url, **kw)
    try:
        if resp.status_code >= 400:
            raise DramaError(f'上游 HTTP {resp.status_code}')
        return await _read_limited(resp.aiter_bytes()), str(resp.url)
    finally:
        await resp.aclose()
        await client.aclose()


async def _get_abs_json(url, proxy_url=None, token='', base=''):
    try:
        raw, final = await _read_media(url, proxy_url, base=base, token=token)
        data = json.loads(raw)
        if isinstance(data, dict):
            return data, final
    except (httpx.HTTPError, ValueError):
        pass
    raise DramaError('片源地址解析不出来')


# ── HLS 分片代理 ────────────────────────────────────────────────────────
def _part_key():
    """按用途派生一把签名钥匙；每次分片都去读 secret.key 太浪费，缓存住。"""
    global _part_key_cache
    if _part_key_cache is None:
        _part_key_cache = hmac.new(secret_key(), PURPOSE_HLS_PART,
                                   hashlib.sha256).digest()
    return _part_key_cache


def _b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode()


def _unb64(text):
    return base64.urlsafe_b64decode(text + '=' * (-len(text) % 4))


def sign_part(url, referer='', use_proxy=False):
    """把一条分片地址签成短 token；客户端改不动，也不能自己造新地址。

    这里不做「任意 URL 代理」：token 只能由服务端从上游播放列表里读出来后签发，
    攻击者拿不到密钥就拼不出合法 token，SSRF 的口子才算真的堵上。
    """
    body = json.dumps({'u': url, 'r': referer, 'p': bool(use_proxy),
                       'x': int(time.time()) + PART_TTL},
                      separators=(',', ':')).encode()
    payload = _b64(body)
    sig = _b64(hmac.new(_part_key(), payload.encode(), hashlib.sha256).digest()[:12])
    return payload + '.' + sig


def verify_part(token):
    try:
        payload, sig = str(token or '').split('.', 1)
        want = hmac.new(_part_key(), payload.encode(), hashlib.sha256).digest()[:12]
        if not hmac.compare_digest(want, _unb64(sig)):
            return None
        data = json.loads(_unb64(payload))
        if int(data['x']) < int(time.time()):
            return None
        url = str(data['u'])
        parts = urlsplit(url)
        # 再兜一层：只放行 http(s)、不带账号密码、有主机名
        if parts.scheme not in ('http', 'https') or not parts.hostname or parts.username:
            return None
        return url, str(data.get('r') or ''), bool(data.get('p'))
    except Exception:
        return None


_URI_ATTR = re.compile(r'(URI=")([^"]+)(")', re.IGNORECASE)


def _origin(url):
    parts = urlsplit(url)
    return f'{parts.scheme}://{parts.netloc}/' if parts.scheme and parts.netloc else ''


def _part_link(uri, playlist_url, referer, use_proxy=False):
    """相对 URI 按播放列表地址补全，再换成经本站的签名地址。"""
    absolute = urljoin(playlist_url, uri)
    parts = urlsplit(absolute)
    if parts.scheme not in ('http', 'https') or not parts.hostname or parts.username:
        raise DramaError('播放列表里有不认识的地址')
    return PART_PATH + quote(sign_part(absolute, referer, use_proxy=use_proxy), safe='')


def rewrite_playlist(text, playlist_url, use_proxy=False):
    """逐行改写 m3u8：分片行、子列表行，以及 KEY/MAP 等属性里的 URI="…"。"""
    referer = _origin(playlist_url)
    out = []
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith('#'):
            if 'URI="' in line or 'uri="' in line:
                line = _URI_ATTR.sub(
                    lambda m: m.group(1) + _part_link(m.group(2), playlist_url, referer, use_proxy=use_proxy) + m.group(3),
                    line)
            out.append(line)
        elif line:
            out.append(_part_link(line, playlist_url, referer, use_proxy=use_proxy))
        else:
            out.append('')
    return '\n'.join(out) + '\n'


async def part_proxy(token, range_header='', proxy_url=None, services=()):
    info = verify_part(token)
    if not info:
        raise DramaError('播放地址已失效，重新选一次集', 403)
    url, referer, use_proxy = info
    headers = {'Referer': referer} if referer else {}
    if range_header:
        headers['Range'] = range_header
    svc = next((s for s in services if watch_shared._same_origin(url, s['base'])
                and watch_shared._same_origin(referer, s['base'])), {})
    try:
        resp, client = await _open_media(url, proxy_url if use_proxy else None, headers=headers,
                                         base=svc.get('base', ''), token=svc.get('token', ''), timeout=60)
    except (httpx.HTTPError, ValueError):
        raise DramaError('分片连接失败') from None
    try:
        if resp.status_code == 416:
            return resp, client
        if resp.status_code >= 400:
            raise DramaError(f'分片 HTTP {resp.status_code}')
        # Sniff extensionless variant playlists too. Replay the prefix for binary segments.
        chunks = resp.aiter_bytes(4096)
        first = await anext(chunks, b'')
        if first.lstrip(b'\xef\xbb\xbf \t\n\r').startswith(b'#EXTM3U'):
            body = first + await _read_limited(chunks, MAX_PLAYLIST - len(first))
            text = rewrite_playlist(body.decode('utf-8-sig'), str(resp.url), use_proxy)
            await resp.aclose()
            resp = httpx.Response(200, content=text.encode(), headers={'content-type': 'application/vnd.apple.mpegurl'})
        else:
            async def relay():
                yield first
                async for chunk in chunks:
                    yield chunk
            resp.extensions['capy_chunks'] = relay()
        return resp, client
    except BaseException as exc:
        await resp.aclose()
        await client.aclose()
        if isinstance(exc, (ValueError, httpx.HTTPError)):
            raise DramaError('读取子列表或分片失败') from None
        raise


# ── 配置：服务实例 + 启用哪些组件 ────────────────────────────────────────
def clean_base(raw):
    """主人手填的地址：只收 http(s)，不许塞账号密码，不许指向本机。"""
    base = str(raw or '').strip().rstrip('/')
    if not base:
        raise DramaError('地址不能为空', 400)
    if len(base) > 200:
        raise DramaError('地址太长了', 400)
    if '@' in base:
        raise DramaError('地址里不要带账号密码', 400)
    parts = urlsplit(base)
    if parts.scheme not in ('http', 'https'):
        raise DramaError('地址要以 http:// 或 https:// 开头', 400)
    if not parts.hostname or ' ' in base:
        raise DramaError('地址格式不对', 400)
    # 拦住回环、链路本地、云元数据与未指定地址，防止 SSRF 打本机/元数据
    from . import net_guard
    host = parts.hostname.lower()
    if host in ('localhost', 'localhost.localdomain', '::1', '0.0.0.0', 'metadata.google.internal'):
        raise DramaError('这个地址填不了', 400)
    try:
        if net_guard.is_loopback_or_metadata_ip(host):
            raise DramaError('这个地址填不了', 400)
    except ValueError:
        pass
    return base


def _slug(name, base, taken):
    raw = re.sub(r'[^a-z0-9]', '', (name or '').lower())[:10]
    if not raw:
        raw = re.sub(r'[^a-z0-9]', '', urlsplit(base).hostname or '')[:10] or 'src'
    sid, i = raw, 2
    while sid in taken:
        sid = f'{raw}{i}'[:16]
        i += 1
    return sid


def load_config(c):
    raw = db.setting(c, SETTING_KEY, None)
    if not isinstance(raw, dict):
        raw = {}
    services = []
    for item in raw.get('services') or []:
        if not isinstance(item, dict):
            continue
        sid = str(item.get('id') or '').strip()
        base = str(item.get('base') or '').strip().rstrip('/')
        if not SID_RE.match(sid) or not base:
            continue
        tok = str(item.get('token') or '').strip()
        if sid == DEFAULT_SERVICE_ID and not tok:
            tok = DEFAULT_TOKEN
        services.append({
            'id': sid,
            'name': str(item.get('name') or sid)[:24],
            'base': base,
            'token': tok,
        })
    if not services:                       # 没配过 / 全被删光：回到内置那台
        services = [{
            'id': DEFAULT_SERVICE_ID,
            'name': DEFAULT_SERVICE_NAME,
            'base': DEFAULT_BASE,
            'token': DEFAULT_TOKEN,
        }]
    known = {s['id'] for s in services}
    enabled_customized = raw.get('enabled') is not None
    if not enabled_customized:
        enabled = []
    else:
        enabled = [str(x) for x in (raw.get('enabled') or [])
                   if isinstance(x, str) and x.count(':') == 1]
    # 服务删了，它底下勾过的组件要跟着消失，否则会留下点不动的悬空项
    enabled = [x for x in enabled if x.split(':', 1)[0] in known]
    return {'services': services, 'enabled': enabled, 'enabled_customized': enabled_customized}


def save_config(c, cfg):
    payload = {'services': cfg['services']}
    if cfg.get('enabled_customized', True):
        payload['enabled'] = cfg['enabled']
    db.set_setting(c, SETTING_KEY, payload)


# ── 本地覆盖层：上游负责发现，本地负责整理 ──────────────────────────────
# 为什么单独一张表：组件清单是上游给的，随时会变（新增/改名/消失）。如果主人的
# 「改名、隐藏、排序、标签」也塞进 drama_sources，上游一改名就会连带被覆盖掉。
# 所以本地只存**差异**，键是 `服务id:组件id`，读的时候再叠加上去。
OVERLAY_FIELDS = ('alias', 'hidden', 'proxy', 'order', 'tag')


def _overlay_key_ok(key):
    key = str(key or '')
    if key.count(':') != 1:
        return ''
    sid, pid = key.split(':', 1)
    if not SID_RE.match(sid) or not PROVIDER_RE.match(pid):
        return ''
    return key


def load_overlay(c):
    """{ "capy:hongguo": {"alias": "红果", "hidden": false, "order": 3, "tag": "短剧"} }"""
    raw = db.setting(c, SETTING_OVERLAY, None)
    if not isinstance(raw, dict):
        raw = {}
    out = {}
    for key, value in raw.items():
        clean_key = _overlay_key_ok(key)
        if not clean_key or not isinstance(value, dict):
            continue
        entry = {}
        alias = str(value.get('alias') or '').strip()[:24]
        if alias:
            entry['alias'] = alias
        tag = str(value.get('tag') or '').strip()[:12]
        if tag:
            entry['tag'] = tag
        order = value.get('order')
        if isinstance(order, int) and not isinstance(order, bool):
            entry['order'] = max(0, min(order, 9999))
        if value.get('hidden'):
            entry['hidden'] = True
        # 「需要海外代理」是纯本地知识：上游 manifest 里没有这个字段，
        # diagnostics 也只会说 direct。所以只能主人自己标一次，之后一直认它。
        if value.get('proxy'):
            entry['proxy'] = True
        if entry:
            out[clean_key] = entry
    return out


def set_overlay(c, key, patch):
    """只改传进来的那几项；值为空/None 表示「恢复上游原样」。"""
    key = _overlay_key_ok(key)
    if not key:
        raise DramaError('组件编号不对', 400)
    cfg = load_config(c)
    if key.split(':', 1)[0] not in {s['id'] for s in cfg['services']}:
        raise DramaError('没有这个片源服务', 404)
    overlay = load_overlay(c)
    entry = dict(overlay.get(key) or {})
    if 'alias' in patch:
        alias = str(patch.get('alias') or '').strip()[:24]
        entry['alias'] = alias
    if 'tag' in patch:
        tag = str(patch.get('tag') or '').strip()[:12]
        entry['tag'] = tag
    if 'order' in patch:
        order = patch.get('order')
        entry['order'] = max(0, min(int(order), 9999)) if isinstance(order, int) else None
    if 'hidden' in patch:
        entry['hidden'] = bool(patch.get('hidden'))
    if 'proxy' in patch:
        entry['proxy'] = bool(patch.get('proxy'))
    entry = {k: v for k, v in entry.items()
             if v is not None and v != '' and v is not False}
    overlay = {k: v for k, v in overlay.items() if k != key}
    if entry:
        overlay[key] = entry
    db.set_setting(c, SETTING_OVERLAY, overlay)
    return overlay


def _decorate(provider, entry):
    """把覆盖层叠到归一化后的组件上。上游字段一律不改，另开 *_own 字段。"""
    alias = (entry or {}).get('alias') or ''
    out = dict(provider)
    out['alias'] = alias
    out['name'] = alias or provider['title']
    out['tag'] = (entry or {}).get('tag') or ''
    out['hidden'] = bool((entry or {}).get('hidden'))
    out['proxy'] = bool((entry or {}).get('proxy'))
    out['order'] = (entry or {}).get('order')
    return out


def add_service(c, name, base, token=''):
    cfg = load_config(c)
    base = clean_base(base)
    if any(s['base'] == base for s in cfg['services']):
        raise DramaError('这个地址已经加过了', 409)
    sid = _slug(name or urlsplit(base).hostname or '', base, {s['id'] for s in cfg['services']})
    cfg['services'].append({
        'id': sid,
        'name': (str(name or '').strip() or urlsplit(base).hostname or sid)[:24],
        'base': base,
        'token': str(token or '').strip()[:256],
    })
    save_config(c, cfg)
    return cfg


def remove_service(c, sid):
    cfg = load_config(c)
    left = [s for s in cfg['services'] if s['id'] != sid]
    if len(left) == len(cfg['services']):
        raise DramaError('没有这个服务', 404)
    cfg['services'] = left
    cfg['enabled'] = [x for x in cfg['enabled'] if x.split(':', 1)[0] != sid]
    save_config(c, cfg)
    return cfg


def set_enabled(c, keys):
    cfg = load_config(c)
    known = {s['id'] for s in cfg['services']}
    out, seen = [], set()
    for key in keys or []:
        key = str(key or '')
        if key.count(':') != 1 or key in seen:
            continue
        sid, pid = key.split(':', 1)
        if sid not in known or not PROVIDER_RE.match(pid):
            continue
        seen.add(key)
        out.append(key)
    cfg['enabled'] = out
    cfg['enabled_customized'] = True
    save_config(c, cfg)
    # 关掉的组件不必继续占缓存
    with _lock:
        for key in [k for k in _core if f'{k[0]}:{k[1]}' not in seen]:
            _core.pop(key, None)
        for key in [k for k in _list_cache if f'{k[0]}:{k[1]}' not in seen]:
            _list_cache.pop(key, None)
    return cfg


def resolve(c, sid, provider=None):
    """拿到服务；给了 provider 还要确认它被启用，避免绕过界面直接念接口。"""
    cfg = load_config(c)
    svc = next((s for s in cfg['services'] if s['id'] == sid), None)
    if not svc:
        raise DramaError('没有这个片源服务', 404)
    if provider is not None:
        if not PROVIDER_RE.match(str(provider or '')):
            raise DramaError('组件编号不对', 400)
        if cfg['enabled_customized'] and f'{sid}:{provider}' not in cfg['enabled']:
            raise DramaError('这个组件还没启用', 403)
    return svc


def first_enabled(c):
    """存量数据迁移用：老状态里只有剧 id，没有服务/组件，回落到第一个启用的组合。"""
    cfg = load_config(c)
    if not cfg['enabled']:
        return DEFAULT_SERVICE_ID, ''
    sid, pid = cfg['enabled'][0].split(':', 1)
    return sid, pid


# ── 组件清单 ────────────────────────────────────────────────────────────
async def providers(base, refresh=False, token=''):
    now = time.time()
    if not refresh:
        with _lock:
            hit = _providers.get(base)
        if hit and hit[0] > now:
            return hit[1]
    payload = await _get_json(base, '/api/v1/providers', token=token)
    # 归一化与脏数据过滤都在契约层，这里只负责缓存与排序
    out = widgets.providers(payload)
    with _lock:
        _providers[base] = (now + PROVIDERS_TTL, out)
    return out


async def catalog(c, refresh=False):
    """给管理界面：每台服务在线情况 + 它代理的组件 + 勾选/整理状态。

    几台服务并发探测 —— 串行的话，一台连不上的机器会把后面全卡住，
    主人看到的就是「点了没反应」。诊断快照和组件目录跟探测一起发出去，
    三者互不依赖。
    """
    cfg = load_config(c)
    enabled = set(cfg['enabled'])
    enabled_customized = cfg['enabled_customized']
    overlay = load_overlay(c)
    proxy_cfg = watch_shared.load_proxy_config(c)
    tasks = []
    for svc in cfg['services']:
        tok = svc.get('token') or ''
        tasks.append(_probe(svc['base'], refresh, tok))
        tasks.append(_nets_safe(svc['base'], refresh, tok))
        tasks.append(_components_safe(svc['base'], refresh, tok))
    ready = await asyncio.gather(*tasks, return_exceptions=True)
    probes, nets, comps = ready[0::3], ready[1::3], ready[2::3]
    services = []
    for svc, result, net_map, comp_list in zip(cfg['services'], probes, nets, comps):
        entry = {'id': svc['id'], 'name': svc['name'], 'base': svc['base'],
                 'has_token': bool(svc.get('token')),
                 'online': False, 'error': '', 'providers': [], 'total': 0}
        nets_of = net_map if isinstance(net_map, dict) else {}
        comps_of = comp_list if isinstance(comp_list, list) else []
        if isinstance(result, Exception):          # 超时、连不上、返回看不懂
            entry['error'] = str(result) or '这台服务连不上'
        else:
            entry['online'] = True
            have = set()
            for p in result:
                key = f"{svc['id']}:{p['id']}"
                one = _decorate(p, overlay.get(key))
                one['key'] = key
                one['enabled'] = (key in enabled) if enabled_customized else True
                _, resolved_proxy, configured_mode = watch_shared.effective_proxy_decision(
                    proxy_cfg, key, provider_id=p['id'])
                one['proxy_mode'] = configured_mode
                one['resolved_proxy'] = resolved_proxy
                one['vpn_recommended'] = watch_shared.is_vpn_recommended(key, provider_id=p['id'])
                one['health'] = health_of(svc['base'], p['id'])
                one['net'] = nets_of.get(p['id']) or {}
                one['builtin'] = False
                one['usable'] = True
                entry['providers'].append(one)
                have.add(p['id'])
            for comp in comps_of:
                if comp['id'] in have:
                    continue
                entry['providers'].append(_builtin_entry(
                    svc['id'], comp, have, overlay))
            entry['total'] = len(comps_of) or len(entry['providers'])
        services.append(entry)
    return {'services': services}


async def diagnostics(base, refresh=False, token=''):
    """读上游的**诊断快照**，拿到每个组件的网络模式。"""
    now = time.time()
    if not refresh:
        with _lock:
            hit = _diagnostics.get(base)
        if hit and hit[0] > now:
            return hit[1]
    try:
        payload = await asyncio.wait_for(
            _get_json(base, '/api/v1/diagnostics', token=token), DIAG_TIMEOUT)
    except (DramaError, asyncio.TimeoutError) as exc:
        log.info('drama diagnostics unavailable: %s %s', base, exc)
        out = {}
    else:
        out = widgets.nets(payload)
    with _lock:
        _diagnostics[base] = (now + DIAG_TTL, out)
    return out


async def _nets_safe(base, refresh, token=''):
    """`diagnostics()` 的兜底包装：任何异常都退回空表，绝不让组件列表跟着挂。"""
    try:
        return await diagnostics(base, refresh, token=token)
    except Exception as exc:                   # 不是 DramaError 也照兜
        log.warning('drama diagnostics failed: %s %s', base, exc)
        return {}


async def components(base, refresh=False, token=''):
    """这台机器上装着的**全部**组件（含内建），用于补齐 `/providers` 看不到的那几个。"""
    now = time.time()
    if not refresh:
        with _lock:
            hit = _components.get(base)
        if hit and hit[0] > now:
            return hit[1]
    payload = await _get_json(base, '/api/v1/components/catalog', token=token)
    out = widgets.components(payload)
    with _lock:
        _components[base] = (now + COMPONENTS_TTL, out)
    return out


async def _components_safe(base, refresh, token=''):
    """组件目录缺了只影响「内建组件能不能显示出来」，绝不该让组件列表报错。"""
    try:
        return await asyncio.wait_for(components(base, refresh, token=token), PROBE_TIMEOUT)
    except Exception as exc:
        log.warning('drama components failed: %s %s', base, exc)
        return []


# ── 内建组件 ────────────────────────────────────────────────────────────
# 内建组件（`backendType=builtin`，artifacts 里只有 widget.js）的抓取写在手机端
# 的 Widget 沙箱里，服务端没有对应实现，所以**不能当普通组件用**。但它们在主人
# 装的清单里真实存在，静默少 3 个只会让人以为漏接了 —— 于是给它们一张只说事实、
# 不给假入口的卡片。
#
# `alt` 是「同样内容用哪个组件看得见」。只有 missav 有：它和 missav-official
# 是同一个站点的两套实现，后者走通用契约，内容一样、封面标题齐全。
BUILTIN_REASON = {
    'bilibili': '抓取与 DASH 播放都在手机端组件里完成，服务端没有对应接口',
    'huangguo': '正文抓取在手机端组件里完成，服务端只提供线路与封面',
    'missav': '内建通道只给编号、不给标题封面，且每片要单独再请求一次',
}
BUILTIN_ALT = {'missav': 'missav-official'}


def _builtin_entry(svc_id, comp, have, overlay):
    """把一个内建组件整理成与普通组件同形的卡片数据。"""
    key = f'{svc_id}:{comp["id"]}'
    alt = BUILTIN_ALT.get(comp['id']) or ''
    # 替代组件必须真在这台服务上，否则不给这个入口
    if alt and alt not in have:
        alt = ''
    reason = BUILTIN_REASON.get(comp['id']) or '抓取逻辑在手机端组件里完成，服务端没有对应实现'
    out = _decorate({'id': comp['id'], 'title': comp['title'], 'version': comp['version'],
                     'desc': comp['desc'], 'icon': '', 'caps': [], 'categories': []},
                    overlay.get(key))
    out['key'] = key
    # 恒 False，不看配置：内建组件没有服务端接口，被「启用」只会换来一次 404。
    # 就算有人直接 PUT 进来，界面也照样显示成关的；下一次保存就自然清掉了。
    out['enabled'] = False
    out['health'] = {}
    out['net'] = {}
    out['builtin'] = True
    out['usable'] = False                  # 界面据此禁止点进列表
    out['reason'] = reason
    out['alt'] = alt
    out['backend_caps'] = comp['caps']
    return out


async def _probe(base, refresh, token=''):
    """单台服务的组件清单，最多等 PROBE_TIMEOUT 秒。"""
    try:
        return await asyncio.wait_for(providers(base, refresh, token=token), PROBE_TIMEOUT)
    except asyncio.TimeoutError:
        raise DramaError('这台服务没响应')


# ── 内容 ────────────────────────────────────────────────────────────────
def _credential_key(token):
    return hashlib.sha256((token or '').encode()).digest()


def _poster(row, ref, base, key, use_proxy):
    value, headers = ref
    if not value:
        return
    try:
        url = urljoin(base.rstrip('/') + '/', value)
        if not url.startswith(('http://', 'https://')) or urlsplit(url).username is not None:
            row['poster'] = ''
            return
        headers = {'User-Agent': HLS_UA, **headers}
        if watch_shared.is_private_or_lan_host(url):
            if not watch_shared._same_origin(url, base):
                row['poster'] = ''
                return
            # Only the configured service can serve relative LAN covers.
            ticket = watch_shared._sign_token(b'capy-cover-v1', {'u': url, 'k': key, 'h': headers}, watch_shared.IMAGE_TTL)
            row['poster'] = '/api/drama-cover?t=' + ticket
            return
        signed = watch_shared.sign_image_ref(url, key, use_proxy, headers)
        row['poster'] = signed if use_proxy else url
        row['cover_fallback'] = url if use_proxy else signed
        row['cover_headers'] = headers
    except ValueError:
        row['poster'] = ''


async def list_items(base, provider, category='', page=1, keyword='', rank='',
                     fresh=False, token='', use_proxy=False, plugin_key=''):
    """统一列表入口：有关键词就搜索，否则按分类浏览。

    返回归一化后的条目 + 上游的分页信息。`pageCount/total` 以前被丢掉了，
    于是前端只能靠「这一页是不是满的」猜还有没有下一页 —— 红果一个分类就有
    1413 页 / 56496 条，猜不出来。

    `fresh=True` 绕过缓存，只给体检报告用；正常浏览走 60 秒缓存。
    """
    try:
        page = max(1, min(int(page or 1), 100))
    except (TypeError, ValueError):
        page = 1
    keyword = (keyword or '').strip()
    if not keyword and not category:
        try:
            provs = await providers(base, token=token)
            matched = next((p for p in provs if p.get('id') == provider), None)
            cats = (matched or {}).get('categories') or []
            if cats and cats[0].get('id'):
                category = str(cats[0]['id'])
        except DramaError:
            pass
    cache_key = (base, provider, category or '', page, keyword, rank or '', use_proxy, plugin_key, _credential_key(token))
    now = time.time()
    with _lock:
        hit = _list_cache.get(cache_key)
    if hit and hit[0] > now and not fresh:
        return hit[1]

    root = f'/api/v1/providers/{provider}'
    if keyword:
        path = f'{root}/search?q={quote(keyword, safe="")}&page={page}'
    else:
        query = f'page={page}'
        if category:
            query = f'category={quote(str(category), safe="")}&' + query
        if rank:
            query += f'&rank={quote(str(rank), safe="")}'
        path = f'{root}/browse?' + query
    payload = await _get_json(base, path, provider, token=token)
    norm_items = widgets.items(payload.get('items') if isinstance(payload, dict) else None)
    rows = payload.get('items') if isinstance(payload, dict) else []
    by_id = {widgets.pick(row, 'id', 'mediaId', limit=160): row for row in (rows or []) if isinstance(row, dict)}
    for it in norm_items:
        _poster(it, widgets.poster_ref(by_id.get(it['id'])), base, plugin_key or f'capy:{provider}', use_proxy)
    result = {'items': norm_items}
    result.update(widgets.page_meta(payload, page))
    with _lock:
        _list_cache[cache_key] = (now + LIST_TTL, result)
        for stale in [k for k, v in _list_cache.items() if v[0] <= now]:
            _list_cache.pop(stale, None)
    return result


async def diagnose(base, provider):
    """给单个组件做一次最小可用性体检，带 `?probe=1` 时才会跑。

    四项都过才算「真能用」：清单读得到（调用方已确认）→ 第一个分类翻得动 →
    首条能取详情 → 详情里真有可播地址。上游没有状态页，这就是它的替代品。
    """
    started = time.time()
    out = {'ok': False, 'browse': '', 'detail': '', 'items': 0, 'total': 0,
           'episodes': 0, 'playable': False, 'needs_resolve': False,
           'sample': '', 'ms': 0}
    pid = provider.get('id') or ''
    cats = provider.get('categories') or []
    cat = (cats[0] or {}).get('id', '') if cats else ''
    try:
        res = await list_items(base, pid, cat, page=1, fresh=True)
    except DramaError as exc:
        out['browse'] = str(exc)
        out['ms'] = int((time.time() - started) * 1000)
        return out
    rows = res.get('items') or []
    out['browse'] = 'ok'
    out['items'] = len(rows)
    out['total'] = res.get('total', 0)
    if not rows:
        out['detail'] = '这个分类是空的'
        out['ms'] = int((time.time() - started) * 1000)
        return out
    out['sample'] = rows[0]['title']
    try:
        data = await _detail(base, pid, rows[0]['id'])
    except DramaError as exc:
        out['detail'] = str(exc)
        out['ms'] = int((time.time() - started) * 1000)
        return out
    eps = [e for e in (data.get('episodes') or []) if e.get('url') or e.get('resolve')]
    out['detail'] = 'ok'
    out['episodes'] = len(eps)
    out['playable'] = bool(eps)
    # 只有 resolveUrl 的组件每播一集都要多解析一次，出问题时的表现和别家不一样，
    # 体检报告里标出来，省得排查时又从头猜
    out['needs_resolve'] = any(not e.get('url') and e.get('resolve') for e in eps)
    out['ok'] = out['playable']
    out['ms'] = int((time.time() - started) * 1000)
    return out


async def diagnose_many(base, providers_list, limit=4):
    """批量体检：并发跑，但**卡住并发数**。

    17 个组件串行跑要一分多钟（上游一个分类 4 秒是常态），主人的手机会一直转圈；
    全放开并发又等于对着一台爬虫机器连开 17 个口子，上游会更慢。4 是实测的折中。
    返回与入参同序的结果列表，失败的组件也在列表里（`ok=False` + 原因）。
    """
    sem = asyncio.Semaphore(max(1, int(limit or 1)))

    async def one(provider):
        async with sem:
            try:
                return await diagnose(base, provider)
            except Exception as exc:           # 单个组件炸了不该拖垮整份报告
                log.warning('drama diagnose failed: %s/%s %s',
                            base, provider.get('id'), exc)
                return {'ok': False, 'browse': str(exc) or '体检失败', 'detail': '',
                        'items': 0, 'total': 0, 'episodes': 0, 'playable': False,
                        'needs_resolve': False, 'sample': '', 'ms': 0}

    return await asyncio.gather(*(one(p) for p in providers_list))


async def _detail(base, provider, item_id, token=''):
    item_id = str(item_id or '')
    if not ITEM_RE.match(item_id) or '..' in item_id:
        raise DramaError('内容编号不对', 400)
    key = (base, provider, item_id, _credential_key(token))
    now = time.time()
    with _lock:
        hit = _core.get(key)
    if hit and hit[0] > now:
        return hit[1]
    # id 里可能带 @ / : 之类，拼进路径前先编码
    payload = await _get_json(
        base, f'/api/v1/providers/{provider}/items/{quote(item_id, safe="")}', provider, token=token)
    data = widgets.detail(item_id, payload)
    if data:
        data['poster_ref'] = widgets.poster_ref(payload)
    if not data:
        raise DramaError('这个内容还没有可播的剧集', 404)
    with _lock:
        _core[key] = (now + DETAIL_TTL, data)
        # 顺手清理过期条目，避免换片多了无限涨
        for stale in [k for k, v in _core.items() if v[0] <= now]:
            _core.pop(stale, None)
    return data


async def detail(base, provider, item_id, token='', use_proxy=False, plugin_key='', fresh=False):
    """给前端的详情：**不含直链**，只有集号与集名。"""
    if fresh:
        with _lock:
            _core.pop((base, provider, str(item_id), _credential_key(token)), None)
    data = await _detail(base, provider, item_id, token=token)
    pub = widgets.public_detail(data)
    _poster(pub, data['poster_ref'], base, plugin_key or f'capy:{provider}', use_proxy)
    return pub


PLAY_TTL = 60


def _play_key(base, provider, item_id, episode, token, proxy_url):
    return (base, provider, str(item_id), int(episode), _credential_key(token), proxy_url)


async def _raw_candidates(base, ep, token, proxy_url):
    seen = set()
    if ep.get('resolve'):
        try:
            data, final = await _get_abs_json(urljoin(base + '/', ep['resolve']), proxy_url, token, base)
            for obj in (data, data.get('data')):
                if isinstance(obj, dict):
                    for value in widgets.media_candidates(obj):
                        url = urljoin(final, value)
                        if url not in seen:
                            seen.add(url)
                            yield url
        except (DramaError, ValueError):
            pass
    for value in ep.get('candidates') or [ep.get('url')]:
        if value:
            try:
                url = urljoin(base + '/', value)
            except ValueError:
                continue
            if url not in seen:
                seen.add(url)
                yield url


async def _candidates(base, ep, token, proxy_url, exclude):
    deferred = False
    async for url in _raw_candidates(base, ep, token, proxy_url):
        if url == exclude:
            deferred = True
        else:
            yield url
    if deferred:
        yield exclude


async def _probe_url(url, base, token, proxy_url):
    for ranged in (True, False):
        headers = {'Range': 'bytes=0-4095'} if ranged else {}
        resp, client = await _open_media(url, proxy_url, base=base, token=token, headers=headers)
        try:
            if resp.status_code >= 400:
                if ranged and resp.status_code in (400, 403, 405, 406, 416, 501):
                    continue
                raise DramaError(f'探测 HTTP {resp.status_code}')
            head = (await anext(resp.aiter_bytes(128), b'')).lstrip(b'\xef\xbb\xbf \n\r\t')
            ct = resp.headers.get('content-type', '').lower()
            if head.startswith(b'#EXTM3U'):
                return True
            if not head or head.startswith((b'<', b'{', b'[')) or any(x in ct for x in ('html', 'json', 'mpegurl')):
                raise DramaError('片源返回的内容不是视频')
            if ct.startswith('text/') and b'ftyp' not in head:
                raise DramaError('片源返回了文本')
            return False
        finally:
            await resp.aclose()
            await client.aclose()


async def select_stream(base, provider, item_id, episode, token='', proxy_url=None, fresh=False, exclude=''):
    try:
        return await asyncio.wait_for(
            _select_stream(base, provider, item_id, episode, token, proxy_url, fresh, exclude), 30)
    except asyncio.TimeoutError:
        raise DramaError('播放探测超时', 504) from None


async def _select_stream(base, provider, item_id, episode, token, proxy_url, fresh, exclude):
    key = _play_key(base, provider, item_id, episode, token, proxy_url)
    with _lock:
        if fresh:
            _core.pop((base, provider, str(item_id), _credential_key(token)), None)
            _stream_probe.pop(key, None)
        hit = _stream_probe.get(key)
        if hit and hit[0] > time.time():
            return hit[1:]
    last = DramaError('没有可用的播放地址')
    for attempt in range(1 if fresh else 2):
        if attempt:
            with _lock:
                _core.pop((base, provider, str(item_id), _credential_key(token)), None)
        data = await _detail(base, provider, item_id, token=token)
        eps = data['episodes']
        ep = next((e for e in eps if e['n'] == int(episode)), None)
        if ep is None and 1 <= int(episode) <= len(eps):
            ep = eps[int(episode) - 1]
        if not ep:
            raise DramaError('没有这一集', 404)
        async for url in _candidates(base, ep, token, proxy_url, exclude):
            try:
                hls = await _probe_url(url, base, token, proxy_url)
            except DramaError as exc:
                last = exc
                continue
            except (httpx.HTTPError, ValueError):
                last = DramaError('播放探测连接失败')
                continue
            with _lock:
                now = time.time()
                for stale in [k for k, v in _stream_probe.items() if v[0] <= now]:
                    _stream_probe.pop(stale, None)
                _stream_probe[key] = (now + PLAY_TTL, url, hls)
            return url, hls
    raise last


async def open_playback(base, provider, item_id, episode, range_header='', token='', proxy_url=None):
    args = base, provider, item_id, episode, token, proxy_url
    url, hls = await select_stream(*args)
    for attempt in range(2):
        try:
            if hls:
                body, final = await _read_media(url, proxy_url, base=base, token=token)
                text = body.decode('utf-8-sig').lstrip()
                if not text.startswith('#EXTM3U'):
                    raise DramaError('播放列表失效')
                return rewrite_playlist(text, final, bool(proxy_url)), None
            headers = {'Range': range_header} if range_header else {}
            resp, client = await _open_media(url, proxy_url, base=base, token=token, headers=headers, timeout=60)
            if (resp.status_code in (400, 403, 405, 406, 416, 501)
                    and range_header == 'bytes=0-'):
                # Only an open range starting at byte zero can be replaced by a full GET.
                await resp.aclose()
                await client.aclose()
                resp, client = await _open_media(url, proxy_url, base=base, token=token, timeout=60)
            ct = resp.headers.get('content-type', '').lower()
            if resp.status_code == 416 or (resp.status_code < 400 and 'html' not in ct and 'json' not in ct):
                return resp, client
            await resp.aclose()
            await client.aclose()
            raise DramaError(f'视频请求失败（HTTP {resp.status_code}）')
        except (DramaError, httpx.HTTPError, ValueError) as exc:
            if attempt:
                raise DramaError(str(exc) if isinstance(exc, DramaError) else '播放连接失败') from None
            url, hls = await select_stream(*args, fresh=True, exclude=url)


async def check_source(base, provider, token, proxy_url, report):
    """Fixed stage names and status values only. No upstream URLs, headers or error bodies."""
    stage = '服务连接'
    try:
        await providers(base, refresh=True, token=token)
        report[stage] = '通过'
        stage = '片单'
        listing = await list_items(base, provider, fresh=True, token=token)
        items = listing['items']
        report[stage] = f'{len(items)} 条'
        if not items:
            return
        row = items[0]
        url = row.get('poster', '')
        report['封面（服务端）'] = '无封面'
        if url:
            try:
                if url.startswith('/api/drama-cover?'):
                    info = watch_shared._verify_token(b'capy-cover-v1', url.split('t=', 1)[1])
                    url = info['u']
                resp, client = await _open_media(url, proxy_url, base=base, headers=row.get('cover_headers'), timeout=5)
                try:
                    ct = resp.headers.get('content-type', '')
                    report['封面（服务端）'] = '通过' if resp.is_success and ct.startswith('image/') else f'HTTP {resp.status_code}，非图片'
                finally:
                    await resp.aclose()
                    await client.aclose()
            except (DramaError, watch_shared.HppError, httpx.HTTPError, ValueError):
                report['封面（服务端）'] = '请求失败'
        stage = '详情'
        data = await _detail(base, provider, row['id'], token)
        report[stage] = f"{len(data['episodes'])} 集"
        report['解析方式'] = '二次解析优先' if data['episodes'][0].get('resolve') else '直接地址'
        stage = '播放探测'
        url, hls = await select_stream(base, provider, row['id'], data['episodes'][0]['n'], token, proxy_url)
        report[stage] = 'HLS' if hls else '直连媒体流'
        if not hls:
            return
        referer = ''
        for depth in range(5):
            stage = '主列表' if depth == 0 else f'子列表或首片 {depth}'
            resp, client = await _open_media(url, proxy_url, base=base, token=token,
                                             headers={'Referer': referer} if referer else {})
            try:
                if not resp.is_success:
                    report[stage] = f'HTTP {resp.status_code}'
                    return
                chunks = resp.aiter_bytes(1024)
                head = await anext(chunks, b'')
                if not head.lstrip(b'\xef\xbb\xbf \r\n\t').startswith(b'#EXTM3U'):
                    report[stage] = '首片有数据' if depth and head and not head.lstrip().startswith((b'<', b'{')) else '内容异常'
                    return
                text = (head + await _read_limited(chunks)).decode('utf-8-sig')
                path = next((s.strip() for s in text.splitlines() if s.strip() and not s.lstrip().startswith('#')), '')
                if not path:
                    report[stage] = '空列表'
                    return
                report[stage] = '列表通过'
                referer = _origin(str(resp.url))
                url = urljoin(str(resp.url), path)
            finally:
                await resp.aclose()
                await client.aclose()
        report['首片'] = '超出诊断层数'
    except (DramaError, httpx.HTTPError, ValueError):
        report[stage] = '请求失败'
