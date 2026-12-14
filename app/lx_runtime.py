"""Pinned LX script loader and network broker. Never runs scripts in the API process."""
import asyncio
import hashlib
import ipaddress
import json
import re
import socket
import shutil
from pathlib import Path

import httpx

_ROOT = Path(__file__).parent
_manifest = json.loads((_ROOT / 'lx_sources.json').read_text('utf8'))
SCRIPTS = _manifest['sources']
PLATFORMS = {'kugou': 'kg', 'kuwo': 'kw', 'netease': 'wy', 'qq': 'tx', 'migu': 'mg'}
_cache = {}
_slots = asyncio.Semaphore(2)


def _decode(name, raw):
    digest = hashlib.sha1(b'blob %d\0' % len(raw) + raw).hexdigest()
    if digest != SCRIPTS[name]['blob']:
        raise ValueError('脚本校验失败')
    return raw.decode('utf-8-sig')


async def _download(name):
    revision = _manifest['revision']
    url = f'https://raw.githubusercontent.com/pdone/lx-music-source/{revision}/{name}/latest.js'
    async with httpx.AsyncClient(timeout=8, trust_env=False) as client:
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
    if name not in _cache:
        path = _file(name)
        raw = path.read_bytes() if path.is_file() else await _download(name)
        _cache[name] = _decode(name, raw)
    return _cache[name]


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
    headers = {k: str(v) for k, v in (opts.get('headers') or {}).items()
               if k.lower() in ('user-agent', 'accept', 'content-type', 'referer', 'origin')}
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


async def _run(data):
    proc = await asyncio.create_subprocess_exec(
        shutil.which('deno') or 'deno', 'run', '--no-prompt', '--no-npm', '--no-config', '--no-lock', '--cached-only',
        '--no-remote', '--v8-flags=--max-old-space-size=64', str(_ROOT / 'lx_runner.mjs'),
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL, env={'DENO_DIR': '/tmp/love-lx', 'DENO_NO_UPDATE_CHECK': '1'})
    try:
        for _ in range(13):
            proc.stdin.write(json.dumps(data, ensure_ascii=False).encode() + b'\n')
            await proc.stdin.drain()
            msg = json.loads(await proc.stdout.readline())
            if 'id' not in msg:
                return msg.get('url', '')
            data = {'id': msg['id']}
            try:
                data['response'] = await _request(msg)
            except Exception:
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
    async with asyncio.timeout(18), _slots:
        script = await _script(name)
        version = re.search(r'@version\s+([^\s]+)', script)
        return await _run(dict(script=script, source=PLATFORMS[platform], info=info, name=name,
                               version=version[1] if version else '1.0',
                               quality={'standard':'128k', 'lossless':'flac'}.get(quality, '320k')))


if __name__ == '__main__':
    asyncio.run(_prefetch())
