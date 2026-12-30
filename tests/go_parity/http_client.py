"""Minimal, dependency-free dynamic request path for the parity suite.

The parity runner needs to drive an *unspecified* server implementation from
its HTTP surface alone, so the client below intentionally avoids external
packages.  It supports the small subset of HTTP/1.1 the suite relies on:

* ``Connection: close`` (one connection per request, no keep-alive reuse);
* manual ``Host`` / ``Cookie`` headers (cookies are replayed explicitly,
  which makes per-user virtual hosts trivial);
* chunked and content-length response bodies;
* raw request bytes for malformed-request tests.

Cookie jars are stored per user alias and per origin so that every request is
replayed with exactly the cookies that server issued.
"""
from __future__ import annotations

import json
import socket
import ssl
from dataclasses import dataclass, field
from typing import Any
from urllib.parse import urlsplit

DEFAULT_TIMEOUT = 30.0
CHUNK = 65536


class HttpError(RuntimeError):
    pass


class TransportError(HttpError):
    """Connection-level failure (timeout, reset, refused)."""


@dataclass
class RawResponse:
    status: int
    reason: str
    headers: list[tuple[str, str]]
    body: bytes

    def header(self, name: str) -> str | None:
        lower = name.lower()
        values = [value for key, value in self.headers if key.lower() == lower]
        if not values:
            return None
        return ", ".join(values)

    def headers_dict(self) -> dict[str, str]:
        out: dict[str, str] = {}
        for key, value in self.headers:
            lower = key.lower()
            if lower in out:
                out[lower] = out[lower] + ", " + value
            else:
                out[lower] = value
        return out

    def json(self) -> Any:
        text = self.body.decode("utf-8")
        return json.loads(text)

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", errors="replace")


@dataclass
class _Options:
    timeout: float = DEFAULT_TIMEOUT
    host: str = "127.0.0.1"
    port: int = 0
    tls: bool = False
    server_hostname: str | None = None


def _read_headers(sock: socket.socket, buf: bytearray) -> tuple[bytes, bytearray]:
    while True:
        index = buf.find(b"\r\n\r\n")
        if index >= 0:
            head = bytes(buf[:index])
            rest = buf[index + 4:]
            return head, rest
        data = sock.recv(CHUNK)
        if not data:
            raise TransportError("connection closed while reading headers")
        buf.extend(data)


def _read_exact(sock: socket.socket, buf: bytearray, length: int) -> tuple[bytes, bytearray]:
    while len(buf) < length:
        data = sock.recv(CHUNK)
        if not data:
            raise TransportError(f"connection closed after {len(buf)} of {length} body bytes")
        buf.extend(data)
    return bytes(buf[:length]), buf[length:]


def _read_chunked(sock: socket.socket, buf: bytearray) -> tuple[bytes, bytearray]:
    body = bytearray()
    while True:
        while b"\r\n" not in buf:
            data = sock.recv(CHUNK)
            if not data:
                raise TransportError("connection closed while reading chunk size")
            buf.extend(data)
        index = buf.find(b"\r\n")
        size_line = bytes(buf[:index])
        del buf[:index + 2]
        size = int(size_line.split(b";")[0].strip(), 16)
        if size == 0:
            # trailers until blank line
            while True:
                while b"\r\n" not in buf:
                    data = sock.recv(CHUNK)
                    if not data:
                        return bytes(body), buf
                    buf.extend(data)
                index = buf.find(b"\r\n")
                line = bytes(buf[:index])
                del buf[:index + 2]
                if line == b"":
                    return bytes(body), buf
        chunk, buf = _read_exact(sock, buf, size)
        body.extend(chunk)
        while len(buf) < 2:
            data = sock.recv(CHUNK)
            if not data:
                raise TransportError("connection closed after chunk data")
            buf.extend(data)
        del buf[:2]  # trailing CRLF


def _read_body(sock: socket.socket, buf: bytearray, headers: list[tuple[str, str]], method: str, status: int) -> tuple[bytes, bytearray]:
    if method == "HEAD" or status in (204, 304) or 100 <= status < 200:
        return b"", buf
    transfer = ""
    length = None
    for key, value in headers:
        lower = key.lower()
        if lower == "transfer-encoding":
            transfer = value.lower()
        elif lower == "content-length":
            try:
                length = int(value.strip())
            except ValueError:
                length = None
    if "chunked" in transfer:
        return _read_chunked(sock, buf)
    if length is not None:
        return _read_exact(sock, buf, length)
    # no framing: read until close
    chunks = [bytes(buf)]
    while True:
        data = sock.recv(CHUNK)
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks), bytearray()


def _parse_head(head: bytes) -> tuple[int, str, list[tuple[str, str]]]:
    lines = head.split(b"\r\n")
    start = lines[0].decode("latin-1")
    parts = start.split(" ", 2)
    if len(parts) < 2 or not parts[0].startswith("HTTP/"):
        raise HttpError(f"malformed status line: {start!r}")
    try:
        status = int(parts[1])
    except ValueError as exc:
        raise HttpError(f"malformed status code: {start!r}") from exc
    reason = parts[2] if len(parts) > 2 else ""
    headers: list[tuple[str, str]] = []
    for raw in lines[1:]:
        if not raw:
            continue
        text = raw.decode("latin-1")
        if ":" not in text:
            raise HttpError(f"malformed header line: {text!r}")
        key, value = text.split(":", 1)
        headers.append((key.strip(), value.strip()))
    return status, reason, headers


