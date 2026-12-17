"""统一外发网络 SSRF 防护与响应内容嗅探助手。"""
from __future__ import annotations

import ipaddress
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
    if allowed_private_hosts and h in allowed_private_hosts:
        return [h]
    if is_blocked_hostname(h):
        raise ValueError('目标地址指向内网或保留地址，已拒绝')
    infos = socket.getaddrinfo(h, port, proto=socket.IPPROTO_TCP)
    ips: list[str] = []
    for info in infos:
        addr = info[4][0]
        if not is_public_ip(addr):
            raise ValueError('目标地址指向内网或保留地址，已拒绝')
        if addr not in ips:
            ips.append(addr)
    if not ips:
        raise ValueError('目标地址无法解析')
    return ips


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
