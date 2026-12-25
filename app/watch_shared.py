"""Shared routing policy and signed cover references for Capy and legacy HPP."""
from __future__ import annotations

import base64
import hashlib
import hmac
import importlib.util
import ipaddress
import json
import os
import re
import time
from urllib.parse import urlsplit

from . import db, security

PROXY_SETTING_KEY = 'watch_proxy'
PURPOSE_WATCH_IMG = b'love-space:watch-img:v1'
IMAGE_TTL = 12 * 3600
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


class HppError(Exception):
    def __init__(self, message: str, status: int = 502, code: str = 'UPSTREAM_ERROR'):
        super().__init__(message)
        self.status = status
        self.code = code


def _now() -> float:
    return time.time()


def _b64u_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode('ascii').rstrip('=')


def _b64u_decode(text: str) -> bytes:
    pad = '=' * (-len(text) % 4)
    return base64.urlsafe_b64decode(text + pad)


def sign_token(purpose: bytes, payload: dict, ttl: int) -> str:
    data = dict(payload)
    data['exp'] = int(_now()) + ttl
    raw = json.dumps(data, separators=(',', ':'), ensure_ascii=False).encode('utf-8')
    b64 = _b64u_encode(raw)
    sig = hmac.new(security.secret_key(), purpose + b':' + b64.encode('ascii'), hashlib.sha256).digest()
    return f'{b64}.{_b64u_encode(sig)}'


def verify_token(purpose: bytes, token: str) -> dict:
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
    from . import net_guard
    parsed = urlsplit(url)
    host = (parsed.hostname or '').strip().lower()
    return net_guard.is_blocked_hostname(host)


def assert_public_url(url: str, *, resolve_dns: bool = False) -> str:
    from . import net_guard
    parsed = urlsplit((url or '').strip())
    if parsed.scheme.lower() not in ('http', 'https'):
        raise HppError('仅允许 http/https 地址', 400, 'NETWORK')
    if not parsed.hostname or parsed.username or parsed.password:
        raise HppError('目标地址格式不安全', 400, 'NETWORK')
    if is_private_or_lan_host(url):
        raise HppError('不允许访问内网或回环地址', 403, 'NETWORK')
    if resolve_dns:
        try:
            net_guard.resolve_public_ips(parsed.hostname, parsed.port)
        except OSError:
            raise HppError('无法解析目标地址', 502, 'NETWORK') from None
        except ValueError:
            raise HppError('不允许访问内网或回环地址', 403, 'NETWORK') from None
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


def same_origin(a: str, b: str) -> bool:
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
            if kl in ('cookie', 'authorization') and origin_url and not same_origin(target_url, origin_url):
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
        return '/api/watch/image?t=' + sign_token(PURPOSE_WATCH_IMG, payload, IMAGE_TTL)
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
        return '/api/watch/image?t=' + sign_token(PURPOSE_WATCH_IMG, payload, IMAGE_TTL)
    return ''


# 向后兼容旧私有函数名别名
_sign_token = sign_token
_verify_token = verify_token
_same_origin = same_origin