def _open_socket(options: _Options) -> socket.socket:
    sock = socket.create_connection((options.host, options.port), timeout=options.timeout)
    sock.settimeout(options.timeout)
    if options.tls:
        context = ssl.create_default_context()
        sock = context.wrap_socket(sock, server_hostname=options.server_hostname or options.host)
    return sock


def encode_target(target: str) -> str:
    """Percent-encode non-ASCII characters in the request target (UTF-8)."""
    from urllib.parse import quote

    return quote(target, safe="/?&=%:@!$'()*+,;~-._[]")


def _build_request(method: str, target: str, headers: list[tuple[str, str]], body: bytes | None) -> bytes:
    lines = [f"{method} {encode_target(target)} HTTP/1.1"]
    has_host = any(key.lower() == "host" for key, _ in headers)
    if not has_host:
        raise HttpError("Host header required")
    has_connection = any(key.lower() == "connection" for key, _ in headers)
    for key, value in headers:
        lines.append(f"{key}: {value}")
    if not has_connection:
        lines.append("Connection: close")
    if body is not None and not any(key.lower() in ("content-length", "transfer-encoding") for key, _ in headers):
        lines.append(f"Content-Length: {len(body)}")
    head = ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1")
    return head + (body or b"")


def read_raw(base_url: str, raw_hex: bytes, *, timeout: float = DEFAULT_TIMEOUT) -> RawResponse:
    """Send raw bytes to the server and read the first response (diagnostics)."""
    parts = urlsplit(base_url)
    options = _Options(timeout=timeout, host=parts.hostname or "127.0.0.1", port=parts.port or 80, tls=parts.scheme == "https")
    sock = _open_socket(options)
    try:
        sock.sendall(raw_hex)
        buf = bytearray()
        head, buf = _read_headers(sock, buf)
        status, reason, headers = _parse_head(head)
        body, buf = _read_body(sock, buf, headers, "GET", status)
        return RawResponse(status, reason, headers, body)
    finally:
        try:
            sock.close()
        except OSError:
            pass


@dataclass
class Session:
    """Cookie jar + default headers bound to one origin."""

    base_url: str
    timeout: float = DEFAULT_TIMEOUT
    default_headers: list[tuple[str, str]] = field(default_factory=lambda: [("User-Agent", "love-parity/1.0")])
    cookies: dict[str, str] = field(default_factory=dict)
    closed: bool = False

    def __post_init__(self) -> None:
        parts = urlsplit(self.base_url)
        self.scheme = parts.scheme
        self.hostname = parts.hostname or "127.0.0.1"
        self.port = parts.port or (443 if self.scheme == "https" else 80)
        self.host_header = parts.netloc

    # -- cookie handling ---------------------------------------------------
    def set_cookie(self, name: str, value: str) -> None:
        self.cookies[name] = value

    def cookie_header(self) -> str:
        return "; ".join(f"{name}={value}" for name, value in self.cookies.items())

    def _store_cookies(self, headers: list[tuple[str, str]]) -> None:
        for key, value in headers:
            if key.lower() == "set-cookie":
                pair = value.split(";", 1)[0]
                if "=" in pair:
                    name, val = pair.split("=", 1)
                    self.cookies[name.strip()] = val.strip()

    def cookie_dict(self) -> dict[str, str]:
        return dict(self.cookies)

    def reset_cookies(self, cookies: dict[str, str]) -> None:
        self.cookies = dict(cookies)

    # -- requests ----------------------------------------------------------
    def request(
        self,
        method: str,
        path: str,
        *,
        headers: dict[str, str] | None = None,
        body: bytes | None = None,
        timeout: float | None = None,
        record_cookies: bool = True,
        send_cookies: bool = True,
    ) -> RawResponse:
        explicit_cookie = False
        merged: list[tuple[str, str]] = list(self.default_headers)
        host_set = False
        for key, value in (headers or {}).items():
            lower = key.lower()
            if lower == "host":
                host_set = True
            if lower == "cookie":
                explicit_cookie = True
            merged.append((key, value))
        if not host_set:
            merged.append(("Host", self.host_header))
        if not explicit_cookie and send_cookies and self.cookies:
            merged.append(("Cookie", self.cookie_header()))
        payload = _build_request(method.upper(), path, merged, body)
        options = _Options(
            timeout=timeout if timeout is not None else self.timeout,
            host=self.hostname,
            port=self.port,
            tls=self.scheme == "https",
            server_hostname=self.hostname,
        )
        try:
            sock = _open_socket(options)
        except OSError as exc:
            raise TransportError(f"connect {self.hostname}:{self.port} failed: {exc}") from exc
        try:
            sock.sendall(payload)
            buf = bytearray()
            head, buf = _read_headers(sock, buf)
            status, reason, resp_headers = _parse_head(head)
            body_bytes, buf = _read_body(sock, buf, resp_headers, method.upper(), status)
            if record_cookies:
                self._store_cookies(resp_headers)
            return RawResponse(status, reason, resp_headers, body_bytes)
        except socket.timeout as exc:
            raise TransportError(f"request {method} {path} timed out") from exc
        except OSError as exc:
            raise TransportError(f"request {method} {path} failed: {exc}") from exc
        finally:
            try:
                sock.close()
            except OSError:
                pass

    def get(self, path: str, **kw: Any) -> RawResponse:
        return self.request("GET", path, **kw)

    def post(self, path: str, **kw: Any) -> RawResponse:
        return self.request("POST", path, **kw)

    def close(self) -> None:
        self.closed = True


def encode_json(value: Any) -> bytes:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def encode_form(fields: dict[str, str]) -> tuple[bytes, str]:
    from urllib.parse import urlencode

    return urlencode(fields).encode("utf-8"), "application/x-www-form-urlencoded"
