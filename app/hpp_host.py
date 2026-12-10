"""HGhub HPP 1.0 插件宿主、统一代理调度与签名媒体代理。

负责：
1. 订阅与插件管理：默认预置 HGhub-Plugin 订阅源，拉取 manifest.json 与单文件 .js 插件
   （存放在 DATA/watch-plugins/，适配只读容器根文件系统），默认全量启用，支持单插件启停；
2. VPN / 代理配置：支持 HTTP / HTTPS / SOCKS5 代理，内置常见海外站点「需代理」与国内直连
   「建议直连」预设，同时支持逐插件覆盖（跟随默认 / 强制走代理 / 强制直连）；
3. 沙箱调用桥：通过 Node.js 子进程运行 app/hpp_runner.mjs（node:vm 隔离 + 128MB 内存限制），
   用换行分隔 JSON-RPC 处理 hg.http.fetch、hg.storage 与日志；
4. 签名媒体代理：
   - /api/watch/image?t=...   封面与详情图代理（支持 ResourceRef AES-CBC 原生解密）
   - /api/watch/stream?t=...  HLS 清单改写 / MP4 Range 直通代理
   - /api/watch/part?t=...    HLS 分片 / 子清单 / 密钥代理
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import importlib.util
import ipaddress
import json
import logging
import os
import re
import time
import uuid
from pathlib import Path
from urllib.parse import quote, urlencode, urljoin, urlsplit, urlunsplit

import httpx
from cryptography.hazmat.primitives import padding as sym_padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

from . import db, security

log = logging.getLogger('love.space')

DEFAULT_MANIFEST_URL = 'https://raw.githubusercontent.com/poisonhs/HGhub-Plugin/main/manifest/manifest.json'
DEFAULT_SUB_ID = 'hghub-default'
DEFAULT_SUB_NAME = 'HGhub-Plugin'

RUNNER_PATH = Path(__file__).resolve().parent / 'hpp_runner.mjs'

PROXY_SETTING_KEY = 'watch_proxy'
HPP_SETTING_KEY = 'watch_hpp'

PLUGIN_ID_RE = re.compile(r'^[A-Za-z0-9._-]{1,64}$')
SUB_ID_RE = re.compile(r'^[A-Za-z0-9_-]{1,40}$')

PURPOSE_WATCH_IMG = b'love-space:watch-img:v1'
PURPOSE_WATCH_STREAM = b'love-space:watch-stream:v1'
PURPOSE_WATCH_PART = b'love-space:watch-part:v1'

IMAGE_TTL = 12 * 3600
STREAM_TTL = 6 * 3600
PART_TTL = 6 * 3600
MAX_FETCH_BYTES = 8 * 1024 * 1024
MAX_PLAYLIST_BYTES = 2 * 1024 * 1024

DEFAULT_UA = 'HGhub/1.0'

# 已知大陆网络通常需要代理的源（当插件代理模式为 inherit 且已配置代理地址时自动走代理）
VPN_PREFERRED_PLUGINS = frozenset({
    'tangxin.vlog', 'av321.source', 'hanime16.source', 'hlws.source', 'cg91.source',
    'av591.source', 'huangguo.source', 'lovebox.source', 'heiliao.source', 'hl365.source',
    'dbku.source', 'hhkan.source', 'juzong.source', 'chengguo.source', 'netflixgc.source',
    'auete.source', 'dhvideo.source', 'jisu.source', 'yingxi.source', 'pianku.source',
    'duanju55.source', 'mfdmgw.source',
    'capy:missav-official', 'capy:missav', 'capy:hanime1', 'capy:jable', 'capy:eporner',
    'capy:phb', 'capy:69ck', 'capy:lissav', 'capy:lissav-domestic', 'capy:rouav',
    'capy:badnews', 'capy:51chigua', 'capy:hlbdy', 'capy:mitao', 'capy:mrds',
    'capy:ptt', 'capy:dsd', 'capy:yeguo', 'capy:hsex', 'capy:huangdou', 'capy:huangju',
    'capy:huangguo',
})

# 明确声明或实测需关闭代理直连的源
DIRECT_PREFERRED_PLUGINS = frozenset({
    'kxyy.source', 'dpw.source', 'bfzy.source', 'zy155.source',
    'iqiyizy.source', 'ikunzy.source', 'lz.source', 'zy360.source',
    'capy:hongguo',
})

_http_cache: dict[tuple, tuple[float, float, dict]] = {}
_cookie_jars: dict[str, dict[tuple[str, str], dict]] = {}
_health: dict[str, dict] = {}
_transport = None  # pytest 注入 httpx.MockTransport


class HppError(Exception):
    def __init__(self, message: str, status: int = 502, code: str = 'UPSTREAM_ERROR'):
        super().__init__(message)
        self.status = status
        self.code = code


def plugins_dir() -> Path:
    """插件落盘目录，每次动态基于 db.DATA 计算（兼容测试环境临时目录隔离）。"""
    d = db.DATA / 'watch-plugins'
    d.mkdir(parents=True, exist_ok=True)
    return d


def _now() -> float:
    return time.time()


def _b64u_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode('ascii').rstrip('=')


def _b64u_decode(text: str) -> bytes:
    pad = '=' * (-len(text) % 4)
    return base64.urlsafe_b64decode(text + pad)


def _sign_token(purpose: bytes, payload: dict, ttl: int) -> str:
    data = dict(payload)
    data['exp'] = int(_now()) + ttl
    raw = json.dumps(data, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
    b64 = _b64u_encode(raw)
    sig = hmac.new(security.secret_key(), purpose + b':' + b64.encode('ascii'), hashlib.sha256).digest()
    return f'{b64}.{_b64u_encode(sig)}'


def _verify_token(purpose: bytes, token: str) -> dict:
    if not token or '.' not in token:
        raise HppError('无效的媒体令牌', 400, 'INVALID_ARGUMENT')
    b64, sig_b64 = token.split('.', 1)
    expected = hmac.new(security.secret_key(), purpose + b':' + b64.encode('ascii'), hashlib.sha256).digest()
    try:
        actual = _b64u_decode(sig_b64)
    except Exception:
        raise HppError('无效的媒体令牌', 400, 'INVALID_ARGUMENT')
    if not hmac.compare_digest(expected, actual):
        raise HppError('媒体令牌校验失败', 403, 'FORBIDDEN')
    try:
        data = json.loads(_b64u_decode(b64).decode('utf-8'))
    except Exception:
        raise HppError('媒体令牌已损坏', 400, 'INVALID_ARGUMENT')
    if int(data.get('exp') or 0) < int(_now()):
        raise HppError('媒体令牌已过期，请刷新后重试', 410, 'EXPIRED')
    return data


def validate_proxy_url(raw: str) -> str:
    url = (raw or '').strip()
    if not url:
        return ''
    if any(ch.isspace() for ch in url):
        raise HppError('代理地址不能包含空白字符', 400, 'INVALID_ARGUMENT')
    parsed = urlsplit(url)
    scheme = (parsed.scheme or '').lower()
    if scheme not in ('http', 'https', 'socks5', 'socks5h'):
        raise HppError('代理地址仅支持 http://、https:// 或 socks5://', 400, 'INVALID_ARGUMENT')
    if not parsed.hostname:
        raise HppError('代理地址缺少主机名', 400, 'INVALID_ARGUMENT')
    try:
        port = parsed.port
    except ValueError:
        raise HppError('代理端口格式不正确', 400, 'INVALID_ARGUMENT')
    if port is not None and not (1 <= port <= 65535):
        raise HppError('代理端口必须在 1–65535 之间', 400, 'INVALID_ARGUMENT')
    if scheme in ('socks5', 'socks5h') and importlib.util.find_spec('socksio') is None:
        raise HppError('当前服务端缺少 socksio 依赖，请改用 HTTP 代理或更新镜像', 400, 'UNSUPPORTED')
    return url


def is_private_or_lan_host(url: str) -> bool:
    parsed = urlsplit(url)
    host = (parsed.hostname or '').strip().lower()
    if not host:
        return True
    if host in ('localhost', 'localhost.localdomain') or host.endswith('.local') or host.endswith('.internal'):
        return True
    try:
        ip = ipaddress.ip_address(host)
        return ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved or ip.is_multicast
    except ValueError:
        return False


def assert_public_url(url: str) -> str:
    parsed = urlsplit((url or '').strip())
    if parsed.scheme.lower() not in ('http', 'https'):
        raise HppError('仅允许 http/https 地址', 400, 'NETWORK')
    if not parsed.hostname or parsed.username or parsed.password:
        raise HppError('目标地址格式不安全', 400, 'NETWORK')
    if is_private_or_lan_host(url):
        raise HppError('不允许访问内网或回环地址', 403, 'NETWORK')
    return url


def load_proxy_config(c) -> dict:
    raw = db.setting(c, PROXY_SETTING_KEY, None)
    env_proxy = (os.environ.get('WATCH_PROXY') or '').strip()
    cfg = {
        'proxy_url': '',
        'env_proxy': env_proxy,
        'effective_proxy_url': env_proxy,
        'default_mode': 'direct',
        'manifest_use_proxy': True,
        'plugin_proxy': {},
    }
    if isinstance(raw, dict):
        saved_url = (raw.get('proxy_url') or '').strip()
        cfg['proxy_url'] = saved_url
        cfg['effective_proxy_url'] = saved_url or env_proxy
        dm = str(raw.get('default_mode') or 'direct').lower()
        cfg['default_mode'] = dm if dm in ('direct', 'proxy') else 'direct'
        cfg['manifest_use_proxy'] = bool(raw.get('manifest_use_proxy', True))
        pp = raw.get('plugin_proxy')
        if isinstance(pp, dict):
            cfg['plugin_proxy'] = {
                str(k): str(v)
                for k, v in pp.items()
                if v in ('inherit', 'proxy', 'direct')
            }
    return cfg


def save_proxy_config(c, patch: dict) -> dict:
    cur = db.setting(c, PROXY_SETTING_KEY, None)
    data = dict(cur) if isinstance(cur, dict) else {
        'proxy_url': '',
        'default_mode': 'direct',
        'manifest_use_proxy': True,
        'plugin_proxy': {},
    }
    if 'proxy_url' in patch:
        data['proxy_url'] = validate_proxy_url(str(patch.get('proxy_url') or ''))
    if 'default_mode' in patch:
        dm = str(patch.get('default_mode') or 'direct').lower()
        if dm not in ('direct', 'proxy'):
            raise HppError('default_mode 必须是 direct 或 proxy', 400, 'INVALID_ARGUMENT')
        data['default_mode'] = dm
    if 'manifest_use_proxy' in patch:
        data['manifest_use_proxy'] = bool(patch.get('manifest_use_proxy'))
    if 'plugin_proxy' in patch and isinstance(patch['plugin_proxy'], dict):
        pp = dict(data.get('plugin_proxy') or {})
        for k, v in patch['plugin_proxy'].items():
            mode = str(v or 'inherit')
            if mode not in ('inherit', 'proxy', 'direct'):
                raise HppError('插件代理模式必须是 inherit / proxy / direct', 400, 'INVALID_ARGUMENT')
            if mode == 'inherit':
                pp.pop(str(k), None)
            else:
                pp[str(k)] = mode
        data['plugin_proxy'] = pp
    db.set_setting(c, PROXY_SETTING_KEY, data)
    return load_proxy_config(c)


def effective_proxy_decision(cfg: dict, key: str, provider_id: str | None = None) -> tuple[str | None, bool, str]:
    """返回 (proxy_url_or_None, resolved_use_proxy, configured_mode)。"""
    proxy_url = (cfg.get('effective_proxy_url') or '').strip()
    pp = cfg.get('plugin_proxy') or {}
    mode = pp.get(key, 'inherit')
    if mode == 'direct':
        return None, False, 'direct'
    if mode == 'proxy':
        return (proxy_url or None), bool(proxy_url), 'proxy'
    # inherit：优先看已知预设，再回落全局 default_mode
    candidates = [key]
    if provider_id:
        candidates.append(f'capy:{provider_id}')
    if any(k in DIRECT_PREFERRED_PLUGINS for k in candidates):
        return None, False, 'inherit'
    if any(k in VPN_PREFERRED_PLUGINS for k in candidates):
        return (proxy_url or None), bool(proxy_url), 'inherit'
    use = cfg.get('default_mode') == 'proxy' and bool(proxy_url)
    return (proxy_url if use else None), use, 'inherit'


def is_vpn_recommended(key: str, provider_id: str | None = None) -> bool:
    if key in VPN_PREFERRED_PLUGINS:
        return True
    if provider_id and f'capy:{provider_id}' in VPN_PREFERRED_PLUGINS:
        return True
    return False


def _make_client(proxy_url: str | None = None, timeout: float = 15.0, follow_redirects: bool = True) -> httpx.AsyncClient:
    kwargs: dict = {
        'trust_env': False,
        'follow_redirects': follow_redirects,
        'timeout': httpx.Timeout(timeout, connect=min(10.0, timeout)),
    }
    if _transport is not None:
        kwargs['transport'] = _transport
    elif proxy_url:
        kwargs['proxy'] = proxy_url
    return httpx.AsyncClient(**kwargs)


async def test_proxy(proxy_url: str, target_url: str = 'https://www.google.com/generate_204') -> dict:
    clean = validate_proxy_url(proxy_url)
    if not clean:
        raise HppError('请先填写代理地址', 400, 'INVALID_ARGUMENT')
    assert_public_url(target_url)
    started = time.perf_counter()
    try:
        async with _make_client(proxy_url=clean, timeout=10.0) as client:
            r = await client.get(target_url, headers={'User-Agent': DEFAULT_UA})
        ms = int((time.perf_counter() - started) * 1000)
        return {'ok': r.status_code < 400, 'status': r.status_code, 'ms': ms, 'error': '' if r.status_code < 400 else f'HTTP {r.status_code}'}
    except Exception as exc:
        ms = int((time.perf_counter() - started) * 1000)
        return {'ok': False, 'status': 0, 'ms': ms, 'error': str(exc)[:180]}


# ── HPP 配置与订阅管理 ─────────────────────────────────────────────
def load_hpp_config(c) -> dict:
    raw = db.setting(c, HPP_SETTING_KEY, None)
    if not isinstance(raw, dict):
        cfg = {
            'subscriptions': [{
                'id': DEFAULT_SUB_ID,
                'name': DEFAULT_SUB_NAME,
                'url': DEFAULT_MANIFEST_URL,
                'updated_at': 0,
                'error': '',
            }],
            'plugins': {},
        }
        db.set_setting(c, HPP_SETTING_KEY, cfg)
        return cfg
    subs = raw.get('subscriptions') if isinstance(raw.get('subscriptions'), list) else []
    plugins = raw.get('plugins') if isinstance(raw.get('plugins'), dict) else {}
    return {'subscriptions': subs, 'plugins': plugins}


def save_hpp_config(c, cfg: dict) -> None:
    db.set_setting(c, HPP_SETTING_KEY, cfg)


def _health_of(plugin_id: str) -> dict:
    return dict(_health.get(plugin_id) or {})


def _note_health(plugin_id: str, ok: bool, err: str = '', started: float = 0.0) -> None:
    _health[plugin_id] = {
        'ok': bool(ok),
        'error': '' if ok else str(err)[:160],
        'at': int(_now()),
        'ms': int((time.perf_counter() - started) * 1000) if started else 0,
    }


def _plugin_file_path(plugin_id: str) -> Path:
    if not PLUGIN_ID_RE.match(plugin_id or '') or '..' in plugin_id:
        raise HppError('插件 ID 不合法', 400, 'INVALID_ARGUMENT')
    return plugins_dir() / f'{plugin_id}.js'


async def _run_node_meta(code_path: Path) -> dict:
    cmd = ['node', '--max-old-space-size=128', str(RUNNER_PATH)]
    proc = await asyncio.create_subprocess_exec(
        *cmd,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    payload = json.dumps({'cmd': 'meta', 'codePath': str(code_path)}, ensure_ascii=False) + '\n'
    try:
        stdout, stderr = await asyncio.wait_for(proc.communicate(payload.encode('utf-8')), timeout=10.0)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        raise HppError('插件元数据解析超时', 504, 'TIMEOUT')
    line = (stdout or b'').decode('utf-8', errors='replace').strip().splitlines()
    if not line:
        err = (stderr or b'').decode('utf-8', errors='replace').strip()
        raise HppError(err or '插件元数据解析失败', 502, 'UPSTREAM_CHANGED')
    try:
        res = json.loads(line[-1])
    except Exception:
        raise HppError('插件元数据输出异常', 502, 'UPSTREAM_CHANGED')
    if not res.get('ok'):
        raise HppError((res.get('error') or {}).get('message') or '插件格式不符合 HPP 1.0', 422, 'INVALID_ARGUMENT')
    return res.get('result') or {}


def _cookies_for(plugin_id: str, url: str) -> str:
    jar = _cookie_jars.get(plugin_id)
    if not jar:
        return ''
    parsed = urlsplit(url)
    host = (parsed.hostname or '').lower()
    path = parsed.path or '/'
    now = _now()
    pairs = []
    for (c_domain, c_name), item in list(jar.items()):
        if item.get('exp') and item['exp'] < now:
            jar.pop((c_domain, c_name), None)
            continue
        if host == c_domain or host.endswith('.' + c_domain):
            if path.startswith(item.get('path') or '/'):
                pairs.append(f"{c_name}={item['value']}")
    return '; '.join(pairs)


def _store_set_cookies(plugin_id: str, url: str, headers: httpx.Headers) -> list[str]:
    raw_list = headers.get_list('set-cookie') if hasattr(headers, 'get_list') else []
    if not raw_list:
        return []
    host = (urlsplit(url).hostname or '').lower()
    jar = _cookie_jars.setdefault(plugin_id, {})
    for line in raw_list:
        parts = [p.strip() for p in line.split(';') if p.strip()]
        if not parts or '=' not in parts[0]:
            continue
        name, val = parts[0].split('=', 1)
        domain, path, exp = host, '/', None
        for attr in parts[1:]:
            k, _, v = attr.partition('=')
            kl = k.strip().lower()
            if kl == 'domain' and v:
                domain = v.strip().lstrip('.').lower()
            elif kl == 'path' and v:
                path = v.strip()
            elif kl == 'max-age':
                try:
                    exp = _now() + int(v.strip())
                except ValueError:
                    pass
        jar[(domain, name.strip())] = {'value': val.strip(), 'path': path, 'exp': exp}
    return raw_list


async def _handle_http_fetch(plugin_id: str, meta: dict, proxy_url: str | None, req: dict) -> dict:
    url = str(req.get('url') or '').strip()
    assert_public_url(url)
    query = req.get('query')
    if isinstance(query, dict) and query:
        filtered = {k: str(v) for k, v in query.items() if v is not None}
        if filtered:
            parsed = urlsplit(url)
            sep = '&' if parsed.query else ''
            new_q = (parsed.query + sep + urlencode(filtered)) if parsed.query else urlencode(filtered)
            url = urlunsplit((parsed.scheme, parsed.netloc, parsed.path, new_q, parsed.fragment))

    method = str(req.get('method') or 'GET').upper()
    if method not in ('GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE'):
        raise HppError(f'不支持的 HTTP 方法 {method}', 400, 'INVALID_ARGUMENT')

    # 合并请求头（默认 UA < meta.defaultHeaders < 插件显式请求头）
    headers: dict[str, str] = {'User-Agent': DEFAULT_UA}
    default_hdrs = meta.get('defaultHeaders') or {}
    if isinstance(default_hdrs, dict):
        for k, v in default_hdrs.items():
            if v is not None:
                headers[str(k)] = str(v)
    req_hdrs = req.get('headers') or {}
    if isinstance(req_hdrs, dict):
        for k, v in req_hdrs.items():
            if v is not None:
                headers[str(k)] = str(v)

    credentials = str(req.get('credentials') or 'include')
    if credentials != 'omit' and 'cookie' not in {k.lower() for k in headers}:
        ck = _cookies_for(plugin_id, url)
        if ck:
            headers['Cookie'] = ck

    # 内存缓存（仅 GET/HEAD 无请求体）
    cache_cfg = req.get('cache') if isinstance(req.get('cache'), dict) else None
    ttl_sec = float(cache_cfg.get('ttlSec') or 0) if cache_cfg else 0
    stale_sec = float(cache_cfg.get('staleIfErrorSec') or 0) if cache_cfg else 0
    resp_type = str(req.get('responseType') or 'text')
    cache_key = (plugin_id, method, url, resp_type, proxy_url or '')
    now = _now()
    if method in ('GET', 'HEAD') and ttl_sec > 0:
        hit = _http_cache.get(cache_key)
        if hit and hit[0] > now:
            cached_resp = dict(hit[2])
            cached_resp['fromCache'] = True
            return cached_resp

    # 构造请求体
    content = None
    if method not in ('GET', 'HEAD'):
        if req.get('body_b64') is not None:
            content = base64.b64decode(req['body_b64'])
        elif isinstance(req.get('body'), dict):
            b = req['body']
            if 'json' in b:
                content = json.dumps(b['json'], ensure_ascii=False).encode('utf-8')
                if 'content-type' not in {k.lower() for k in headers}:
                    headers['Content-Type'] = 'application/json'
            elif 'form' in b and isinstance(b['form'], dict):
                content = urlencode({str(k): str(v) for k, v in b['form'].items()}).encode('utf-8')
                if 'content-type' not in {k.lower() for k in headers}:
                    headers['Content-Type'] = 'application/x-www-form-urlencoded'
        elif req.get('body') is not None:
            content = str(req['body']).encode('utf-8')

    timeout_ms = min(30000, max(1000, int(req.get('timeoutMs') or 15000)))
    follow = (req.get('redirect') != 'manual') and method not in ('POST', 'PUT', 'PATCH', 'DELETE')
    max_bytes = min(MAX_FETCH_BYTES, max(1024, int(req.get('maxBytes') or 2 * 1024 * 1024)))
    retries = min(2, max(0, int(req.get('retry') or 0)))

    last_err = None
    r = None
    for attempt in range(retries + 1):
        try:
            async with _make_client(proxy_url=proxy_url, timeout=timeout_ms / 1000.0, follow_redirects=follow) as client:
                r = await client.request(method, url, headers=headers, content=content)
            break
        except httpx.TimeoutException as exc:
            last_err = HppError(f'请求超时: {exc}', 504, 'TIMEOUT')
        except Exception as exc:
            last_err = HppError(f'网络请求失败: {exc}', 502, 'NETWORK')
        if attempt < retries:
            await asyncio.sleep(0.25 * (attempt + 1))

    if r is None:
        hit = _http_cache.get(cache_key)
        if stale_sec > 0 and hit and hit[1] > now:
            cached_resp = dict(hit[2])
            cached_resp['fromCache'] = True
            return cached_resp
        raise last_err or HppError('网络请求失败', 502, 'NETWORK')

    raw_bytes = r.content
    if len(raw_bytes) > max_bytes:
        raise HppError('上游响应体超出大小上限', 502, 'UPSTREAM_ERROR')

    set_cookies = _store_set_cookies(plugin_id, str(r.url), r.headers) if credentials != 'omit' else []
    resp_headers = {k.lower(): v for k, v in r.headers.items()}
    out: dict = {
        'status': r.status_code,
        'ok': 200 <= r.status_code < 300,
        'url': str(r.url),
        'headers': resp_headers,
        'setCookies': set_cookies,
        'fromCache': False,
    }
    if resp_type == 'bytes':
        out['data_b64'] = base64.b64encode(raw_bytes).decode('ascii')
    else:
        charset = req.get('charset') or r.encoding or 'utf-8'
        try:
            text = raw_bytes.decode(charset, errors='replace')
        except LookupError:
            text = raw_bytes.decode('utf-8', errors='replace')
        if resp_type == 'json':
            try:
                out['data'] = json.loads(text)
            except Exception as exc:
                raise HppError(f'上游返回不是合法 JSON: {exc}', 502, 'UPSTREAM_CHANGED')
        else:
            out['data'] = text

    if method in ('GET', 'HEAD') and ttl_sec > 0 and out['ok'] and not set_cookies:
        _http_cache[cache_key] = (now + ttl_sec, now + ttl_sec + stale_sec, out)
    return out


def _storage_op(plugin_id: str, op: str, key: str, value=None, ttl_sec=None):
    with db.connect() as c:
        now = _now()
        if op == 'get':
            row = c.execute(
                'SELECT value, expires_at FROM watch_plugin_kv WHERE plugin_id=? AND key=?',
                (plugin_id, key),
            ).fetchone()
            if not row:
                return None
            if row['expires_at'] is not None and float(row['expires_at']) < now:
                c.execute('DELETE FROM watch_plugin_kv WHERE plugin_id=? AND key=?', (plugin_id, key))
                return None
            try:
                return json.loads(row['value'])
            except Exception:
                return None
        if op == 'set':
            exp = (now + float(ttl_sec)) if ttl_sec else None
            c.execute(
                'INSERT INTO watch_plugin_kv(plugin_id, key, value, expires_at) VALUES (?,?,?,?) '
                'ON CONFLICT(plugin_id, key) DO UPDATE SET value=excluded.value, expires_at=excluded.expires_at',
                (plugin_id, key, json.dumps(value, ensure_ascii=False), exp),
            )
            return True
        if op == 'delete':
            c.execute('DELETE FROM watch_plugin_kv WHERE plugin_id=? AND key=?', (plugin_id, key))
            return True
    return None


async def call_plugin(c, plugin_id: str, method: str, params: dict | None = None,
                      require_enabled: bool = True, timeout_sec: float = 25.0) -> dict | list | None:
    hpp_cfg = load_hpp_config(c)
    pinfo = (hpp_cfg.get('plugins') or {}).get(plugin_id)
    if not pinfo:
        raise HppError(f'插件不存在：{plugin_id}', 404, 'NOT_FOUND')
    if require_enabled and not pinfo.get('enabled', True):
        raise HppError(f'插件「{pinfo.get("name") or plugin_id}」已停用', 403, 'DISABLED')

    code_path = _plugin_file_path(plugin_id)
    if not code_path.is_file():
        raise HppError('插件文件尚未下载，请先同步订阅', 404, 'NOT_FOUND')

    proxy_cfg = load_proxy_config(c)
    proxy_url, _, _ = effective_proxy_decision(proxy_cfg, plugin_id)
    meta = pinfo.get('meta') or {'defaultHeaders': pinfo.get('default_headers') or {}}
    user_settings = pinfo.get('user_settings') or {}

    started = time.perf_counter()
    proc = await asyncio.create_subprocess_exec(
        'node', '--max-old-space-size=128', str(RUNNER_PATH),
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    assert proc.stdin is not None and proc.stdout is not None

    init_line = json.dumps({
        'cmd': 'call',
        'codePath': str(code_path),
        'method': method,
        'params': params or {},
        'settings': user_settings,
        'timeoutMs': int(timeout_sec * 1000),
    }, ensure_ascii=False) + '\n'
    proc.stdin.write(init_line.encode('utf-8'))
    await proc.stdin.drain()

    async def _loop():
        while True:
            raw_line = await proc.stdout.readline()
            if not raw_line:
                err_txt = (await proc.stderr.read()).decode('utf-8', errors='replace').strip() if proc.stderr else ''
                raise HppError(err_txt or '插件进程意外退出', 502, 'UPSTREAM_ERROR')
            try:
                msg = json.loads(raw_line.decode('utf-8', errors='replace'))
            except Exception:
                continue
            if msg.get('done'):
                if msg.get('ok'):
                    return msg.get('result')
                err = msg.get('error') or {}
                code = str(err.get('code') or 'UPSTREAM_ERROR')
                status = {
                    'INVALID_ARGUMENT': 400,
                    'NOT_FOUND': 404,
                    'UNSUPPORTED': 400,
                    'TIMEOUT': 504,
                    'AUTH_REQUIRED': 401,
                    'AUTH_INVALID': 401,
                    'RATE_LIMITED': 429,
                    'CONTENT_LOCKED': 422,
                }.get(code, 502)
                raise HppError(err.get('message') or code, status, code)

            rpc = msg.get('rpc')
            rid = msg.get('id')
            if rpc == 'log':
                log.debug('hpp[%s] %s: %s', plugin_id, msg.get('level'), msg.get('message'))
                continue
            resp_msg: dict = {'rpc_res': rid, 'ok': True, 'result': None}
            try:
                if rpc == 'http.fetch':
                    resp_msg['result'] = await _handle_http_fetch(plugin_id, meta, proxy_url, msg.get('req') or {})
                elif rpc == 'storage.get':
                    resp_msg['result'] = _storage_op(plugin_id, 'get', str(msg.get('key') or ''))
                elif rpc == 'storage.set':
                    resp_msg['result'] = _storage_op(plugin_id, 'set', str(msg.get('key') or ''), msg.get('value'), msg.get('ttlSec'))
                elif rpc == 'storage.delete':
                    resp_msg['result'] = _storage_op(plugin_id, 'delete', str(msg.get('key') or ''))
                else:
                    resp_msg = {'rpc_res': rid, 'ok': False, 'error': {'code': 'UNSUPPORTED', 'message': f'Unknown RPC {rpc}'}}
            except HppError as exc:
                resp_msg = {'rpc_res': rid, 'ok': False, 'error': {'code': exc.code, 'message': str(exc)}}
            except Exception as exc:
                resp_msg = {'rpc_res': rid, 'ok': False, 'error': {'code': 'HOST_ERROR', 'message': str(exc)}}
            proc.stdin.write((json.dumps(resp_msg, ensure_ascii=False) + '\n').encode('utf-8'))
            await proc.stdin.drain()

    try:
        result = await asyncio.wait_for(_loop(), timeout=timeout_sec)
        _note_health(plugin_id, True, '', started)
        return result
    except HppError as exc:
        _note_health(plugin_id, False, str(exc), started)
        raise
    except asyncio.TimeoutError:
        _note_health(plugin_id, False, '插件调用超时', started)
        raise HppError('插件执行超时', 504, 'TIMEOUT')
    finally:
        if proc.returncode is None:
            proc.kill()
        await proc.wait()


# ── 订阅拉取与单插件安装 ─────────────────────────────────────────
async def sync_subscription(sub_id: str | None = None) -> dict:
    with db.connect() as c:
        hpp_cfg = load_hpp_config(c)
        proxy_cfg = load_proxy_config(c)
    sub_proxy = (proxy_cfg.get('effective_proxy_url') or None) if proxy_cfg.get('manifest_use_proxy') else None

    subs = [dict(s) for s in hpp_cfg['subscriptions']]
    targets = [s for s in subs if sub_id is None or s.get('id') == sub_id]
    if not targets:
        raise HppError('找不到对应的订阅源', 404, 'NOT_FOUND')

    sem = asyncio.Semaphore(6)
    plugins_map = dict(hpp_cfg['plugins'])
    synced_count = 0
    errors: list[str] = []

    for sub in targets:
        sub_url = str(sub.get('url') or '').strip()
        try:
            assert_public_url(sub_url)
            async with _make_client(proxy_url=sub_proxy, timeout=20.0) as client:
                r = await client.get(sub_url, headers={'User-Agent': DEFAULT_UA, 'Accept': 'application/json, text/javascript, */*'})
            if r.status_code >= 400:
                raise HppError(f'拉取订阅失败：HTTP {r.status_code}', 502)
            text = r.text
            is_single_js = sub_url.lower().endswith('.js') or not text.lstrip().startswith('{')
            entries = []
            if is_single_js:
                entries = [{'url': sub_url, 'id': '', 'name': sub.get('name') or ''}]
            else:
                manifest = json.loads(text)
                if manifest.get('name'):
                    sub['name'] = str(manifest['name'])[:60]
                for item in manifest.get('plugins') or []:
                    if isinstance(item, dict) and item.get('url'):
                        entries.append({
                            'id': str(item.get('id') or '').strip(),
                            'name': str(item.get('name') or '').strip(),
                            'version': str(item.get('version') or '').strip(),
                            'description': str(item.get('description') or '').strip(),
                            'url': urljoin(sub_url, str(item['url'])),
                        })

            async def _fetch_one(entry: dict):
                async with sem:
                    u = assert_public_url(entry['url'])
                    async with _make_client(proxy_url=sub_proxy, timeout=20.0) as client:
                        pr = await client.get(u, headers={'User-Agent': DEFAULT_UA})
                    if pr.status_code >= 400:
                        raise HppError(f'{entry.get("id") or u}: HTTP {pr.status_code}')
                    code = pr.text
                    temp_id = entry.get('id') or f'tmp-{uuid.uuid4().hex[:8]}'
                    if not PLUGIN_ID_RE.match(temp_id):
                        temp_id = f'tmp-{uuid.uuid4().hex[:8]}'
                    tmp_path = plugins_dir() / f'{temp_id}.js.part'
                    tmp_path.write_text(code, encoding='utf-8')
                    try:
                        parsed = await _run_node_meta(tmp_path)
                    finally:
                        tmp_path.unlink(missing_ok=True)
                    meta = parsed.get('meta') or {}
                    pid = str(meta.get('id') or entry.get('id') or '').strip()
                    if not PLUGIN_ID_RE.match(pid):
                        raise HppError(f'插件 ID 非法: {pid}')
                    dest = _plugin_file_path(pid)
                    dest.write_text(code, encoding='utf-8')
                    prev = plugins_map.get(pid) or {}
                    plugins_map[pid] = {
                        'id': pid,
                        'name': str(meta.get('name') or entry.get('name') or pid)[:60],
                        'version': str(meta.get('version') or entry.get('version') or '1.0.0')[:24],
                        'description': str(meta.get('description') or entry.get('description') or '')[:400],
                        'url': u,
                        'sub_id': sub['id'],
                        'enabled': bool(prev.get('enabled', True)),
                        'mature': bool(meta.get('mature', False)),
                        'caps': parsed.get('caps') or [],
                        'default_headers': meta.get('defaultHeaders') if isinstance(meta.get('defaultHeaders'), dict) else {},
                        'meta': {
                            'defaultHeaders': meta.get('defaultHeaders') if isinstance(meta.get('defaultHeaders'), dict) else {},
                            'endpoints': meta.get('endpoints') if isinstance(meta.get('endpoints'), list) else [],
                            'settings': meta.get('settings'),
                        },
                        'user_settings': prev.get('user_settings') or {},
                        'updated_at': int(_now()),
                    }
                    return pid

            results = await asyncio.gather(*[_fetch_one(e) for e in entries], return_exceptions=True)
            ok_cnt = 0
            sub_errs = []
            for r_item in results:
                if isinstance(r_item, Exception):
                    sub_errs.append(str(r_item))
                else:
                    ok_cnt += 1
            synced_count += ok_cnt
            sub['updated_at'] = int(_now())
            sub['error'] = '; '.join(sub_errs[:3]) if sub_errs else ''
            if sub_errs and ok_cnt == 0:
                errors.extend(sub_errs[:3])
        except Exception as exc:
            sub['error'] = str(exc)[:180]
            errors.append(f'{sub.get("name") or sub_url}: {exc}')

    with db.connect() as c:
        latest = load_hpp_config(c)
        merged_plugins = dict(latest['plugins'])
        merged_plugins.update(plugins_map)
        # 保留 sync 期间用户在界面切换过的 enabled 状态
        for pid, old_p in latest['plugins'].items():
            if pid in merged_plugins and 'enabled' in old_p:
                merged_plugins[pid]['enabled'] = old_p['enabled']
        updated_subs = []
        by_id = {s['id']: s for s in subs}
        for s in latest['subscriptions']:
            updated_subs.append(by_id.get(s['id'], s))
        save_hpp_config(c, {'subscriptions': updated_subs, 'plugins': merged_plugins})
    return {'ok': len(errors) == 0 or synced_count > 0, 'synced': synced_count, 'total_plugins': len(merged_plugins), 'errors': errors}


def add_subscription(c, url: str, name: str = '') -> dict:
    clean_url = assert_public_url(url)
    hpp_cfg = load_hpp_config(c)
    for s in hpp_cfg['subscriptions']:
        if s.get('url') == clean_url:
            return s
    sid = f'sub-{uuid.uuid4().hex[:8]}'
    entry = {
        'id': sid,
        'name': (name or '').strip()[:60] or (urlsplit(clean_url).hostname or '自定义源'),
        'url': clean_url,
        'updated_at': 0,
        'error': '',
    }
    hpp_cfg['subscriptions'].append(entry)
    save_hpp_config(c, hpp_cfg)
    return entry


def remove_subscription(c, sub_id: str) -> None:
    if sub_id == DEFAULT_SUB_ID:
        raise HppError('默认 HGhub-Plugin 订阅源不可删除', 400, 'INVALID_ARGUMENT')
    hpp_cfg = load_hpp_config(c)
    before = len(hpp_cfg['subscriptions'])
    hpp_cfg['subscriptions'] = [s for s in hpp_cfg['subscriptions'] if s.get('id') != sub_id]
    if len(hpp_cfg['subscriptions']) == before:
        raise HppError('订阅源不存在', 404, 'NOT_FOUND')
    for pid, pinfo in list(hpp_cfg['plugins'].items()):
        if pinfo.get('sub_id') == sub_id:
            hpp_cfg['plugins'].pop(pid, None)
            try:
                _plugin_file_path(pid).unlink(missing_ok=True)
            except Exception:
                pass
    save_hpp_config(c, hpp_cfg)


def update_plugin_config(c, plugin_id: str, enabled: bool | None = None, proxy_mode: str | None = None) -> dict:
    hpp_cfg = load_hpp_config(c)
    pinfo = hpp_cfg['plugins'].get(plugin_id)
    if not pinfo:
        raise HppError('插件不存在', 404, 'NOT_FOUND')
    if enabled is not None:
        pinfo['enabled'] = bool(enabled)
        save_hpp_config(c, hpp_cfg)
    if proxy_mode is not None:
        save_proxy_config(c, {'plugin_proxy': {plugin_id: proxy_mode}})
    return pinfo


# ── 图片签名代理与 AES-CBC 解密 ─────────────────────────────────────
def _same_origin(a: str, b: str) -> bool:
    pa, pb = urlsplit(a), urlsplit(b)
    return pa.scheme.lower() == pb.scheme.lower() and pa.netloc.lower() == pb.netloc.lower()


def _merge_media_headers(base_headers: dict | None, own_headers: dict | None, target_url: str, origin_url: str) -> dict[str, str]:
    merged: dict[str, str] = {'User-Agent': DEFAULT_UA}
    for layer in (base_headers, own_headers):
        if not isinstance(layer, dict):
            continue
        for k, v in layer.items():
            if v is None:
                continue
            kl = str(k).lower()
            if kl == 'range':
                continue
            if kl in ('cookie', 'authorization') and origin_url and not _same_origin(target_url, origin_url):
                continue
            merged[str(k)] = str(v)
    return merged


def sign_image_ref(ref, plugin_id: str = '', use_proxy: bool = False, default_headers: dict | None = None) -> str:
    if not ref:
        return ''
    if isinstance(ref, str):
        u = ref.strip()
        if not u or u.startswith('/api/watch/image'):
            return u
        if not re.match(r'^https?://', u, re.I):
            return ''
        payload = {'u': u, 'h': _merge_media_headers(default_headers, None, u, u), 'p': bool(use_proxy), 'pid': plugin_id}
        return '/api/watch/image?t=' + _sign_token(PURPOSE_WATCH_IMG, payload, IMAGE_TTL)
    if isinstance(ref, dict):
        u = str(ref.get('url') or '').strip()
        if not re.match(r'^https?://', u, re.I):
            return ''
        payload: dict = {
            'u': u,
            'h': _merge_media_headers(default_headers, ref.get('headers'), u, u),
            'p': bool(use_proxy),
            'pid': plugin_id,
        }
        if isinstance(ref.get('transform'), dict):
            payload['tr'] = ref['transform']
        return '/api/watch/image?t=' + _sign_token(PURPOSE_WATCH_IMG, payload, IMAGE_TTL)
    return ''


def _apply_aes_transform(raw: bytes, transform: dict | None) -> bytes:
    if not isinstance(transform, dict):
        return raw
    if str(transform.get('type') or '').lower() != 'aes-cbc':
        return raw
    key = base64.b64decode(str(transform.get('key') or ''))
    iv = base64.b64decode(str(transform.get('iv') or ''))
    if len(key) not in (16, 24, 32) or len(iv) != 16:
        raise HppError('媒体解密参数无效', 502, 'UPSTREAM_ERROR')
    cipher = Cipher(algorithms.AES(key), modes.CBC(iv))
    dec = cipher.decryptor()
    plain = dec.update(raw) + dec.finalize()
    if str(transform.get('padding') or 'pkcs7').lower() == 'pkcs7':
        unpadder = sym_padding.PKCS7(128).unpadder()
        plain = unpadder.update(plain) + unpadder.finalize()
    return plain


def _sniff_image_mime(data: bytes, fallback: str = 'image/jpeg') -> str:
    if data.startswith(b'\xff\xd8\xff'):
        return 'image/jpeg'
    if data.startswith(b'\x89PNG\r\n\x1a\n'):
        return 'image/png'
    if data[:4] == b'RIFF' and data[8:12] == b'WEBP':
        return 'image/webp'
    if data.startswith((b'GIF87a', b'GIF89a')):
        return 'image/gif'
    return fallback


async def fetch_image(c, token: str) -> tuple[bytes, str]:
    info = _verify_token(PURPOSE_WATCH_IMG, token)
    url = assert_public_url(str(info.get('u') or ''))
    proxy_url = None
    if info.get('p'):
        proxy_url = load_proxy_config(c).get('effective_proxy_url') or None
    headers = info.get('h') if isinstance(info.get('h'), dict) else {'User-Agent': DEFAULT_UA}
    async with _make_client(proxy_url=proxy_url, timeout=15.0) as client:
        r = await client.get(url, headers=headers)
    if r.status_code >= 400:
        raise HppError(f'图片加载失败：HTTP {r.status_code}', 502)
    data = _apply_aes_transform(r.content, info.get('tr'))
    mime = _sniff_image_mime(data, r.headers.get('content-type') or 'image/jpeg')
    return data, mime


# ── 内容归一化与播放代理 ─────────────────────────────────────────────
def _normalize_item(raw: dict, plugin_id: str, use_proxy: bool, default_headers: dict) -> dict | None:
    if not isinstance(raw, dict):
        return None
    item_id = str(raw.get('id') or '').strip()
    title = str(raw.get('title') or '').strip()
    if not item_id or not title:
        return None
    out = {
        'id': item_id[:256],
        'title': title[:200],
        'type': str(raw.get('type') or 'other'),
        'cover': sign_image_ref(raw.get('cover'), plugin_id, use_proxy, default_headers),
        'backdrop': sign_image_ref(raw.get('backdrop'), plugin_id, use_proxy, default_headers),
        'description': str(raw.get('description') or '')[:500],
        'badge': str(raw.get('badge') or '')[:12],
        'score': raw.get('score'),
        'year': raw.get('year'),
        'status': str(raw.get('status') or ''),
        'episodeCount': raw.get('episodeCount') or raw.get('totalEpisodes'),
        'tags': [str(t)[:30] for t in (raw.get('tags') or [])[:10] if t],
    }
    return out


async def get_home(c, plugin_id: str) -> dict:
    hpp_cfg = load_hpp_config(c)
    pinfo = (hpp_cfg.get('plugins') or {}).get(plugin_id) or {}
    default_headers = pinfo.get('default_headers') or {}
    _, use_proxy, _ = effective_proxy_decision(load_proxy_config(c), plugin_id)
    res = await call_plugin(c, plugin_id, 'home.getSections', {})
    raw_secs = res.get('items') if isinstance(res, dict) else (res if isinstance(res, list) else [])
    sections = []
    for sec in raw_secs or []:
        if not isinstance(sec, dict):
            continue
        items = [
            it for it in (_normalize_item(x, plugin_id, use_proxy, default_headers) for x in (sec.get('items') or []))
            if it
        ]
        if items:
            sections.append({
                'id': str(sec.get('id') or ''),
                'title': str(sec.get('title') or '推荐')[:60],
                'more': bool(sec.get('more')),
                'items': items,
            })
    return {'sections': sections}


async def get_categories(c, plugin_id: str) -> dict:
    res = await call_plugin(c, plugin_id, 'catalog.getCategories', {})
    raw_cats = res.get('items') if isinstance(res, dict) else (res if isinstance(res, list) else [])
    cats = []
    for cat in raw_cats or []:
        if not isinstance(cat, dict):
            continue
        cid = str(cat.get('id') or '').strip()
        if not cid:
            continue
        children = []
        for ch in cat.get('children') or []:
            if isinstance(ch, dict) and ch.get('id'):
                children.append({'id': str(ch['id']), 'label': str(ch.get('label') or ch.get('title') or ch['id'])[:40]})
        cats.append({
            'id': cid,
            'label': str(cat.get('label') or cat.get('title') or cid)[:40],
            'children': children,
        })
    return {'categories': cats}


async def list_items(c, plugin_id: str, category: str = '', section: str = '', cursor: str = '') -> dict:
    hpp_cfg = load_hpp_config(c)
    pinfo = (hpp_cfg.get('plugins') or {}).get(plugin_id) or {}
    default_headers = pinfo.get('default_headers') or {}
    _, use_proxy, _ = effective_proxy_decision(load_proxy_config(c), plugin_id)
    if section:
        res = await call_plugin(c, plugin_id, 'home.listSection', {
            'sectionId': section,
            'cursor': cursor or None,
        })
    else:
        res = await call_plugin(c, plugin_id, 'catalog.list', {
            'categoryId': category or None,
            'cursor': cursor or None,
        })
    raw_items = res.get('items') if isinstance(res, dict) else []
    items = [it for it in (_normalize_item(x, plugin_id, use_proxy, default_headers) for x in (raw_items or [])) if it]
    return {'items': items, 'next': res.get('next') if isinstance(res, dict) else None}


async def search_items(c, plugin_id: str, query: str, cursor: str = '') -> dict:
    hpp_cfg = load_hpp_config(c)
    pinfo = (hpp_cfg.get('plugins') or {}).get(plugin_id) or {}
    default_headers = pinfo.get('default_headers') or {}
    _, use_proxy, _ = effective_proxy_decision(load_proxy_config(c), plugin_id)
    res = await call_plugin(c, plugin_id, 'search.search', {
        'query': query,
        'cursor': cursor or None,
    })
    raw_items = res.get('items') if isinstance(res, dict) else []
    items = [it for it in (_normalize_item(x, plugin_id, use_proxy, default_headers) for x in (raw_items or [])) if it]
    return {'items': items, 'next': res.get('next') if isinstance(res, dict) else None}


async def get_detail(c, plugin_id: str, media_id: str) -> dict:
    hpp_cfg = load_hpp_config(c)
    pinfo = (hpp_cfg.get('plugins') or {}).get(plugin_id) or {}
    default_headers = pinfo.get('default_headers') or {}
    _, use_proxy, _ = effective_proxy_decision(load_proxy_config(c), plugin_id)
    res = await call_plugin(c, plugin_id, 'media.getDetail', {'id': media_id, 'mediaId': media_id})
    if not isinstance(res, dict):
        raise HppError('详情结构无效', 502, 'UPSTREAM_CHANGED')
    playlists = []
    for pl in res.get('playlists') or []:
        if not isinstance(pl, dict):
            continue
        eps = []
        for idx, ep in enumerate(pl.get('episodes') or [], start=1):
            if not isinstance(ep, dict) or not ep.get('id'):
                continue
            eps.append({
                'id': str(ep['id']),
                'index': int(ep.get('index') or idx),
                'label': str(ep.get('label') or ep.get('title') or f'第{idx}集')[:60],
                'episodeNumber': ep.get('episodeNumber'),
            })
        if eps:
            playlists.append({
                'id': str(pl.get('id') or f'p{len(playlists)}'),
                'label': str(pl.get('label') or f'线路 {len(playlists) + 1}')[:40],
                'kind': str(pl.get('kind') or 'main'),
                'episodes': eps,
            })
    return {
        'id': str(res.get('id') or media_id),
        'title': str(res.get('title') or '')[:200],
        'type': str(res.get('type') or 'other'),
        'cover': sign_image_ref(res.get('cover'), plugin_id, use_proxy, default_headers),
        'backdrop': sign_image_ref(res.get('backdrop'), plugin_id, use_proxy, default_headers),
        'description': str(res.get('description') or '')[:5000],
        'tags': [str(t)[:30] for t in (res.get('tags') or [])[:20] if t],
        'score': res.get('score'),
        'year': res.get('year'),
        'playlists': playlists,
    }


async def resolve_playback(c, plugin_id: str, media_id: str, playlist_id: str = '',
                           episode_id: str = '', server_id: str = '', reason: str = '') -> dict:
    hpp_cfg = load_hpp_config(c)
    pinfo = (hpp_cfg.get('plugins') or {}).get(plugin_id) or {}
    default_headers = pinfo.get('default_headers') or {}
    _, use_proxy, _ = effective_proxy_decision(load_proxy_config(c), plugin_id)
    res = await call_plugin(c, plugin_id, 'media.resolvePlayback', {
        'mediaId': media_id,
        'id': media_id,
        'playlistId': playlist_id or None,
        'episodeId': episode_id or None,
        'serverId': server_id or None,
        'reason': reason or None,
    }, timeout_sec=30.0)
    if not isinstance(res, dict):
        raise HppError('播放解析结果无效', 502, 'UPSTREAM_CHANGED')

    streams = []
    for s in res.get('streams') or []:
        if not isinstance(s, dict) or not s.get('url'):
            continue
        url = str(s['url']).strip()
        kind = str(s.get('kind') or 'media')
        if kind == 'external':
            streams.append({
                'kind': 'external',
                'external_url': url,
                'label': str(s.get('label') or '外部打开')[:60],
                'format': str(s.get('format') or ''),
            })
            continue
        if kind != 'media':
            continue
        fmt = str(s.get('format') or ('hls' if '.m3u8' in url.lower() else 'progressive'))
        hdrs = _merge_media_headers(default_headers, s.get('headers'), url, url)
        tok = _sign_token(PURPOSE_WATCH_STREAM, {
            'u': url,
            'o': url,
            'f': fmt,
            'h': hdrs,
            'tr': s.get('transforms') or {},
            'p': bool(use_proxy),
            'pid': plugin_id,
        }, STREAM_TTL)
        streams.append({
            'kind': 'media',
            'format': fmt,
            'label': str(s.get('label') or '默认画质')[:60],
            'height': s.get('height'),
            'server_id': str(s.get('serverId') or ''),
            'proxy_url': f'/api/watch/stream?t={tok}',
        })

    servers = []
    for sv in res.get('servers') or []:
        if isinstance(sv, dict) and sv.get('id'):
            servers.append({'id': str(sv['id']), 'label': str(sv.get('label') or sv['id'])[:40]})

    return {'streams': streams, 'servers': servers}


# ── HLS 清单改写与分片/MP4 代理 ───────────────────────────────────
_URI_ATTR_RE = re.compile(r'URI="([^"]+)"')


def _sign_part_url(abs_url: str, origin_url: str, headers: dict, use_proxy: bool,
                   transforms: dict, is_sub_playlist: bool = False, transform_key: str = 'segment') -> str:
    tok = _sign_token(PURPOSE_WATCH_PART, {
        'u': abs_url,
        'o': origin_url,
        'h': _merge_media_headers(headers, None, abs_url, origin_url),
        'p': bool(use_proxy),
        'sub': bool(is_sub_playlist),
        'tr': (transforms or {}).get(transform_key),
        'trs': transforms or {},
    }, PART_TTL)
    return f'/api/watch/part?t={tok}'


def rewrite_hls_playlist(text: str, base_url: str, origin_url: str, headers: dict,
                         use_proxy: bool, transforms: dict | None = None) -> str:
    lines = text.splitlines()
    out: list[str] = []
    expect_sub_playlist = False
    trs = transforms or {}

    for line in lines:
        stripped = line.strip()
        if not stripped:
            out.append(line)
            continue
        if stripped.startswith('#'):
            if stripped.startswith('#EXT-X-STREAM-INF'):
                expect_sub_playlist = True
            if 'URI="' in stripped:
                is_key = stripped.startswith('#EXT-X-KEY')
                is_sub = stripped.startswith('#EXT-X-MEDIA') or stripped.startswith('#EXT-X-I-FRAME-STREAM-INF')

                def _repl(m):
                    abs_u = assert_public_url(urljoin(base_url, m.group(1)))
                    tr_k = 'key' if is_key else ('playlist' if is_sub else 'segment')
                    return 'URI="' + _sign_part_url(abs_u, origin_url, headers, use_proxy, trs, is_sub_playlist=is_sub, transform_key=tr_k) + '"'

                out.append(_URI_ATTR_RE.sub(_repl, line))
            else:
                out.append(line)
        else:
            abs_u = assert_public_url(urljoin(base_url, stripped))
            out.append(_sign_part_url(
                abs_u, origin_url, headers, use_proxy, trs,
                is_sub_playlist=expect_sub_playlist,
                transform_key='playlist' if expect_sub_playlist else 'segment',
            ))
            expect_sub_playlist = False
    return '\n'.join(out) + '\n'


async def serve_stream(c, token: str, range_header: str = '') -> tuple[str, dict, int, bytes | None, tuple | None]:
    """返回 (kind: 'hls'|'relay', headers, status_code, body_bytes_if_hls, (upstream, client)_if_relay)。"""
    info = _verify_token(PURPOSE_WATCH_STREAM, token)
    url = assert_public_url(str(info.get('u') or ''))
    origin_url = str(info.get('o') or url)
    headers = _merge_media_headers(info.get('h'), None, url, origin_url)
    proxy_url = (load_proxy_config(c).get('effective_proxy_url') or None) if info.get('p') else None
    fmt = str(info.get('f') or '').lower()
    trs = info.get('tr') if isinstance(info.get('tr'), dict) else {}

    if fmt == 'hls' or '.m3u8' in url.lower():
        async with _make_client(proxy_url=proxy_url, timeout=20.0) as client:
            r = await client.get(url, headers=headers)
        if r.status_code >= 400:
            raise HppError(f'播放清单加载失败：HTTP {r.status_code}', 502)
        raw = _apply_aes_transform(r.content[:MAX_PLAYLIST_BYTES], trs.get('playlist'))
        text = raw.decode('utf-8', errors='replace')
        if '#EXTM3U' in text or fmt == 'hls':
            rewritten = rewrite_hls_playlist(text, str(r.url), origin_url, headers, bool(info.get('p')), trs)
            return 'hls', {'Cache-Control': 'private, max-age=0, must-revalidate', 'X-Love-Stream': 'hls'}, 200, rewritten.encode('utf-8'), None

    # Progressive MP4 等直通转发（保留 Range）
    req_hdrs = dict(headers)
    if range_header:
        req_hdrs['Range'] = range_header
    client = _make_client(proxy_url=proxy_url, timeout=30.0)
    try:
        req = client.build_request('GET', url, headers=req_hdrs)
        upstream = await client.send(req, stream=True)
    except Exception as exc:
        await client.aclose()
        raise HppError(f'片源连接失败: {exc}', 502)

    if upstream.status_code >= 400:
        code = upstream.status_code
        await upstream.aclose()
        await client.aclose()
        raise HppError(f'片源返回 {code}', 502)

    resp_hdrs = {'Cache-Control': 'private, max-age=0, must-revalidate'}
    for k in ('content-range', 'accept-ranges', 'content-length', 'content-type'):
        if upstream.headers.get(k):
            resp_hdrs[k] = upstream.headers[k]
    return 'relay', resp_hdrs, upstream.status_code, None, (upstream, client)


async def serve_part(c, token: str, range_header: str = '') -> tuple[str, dict, int, bytes | None, tuple | None]:
    info = _verify_token(PURPOSE_WATCH_PART, token)
    url = assert_public_url(str(info.get('u') or ''))
    origin_url = str(info.get('o') or url)
    headers = _merge_media_headers(info.get('h'), None, url, origin_url)
    proxy_url = (load_proxy_config(c).get('effective_proxy_url') or None) if info.get('p') else None
    is_sub = bool(info.get('sub'))
    tr = info.get('tr')
    trs = info.get('trs') if isinstance(info.get('trs'), dict) else {}

    if is_sub or tr:
        async with _make_client(proxy_url=proxy_url, timeout=20.0) as client:
            r = await client.get(url, headers=headers)
        if r.status_code >= 400:
            raise HppError(f'分片加载失败：HTTP {r.status_code}', 502)
        raw = _apply_aes_transform(r.content, tr)
        if is_sub and raw.lstrip().startswith(b'#EXTM3U'):
            rewritten = rewrite_hls_playlist(
                raw.decode('utf-8', errors='replace'),
                str(r.url), origin_url, headers, bool(info.get('p')), trs,
            )
            return 'hls', {'Cache-Control': 'private, max-age=0, must-revalidate'}, 200, rewritten.encode('utf-8'), None
        return 'bytes', {'Cache-Control': 'private, max-age=3600', 'Content-Type': r.headers.get('content-type') or 'application/octet-stream'}, 200, raw, None

    req_hdrs = dict(headers)
    if range_header:
        req_hdrs['Range'] = range_header
    client = _make_client(proxy_url=proxy_url, timeout=30.0)
    try:
        req = client.build_request('GET', url, headers=req_hdrs)
        upstream = await client.send(req, stream=True)
    except Exception as exc:
        await client.aclose()
        raise HppError(f'分片连接失败: {exc}', 502)

    if upstream.status_code >= 400:
        code = upstream.status_code
        await upstream.aclose()
        await client.aclose()
        raise HppError(f'分片返回 {code}', 502)

    resp_hdrs = {'Cache-Control': 'private, max-age=3600'}
    for k in ('content-range', 'accept-ranges', 'content-length', 'content-type'):
        if upstream.headers.get(k):
            resp_hdrs[k] = upstream.headers[k]
    return 'relay', resp_hdrs, upstream.status_code, None, (upstream, client)


def hpp_catalog_payload(c) -> dict:
    hpp_cfg = load_hpp_config(c)
    proxy_cfg = load_proxy_config(c)
    plugins_out = []
    for pid, p in sorted((hpp_cfg.get('plugins') or {}).items(), key=lambda kv: (kv[1].get('name') or kv[0])):
        _, resolved_proxy, configured_mode = effective_proxy_decision(proxy_cfg, pid)
        plugins_out.append({
            'id': pid,
            'name': p.get('name') or pid,
            'version': p.get('version') or '',
            'description': p.get('description') or '',
            'sub_id': p.get('sub_id') or '',
            'enabled': bool(p.get('enabled', True)),
            'mature': bool(p.get('mature', False)),
            'caps': p.get('caps') or [],
            'proxy_mode': configured_mode,
            'resolved_proxy': resolved_proxy,
            'vpn_recommended': is_vpn_recommended(pid),
            'health': _health_of(pid),
            'updated_at': p.get('updated_at') or 0,
        })
    return {
        'subscriptions': hpp_cfg.get('subscriptions') or [],
        'plugins': plugins_out,
    }
