"""以原始 ASGI 对端为信任边界。启动 Uvicorn 时必须关闭自动代理头解析。"""
import ipaddress
import os
import re
from dataclasses import dataclass
from functools import lru_cache
from urllib.parse import urlsplit

from .config import route_origins


def _ip(value):
    if '%' in value:
        return None
    try:
        addr = ipaddress.ip_address(value)
    except ValueError:
        return None
    return getattr(addr, 'ipv4_mapped', None) or addr


_LAN = tuple(map(ipaddress.ip_network, (
    '127.0.0.0/8', '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16',
    '169.254.0.0/16', '::1/128', 'fc00::/7', 'fe80::/10',
)))


def _lan(addr):
    return addr is not None and any(addr in net for net in _LAN)


@lru_cache(maxsize=8)
def _proxies(raw):
    # 仅接受逐个列出的地址，拒绝通配和整个共享网段。
    result = set()
    for item in raw.split(','):
        if item.strip():
            addr = _ip(item.strip())
            if addr is None or addr.is_unspecified or addr.is_multicast:
                raise ValueError('TRUSTED_PROXY_IPS 只能包含明确的代理 IP')
            result.add(addr)
    return result


def _single(headers, name):
    values = headers.getlist(name)
    if len(values) > 1:
        raise ValueError('重复的请求头')
    return values[0].strip() if values else ''


def _authority(value, https):
    if not re.fullmatch(r'(?:[a-zA-Z0-9_.-]+|\[[a-fA-F0-9:.]+\])(?::[0-9]+)?', value):
        raise ValueError('无效主机')
    parsed = urlsplit('//' + value)
    if parsed.port == 0:
        raise ValueError('无效端口')
    return https, parsed.hostname, parsed.port or (443 if https else 80)


def _origin(value):
    if re.search(r'\s', value):
        return None
    parsed = urlsplit(value)
    if parsed.scheme not in ('https', 'http') or value.lower() != parsed.scheme + '://' + parsed.netloc.lower():
        return None
    return _authority(parsed.netloc, parsed.scheme == 'https')


@dataclass(frozen=True)
class Access:
    peer: str
    proxied: bool
    client: str
    https: bool
    authority: tuple
    lan_http: bool

    def allows_origin(self, value):
        origin = _origin(value)
        if not origin:
            return False
        if origin == self.authority:
            return True
        if not self.https or not origin[0]:
            return False
        allowed = [*route_origins(), os.getenv('PUBLIC_URL', '').rstrip('/')]
        allowed.extend('https://' + h.strip() for h in os.getenv('ALLOWED_HOSTS', '').split(',') if h.strip())
        return any(origin == _origin(entry) for entry in allowed if entry)


def access(request):
    if 'love_access' in request.scope:
        return request.scope['love_access']
    raw = request.client.host if request.client else ''
    peer = _ip(raw)
    proxied = peer in _proxies(os.getenv('TRUSTED_PROXY_IPS', ''))
    headers = request.headers
    host = _single(headers, 'host')
    https = request.scope.get('scheme') == 'https'
    client = peer
    if proxied:
        # 代理必须覆盖协议和主机。缺少外部协议时不推断为 HTTPS。
        proto = _single(headers, 'x-forwarded-proto').lower()
        if proto not in ('', 'https', 'http'):
            raise ValueError('无效代理协议')
        https = proto == 'https'
        host = _single(headers, 'x-forwarded-host') or host
        real = _single(headers, 'x-real-ip')
        last = _single(headers, 'x-forwarded-for').rsplit(',', 1)[-1].strip()
        client = _ip(real or last) or peer
    authority = _authority(host, https)
    name = authority[1]
    local_name = _lan(_ip(name)) or name == 'localhost.localdomain' or (
        _ip(name) is None and ('.' not in name or name.endswith(('.lan', '.local', '.home', '.internal'))))
    lan_http = not https and not proxied and _lan(peer) and local_name
    result = Access(str(peer or raw), proxied, str(client or raw or 'local'), https, authority, lan_http)
    request.scope['love_access'] = result
    return result
