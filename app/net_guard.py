"""统一外发网络 SSRF 防护与响应内容嗅探助手。"""
from __future__ import annotations

import asyncio
import ipaddress
import os
import socket
from urllib.parse import urljoin, urlsplit

import httpx


def is_public_ip(raw_ip: str | ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    """严格公网 IP 判定：拒绝回环、私网、链路本地、保留、组播、未指定与 CGNAT/云元数据段（如 100.64.0.0/10、100.100.100.200）。"""
    ip = raw_ip if isinstance(raw_ip, (ipaddress.IPv4Address, ipaddress.IPv6Address)) else ipaddress.ip_address(raw_ip)
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return (
        ip.is_global
        and not ip.is_private
        and not ip.is_loopback
        and not ip.is_link_local
        and not ip.is_reserved
        and not ip.is_multicast
        and not ip.is_unspecified
    )


def is_loopback_or_metadata_ip(raw_ip: str | ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    """用于允许局域网自建服务（如 Docker sidecar / 家庭 NAS）但严禁回环与云元数据的场景。"""
    ip = raw_ip if isinstance(raw_ip, (ipaddress.IPv4Address, ipaddress.IPv6Address)) else ipaddress.ip_address(raw_ip)
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    if ip.is_loopback or ip.is_link_local or ip.is_unspecified or ip.is_multicast or ip.is_reserved:
        return True
    if isinstance(ip, ipaddress.IPv4Address) and ip in ipaddress.ip_network('100.64.0.0/10'):
        return True
    return False


def is_blocked_hostname(host: str) -> bool:
    h = (host or '').strip().lower().rstrip('.')
    if not h:
        return True
    if h in ('localhost', 'localhost.localdomain', 'metadata.google.internal', 'metadata'):
        return True
    if h.endswith('.local') or h.endswith('.internal') or h.endswith('.localhost'):
        return True
    try:
        return not is_public_ip(h)
    except ValueError:
        return False


def resolve_public_ips(host: str, port: int | None = None, *, allowed_private_hosts: set[str] | None = None) -> list[str]:
    """解析域名并校验全部 A/AAAA 结果均为严格公网 IP。"""
    h = (host or '').strip().lower().rstrip('.')
    if not h:
        raise ValueError('目标地址无效')
    allowed = bool(allowed_private_hosts and h in allowed_private_hosts)
    if h in ('localhost', 'localhost.localdomain', 'metadata.google.internal', 'metadata') or h.endswith('.localhost'):
        raise ValueError('目标地址不可用')
    if not allowed and is_blocked_hostname(h):
        raise ValueError('目标地址指向内网或保留地址，已拒绝')
    infos = socket.getaddrinfo(h, port, proto=socket.IPPROTO_TCP)
    ips: list[str] = []
    for info in infos:
        addr = info[4][0]
        if not is_public_ip(addr) and not (allowed and _lan(addr)):
            raise ValueError('目标地址指向内网或保留地址，已拒绝')
        if addr not in ips:
            ips.append(addr)
    if not ips:
        raise ValueError('目标地址无法解析')
    return sorted(ips, key=lambda ip: ipaddress.ip_address(ip).version)


def detect_raster_image_mime(head: bytes) -> str | None:
    """根据文件头魔数识别光栅图片类型，拒绝 SVG / HTML / JSON 等非图片响应。"""
    if not head:
        return None
    if head.startswith(b'\xff\xd8\xff'):
        return 'image/jpeg'
    if head.startswith(b'\x89PNG\r\n\x1a\n'):
        return 'image/png'
    if head.startswith((b'GIF87a', b'GIF89a')):
        return 'image/gif'
    if len(head) >= 12 and head[:4] == b'RIFF' and head[8:12] == b'WEBP':
        return 'image/webp'
    return None


def make_redirect_guard(validator):
    """生成 httpx async response event_hook：在跟随 3xx 重定向前校验目标 URL。"""
    async def _on_response(response: httpx.Response) -> None:
        if response.is_redirect:
            loc = response.headers.get('location')
            if loc:
                target = urljoin(str(response.request.url), loc)
                validator(target)
    return _on_response


# 只有部署侧声明的服务可以使用私网。例外不包含回环、链路本地或共享地址。
_LAN = tuple(ipaddress.ip_network(n) for n in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7'))


def _lan(ip):
    value = ipaddress.ip_address(ip)
    if value.version == 6 and value.ipv4_mapped:
        value = value.ipv4_mapped
    return any(value in subnet for subnet in _LAN)


def origin(value):
    url = httpx.URL(value)
    host = url.raw_host.decode('ascii').lower()
    if (url.scheme not in ('http', 'https') or not host or url.userinfo
            or '%' in host or '\\' in host or url.port == 0):
        raise ValueError('外部地址格式不正确')
    return url.scheme, host, url.port or (443 if url.scheme == 'https' else 80)


def configured(*names):
    result = set()
    for name in names:
        value = os.getenv(name, '').strip()
        if value:
            try:
                result.add(origin(value))
            except (ValueError, httpx.InvalidURL):
                continue
    return result


def _destination(request, private_origins):
    try:
        key = origin(request.url)
        _, host, port = key
        allowed = {host.rstrip('.')} if key in private_origins else None
        return resolve_public_ips(host, port, allowed_private_hosts=allowed)
    except ValueError as exc:
        raise httpx.ConnectError('目标地址不符合外发策略', request=request) from exc
    except OSError as exc:
        raise httpx.ConnectError('目标地址解析失败', request=request) from exc


def _pinned(request, address):
    # 不改原请求，保留 httpx 的相对跳转、Cookie 域和响应 URL 语义。
    url = request.url
    headers = request.headers.copy()
    headers['host'] = url.netloc.decode('ascii')
    headers.pop('proxy-authorization', None)
    return httpx.Request(
        request.method, url.copy_with(host=address), headers=headers, stream=request.stream,
        extensions={**request.extensions, 'sni_hostname': url.raw_host.decode('ascii')},
    )


class PublicTransport(httpx.AsyncHTTPTransport):
    """逐跳检查实际发出的 URL。禁用池内跨域 IP 连接复用，保留 TLS 域名校验。"""

    def __init__(self, *, private_origins=(), proxy=None):
        self.private_origins = frozenset(private_origins)
        self.tunnel = bool(proxy and httpx.URL(proxy).scheme in ('http', 'https'))
        super().__init__(proxy=proxy, trust_env=False, limits=httpx.Limits(max_keepalive_connections=0))

    async def handle_async_request(self, request):
        # httpx 在重定向时继承 extensions。外部链接不能借跳转进入已授权服务。
        current = (request.url.scheme, request.url.netloc)
        initial = request.extensions.setdefault('love_initial_origin', current)
        if initial != current:
            request.extensions['love_initial_origin'] = None
        permitted = self.private_origins if initial == current else ()
        timeout = request.extensions.get('timeout', {}).get('connect')
        try:
            addresses = await asyncio.wait_for(
                asyncio.to_thread(_destination, request, permitted), timeout=timeout)
        except asyncio.TimeoutError as exc:
            raise httpx.ConnectTimeout('目标地址解析超时', request=request) from exc
        # HTTP CONNECT 由管理员指定的上游解析域名，需在该代理同步限制出站。
        # httpcore 的 CONNECT 使用目标名验证证书，不能直接以 IP 替换。
        if self.tunnel and request.url.scheme == 'https':
            outgoing = _pinned(request, request.url.host)
            return await super().handle_async_request(outgoing)
        for index, address in enumerate(addresses[:2]):
            try:
                return await super().handle_async_request(_pinned(request, address))
            except (httpx.ConnectError, httpx.ConnectTimeout):
                if index or len(addresses) == 1:
                    raise


class NotificationTransport(httpx.HTTPTransport):
    def __init__(self, allowed):
        self.private_origins = {('https', host, 443) for host in allowed}
        super().__init__(trust_env=False, limits=httpx.Limits(max_keepalive_connections=0))

    def handle_request(self, request):
        if request.url.scheme != 'https' or request.url.port not in (None, 443):
            raise httpx.ConnectError('通知地址需要标准 HTTPS 端口', request=request)
        address = _destination(request, self.private_origins)[0]
        return super().handle_request(_pinned(request, address))


def watch_transport(proxy=None, *, capy=False):
    if proxy and proxy != os.getenv('WATCH_PROXY', '').strip():
        raise ValueError('服务端一起看代理需由管理员在 WATCH_PROXY 中配置')
    return PublicTransport(private_origins=configured('CAPY_BASE') if capy and not proxy else (), proxy=proxy)
