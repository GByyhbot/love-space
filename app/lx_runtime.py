"""Pinned LX script loader and network broker. Never runs scripts in the API process."""
import asyncio
import hashlib
import ipaddress
import json
import logging
import os
import re
import shutil
import socket
import tempfile
import threading
import weakref
from pathlib import Path

import httpx

from . import net_guard

log = logging.getLogger('love.lx')
_ROOT = Path(__file__).parent
_manifest = json.loads((_ROOT / 'lx_sources.json').read_text('utf8'))
SCRIPTS = _manifest['sources']
PLATFORMS = {'kugou': 'kg', 'kuwo': 'kw', 'netease': 'wy', 'qq': 'tx', 'migu': 'mg'}
_cache = {}
_cache_lock = threading.Lock()
_loop_sems: weakref.WeakKeyDictionary = weakref.WeakKeyDictionary()
_loop_sems_lock = threading.Lock()


def _get_slots() -> asyncio.Semaphore:
    loop = asyncio.get_running_loop()
    with _loop_sems_lock:
        sem = _loop_sems.get(loop)
        if sem is None:
            sem = asyncio.Semaphore(2)
            _loop_sems[loop] = sem
        return sem


def _decode(name, raw):
    digest = hashlib.sha1(b'blob %d\0' % len(raw) + raw).hexdigest()
    if digest != SCRIPTS[name]['blob']:
        raise ValueError('脚本校验失败')
    return raw.decode('utf-8-sig')


async def _download(name):
    revision = _manifest['revision']
    url = f'https://raw.githubusercontent.com/pdone/lx-music-source/{revision}/{name}/latest.js'
    async with httpx.AsyncClient(transport=net_guard.PublicTransport(), timeout=8, trust_env=False) as client:
        response = await client.get(url)
        response.raise_for_status()
        return response.content


def _file(name):
    return _ROOT / 'lx_scripts' / (SCRIPTS[name]['blob'] + '.js')


async def _prefetch():
    guard = asyncio.Semaphore(5)
    async def fetch(name):
        async with guard:
            try:
                raw = await _download(name)
                _decode(name, raw)
                _file(name).write_bytes(raw)
            except (httpx.HTTPError, ValueError):
                print(f'LX: {name} will be fetched on demand')
    (_ROOT / 'lx_scripts').mkdir(exist_ok=True)
    await asyncio.gather(*(fetch(name) for name in SCRIPTS))


async def _script(name):
    with _cache_lock:
        cached = _cache.get(name)
    if cached is not None:
        return cached
    path = _file(name)
    raw = path.read_bytes() if path.is_file() else await _download(name)
    decoded = _decode(name, raw)
    with _cache_lock:
        _cache[name] = decoded
    return decoded


async def _request(message):
    url = httpx.URL(message['url'])
    opts = message.get('options') or {}
    method = str(opts.get('method', 'GET')).upper()
    if (url.scheme != 'https' or url.port not in (None, 443) or url.userinfo or not url.host
            or method not in ('GET', 'HEAD', 'POST') or len(str(url)) > 4096):
        raise ValueError()
    host = url.raw_host.decode()
    # Pin the resolved address for the connection, while retaining TLS hostname verification.
    records = await asyncio.get_running_loop().getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    addresses = [ipaddress.ip_address(r[4][0]) for r in records]
    if not addresses or any(not a.is_global or a.is_multicast or a.is_reserved or a.is_loopback
                            or a.is_link_local or a.is_unspecified for a in addresses):
        raise ValueError()
    addresses.sort(key=lambda a: a.version)  # IPv4 优先，避免仅 IPv4 的 Docker 网桥连 IPv6 失败
    blocked_headers = {'host', 'cookie', 'connection', 'content-length', 'transfer-encoding', 'accept-encoding'}
    headers = {k: str(v) for k, v in (opts.get('headers') or {}).items()
               if k.lower() not in blocked_headers and len(str(v)) <= 1024}
    headers.update({'host': host, 'accept-encoding': 'identity'})
    body = opts.get('body', '')
    if not isinstance(body, str):
        body = json.dumps(body)
    if len(body) > 16384:
        raise ValueError()
    async with httpx.AsyncClient(trust_env=False, timeout=4, follow_redirects=False) as client:
        async with client.stream(method, url.copy_with(host=str(addresses[0])), headers=headers,
                                 content=body, extensions={'sni_hostname': host}) as res:
            buf = bytearray()
            async for chunk in res.aiter_raw():
                if len(buf) + len(chunk) > 262144:
                    raise ValueError()
                buf.extend(chunk)
            content = buf.decode('utf8', errors='replace')
            try:
                content = json.loads(content)
            except ValueError:
                pass
            return {'statusCode': res.status_code, 'body': content,
                    'headers': {k: v for k, v in res.headers.items()
                                if k in ('location', 'content-type', 'content-length')}}


def _deno_env() -> dict[str, str]:
    env = {
        'DENO_DIR': str(Path(tempfile.gettempdir()) / 'love-lx'),
        'DENO_NO_UPDATE_CHECK': '1',
    }
    for key in ('PATH', 'SYSTEMROOT', 'WINDIR', 'TEMP', 'TMP', 'USERPROFILE', 'HOME', 'SSL_CERT_FILE'):
        val = os.environ.get(key)
        if val:
            env[key] = val
    return env


async def _run(data):
    proc = await asyncio.create_subprocess_exec(
        shutil.which('deno') or 'deno', 'run', '--no-prompt', '--no-npm', '--no-config', '--no-lock', '--cached-only',
        '--no-remote', '--v8-flags=--max-old-space-size=64', str(_ROOT / 'lx_runner.mjs'),
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE, env=_deno_env())
    try:
        for _ in range(13):
            proc.stdin.write(json.dumps(data, ensure_ascii=False).encode() + b'\n')
            await proc.stdin.drain()
            raw_line = await proc.stdout.readline()
            if not raw_line:
                err_out = (await proc.stderr.read(2048)).decode('utf8', errors='replace').strip() if proc.stderr else ''
                if err_out:
                    log.warning('LX runner exited early: %s', err_out[:400])
                return ''
            msg = json.loads(raw_line)
            if 'id' not in msg:
                if msg.get('error'):
                    log.info('LX script %s returned error: %s', data.get('name'), msg.get('error'))
                return msg.get('url', '')
            data = {'id': msg['id']}
            try:
                data['response'] = await _request(msg)
            except Exception as exc:
                log.debug('LX broker request failed: %s', exc)
                data['error'] = True
        return ''
    finally:
        if proc.returncode is None:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
        await proc.wait()


async def resolve(name, platform, sid, title, artist, quality):
    if name not in SCRIPTS or platform not in PLATFORMS or not re.fullmatch('[a-zA-Z0-9_-]{1,64}', sid):
        return ''
    info = dict(name=title[:120], singer=artist[:200], songmid=sid, id=sid, mid=sid)
    if platform == 'kugou':
        info['hash'] = sid
    if platform == 'kuwo':
        info['rid'] = sid
    if platform == 'migu':
        info['copyrightId'] = sid
    async with asyncio.timeout(18), _get_slots():
        script = await _script(name)
        version = re.search(r'@version\s+([^\s]+)', script)
        return await _run(dict(script=script, source=PLATFORMS[platform], info=info, name=name,
                               version=version[1] if version else '1.0',
                               quality={'standard':'128k', 'lossless':'flac'}.get(quality, '320k')))


if __name__ == '__main__':
    asyncio.run(_prefetch())
