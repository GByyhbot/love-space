"""Optional authenticated HPP routes for server-backed players and older clients."""
import asyncio
import logging
from urllib.parse import urlparse, urlunparse

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from . import dramas, hpp_host
from .db import connect
from .security import current_user

router = APIRouter()
log = logging.getLogger('love.space')


@router.get('/api/watch/hpp/catalog')
def server_plugins(user=Depends(current_user)):
    # No automatic subscription sync or disclosure of proxy credentials.
    with connect() as c:
        plugins = hpp_host.hpp_catalog_payload(c)['plugins']
    return {'plugins': [{key: p[key] for key in ('id', 'name', 'version', 'description', 'mature', 'caps')
                         if key in p} for p in plugins if p.get('enabled', True)]}


class WatchProxyIn(BaseModel):
    proxy_url: str | None = Field(default=None, max_length=256)
    default_mode: str | None = Field(default=None, max_length=16)
    manifest_use_proxy: bool | None = None
    plugin_proxy: dict[str, str] | None = None


class WatchProxyTestIn(BaseModel):
    proxy_url: str = Field(min_length=1, max_length=256)


class HppSubIn(BaseModel):
    url: str = Field(min_length=1, max_length=512)
    name: str = Field(default='', max_length=60)


class HppPluginPatchIn(BaseModel):
    enabled: bool | None = None
    proxy_mode: str | None = Field(default=None, max_length=16)


def _mask_proxy_url(raw: str) -> str:
    """脱敏代理 URL 中的用户名/密码，避免向已登录客户端回显凭据。"""
    s = (raw or '').strip()
    if not s or '@' not in s:
        return s
    try:
        p = urlparse(s)
        if not p.username and not p.password:
            return s
        host = p.hostname or ''
        if ':' in host and not host.startswith('['):
            host = f'[{host}]'
        netloc = f'***@{host}:{p.port}' if p.port else f'***@{host}'
        return urlunparse((p.scheme, netloc, p.path, p.params, p.query, p.fragment))
    except Exception:
        return '***'


def _public_proxy_cfg(cfg: dict) -> dict:
    out = dict(cfg or {})
    for k in ('proxy_url', 'env_proxy'):
        if isinstance(out.get(k), str):
            out[k] = _mask_proxy_url(out[k])
    return out


@router.get('/api/watch/proxy')
def get_watch_proxy(user=Depends(current_user)):
    with connect() as c:
        return _public_proxy_cfg(hpp_host.load_proxy_config(c))


@router.put('/api/watch/proxy')
def put_watch_proxy(body: WatchProxyIn, user=Depends(current_user)):
    with connect() as c:
        try:
            return hpp_host.save_proxy_config(c, body.model_dump(exclude_none=True))
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.post('/api/watch/proxy/test')
async def post_watch_proxy_test(body: WatchProxyTestIn, user=Depends(current_user)):
    try:
        return await hpp_host.test_proxy(body.proxy_url)
    except hpp_host.HppError as exc:
        raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/sources')
async def watch_sources(refresh: bool = False, user=Depends(current_user)):
    with connect() as c:
        proxy_cfg = _public_proxy_cfg(hpp_host.load_proxy_config(c))
        hpp_data = hpp_host.hpp_catalog_payload(c)
    if not hpp_data.get('plugins') and hpp_data.get('subscriptions'):
        try:
            await asyncio.wait_for(hpp_host.sync_subscription(), timeout=25.0)
        except Exception as exc:
            log.warning('auto sync hpp subscriptions failed: %s', exc)
        with connect() as c:
            hpp_data = hpp_host.hpp_catalog_payload(c)
    with connect() as c:
        capy_data = await dramas.catalog(c, refresh=refresh)
    return {
        'proxy': proxy_cfg,
        'hpp': hpp_data,
        'capy': capy_data,
    }


@router.post('/api/watch/hpp/subscriptions')
async def add_hpp_subscription(body: HppSubIn, user=Depends(current_user)):
    with connect() as c:
        try:
            sub = hpp_host.add_subscription(c, body.url, body.name)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    try:
        sync_res = await hpp_host.sync_subscription(sub['id'])
    except hpp_host.HppError as exc:
        raise HTTPException(exc.status, str(exc))
    return {'subscription': sub, 'sync': sync_res}


@router.delete('/api/watch/hpp/subscriptions/{sub_id}')
def delete_hpp_subscription(sub_id: str, user=Depends(current_user)):
    with connect() as c:
        try:
            hpp_host.remove_subscription(c, sub_id)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    return {'ok': True}


@router.post('/api/watch/hpp/sync')
async def sync_hpp_subscriptions(sub_id: str = '', user=Depends(current_user)):
    try:
        return await hpp_host.sync_subscription(sub_id.strip() or None)
    except hpp_host.HppError as exc:
        raise HTTPException(exc.status, str(exc))


@router.put('/api/watch/hpp/plugins/{plugin_id}')
def patch_hpp_plugin(plugin_id: str, body: HppPluginPatchIn, user=Depends(current_user)):
    with connect() as c:
        try:
            plugin = hpp_host.update_plugin_config(c, plugin_id, enabled=body.enabled, proxy_mode=body.proxy_mode)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    return {'ok': True, 'plugin': plugin}


@router.get('/api/watch/hpp/{plugin_id}/home')
async def hpp_home(plugin_id: str, user=Depends(current_user)):
    with connect() as c:
        try:
            return await hpp_host.get_home(c, plugin_id)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/hpp/{plugin_id}/categories')
async def hpp_categories(plugin_id: str, user=Depends(current_user)):
    with connect() as c:
        try:
            return await hpp_host.get_categories(c, plugin_id)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/hpp/{plugin_id}/list')
async def hpp_list(plugin_id: str, category: str = '', section: str = '', cursor: str = '',
                   user=Depends(current_user)):
    with connect() as c:
        try:
            return await hpp_host.list_items(c, plugin_id, category=category, section=section, cursor=cursor)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/hpp/{plugin_id}/search')
async def hpp_search(plugin_id: str, q: str = '', cursor: str = '', user=Depends(current_user)):
    if not q.strip():
        return {'items': [], 'next': None}
    with connect() as c:
        try:
            return await hpp_host.search_items(c, plugin_id, q.strip(), cursor=cursor)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/hpp/{plugin_id}/detail')
async def hpp_detail(plugin_id: str, id: str = '', user=Depends(current_user)):
    if not id.strip():
        raise HTTPException(400, '缺少作品编号')
    with connect() as c:
        try:
            return await hpp_host.get_detail(c, plugin_id, id.strip())
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/hpp/{plugin_id}/playback')
async def hpp_playback(plugin_id: str, media_id: str = '', playlist_id: str = '',
                       episode_id: str = '', server_id: str = '', reason: str = '',
                       user=Depends(current_user)):
    if not media_id.strip():
        raise HTTPException(400, '缺少作品编号')
    with connect() as c:
        try:
            return await hpp_host.resolve_playback(
                c, plugin_id, media_id.strip(),
                playlist_id=playlist_id, episode_id=episode_id,
                server_id=server_id, reason=reason,
            )
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))


@router.get('/api/watch/search')
async def watch_aggregate_search(q: str = '', source: str = '', user=Depends(current_user)):
    query = q.strip()
    if not query:
        return {'groups': []}
    with connect() as c:
        hpp_cfg = hpp_host.load_hpp_config(c)
        capy_cat = await dramas.catalog(c, refresh=False)
        capy_cfg = dramas.load_config(c)
        proxy_cfg = hpp_host.load_proxy_config(c)

    sem = asyncio.Semaphore(6)
    tasks = []

    async def _search_hpp(pid: str, pname: str):
        async with sem:
            try:
                with connect() as c:
                    res = await asyncio.wait_for(hpp_host.search_items(c, pid, query), timeout=10.0)
                return {
                    'source_type': 'hpp',
                    'key': pid,
                    'name': pname,
                    'plugin_id': pid,
                    'items': (res.get('items') or [])[:20],
                    'error': '',
                }
            except Exception as exc:
                return {'source_type': 'hpp', 'key': pid, 'name': pname, 'plugin_id': pid, 'items': [], 'error': str(exc)[:120]}

    async def _search_capy(svc: dict, prov: dict):
        async with sem:
            key = f'{svc["id"]}:{prov["id"]}'
            try:
                _, use_p, _ = hpp_host.effective_proxy_decision(proxy_cfg, key, provider_id=prov['id'])
                res = await asyncio.wait_for(
                    dramas.list_items(
                        svc['base'], prov['id'], keyword=query, page=1,
                        token=svc.get('token') or '', use_proxy=use_p, plugin_key=key,
                    ),
                    timeout=10.0,
                )
                return {
                    'source_type': 'capy',
                    'key': key,
                    'name': f'{svc["name"]} · {prov.get("name") or prov["title"]}',
                    'drama_src': svc['id'],
                    'drama_provider': prov['id'],
                    'items': (res.get('items') or [])[:20],
                    'error': '',
                }
            except Exception as exc:
                return {
                    'source_type': 'capy', 'key': key,
                    'name': f'{svc["name"]} · {prov.get("name") or prov["title"]}',
                    'drama_src': svc['id'], 'drama_provider': prov['id'],
                    'items': [], 'error': str(exc)[:120],
                }

    for pid, pinfo in (hpp_cfg.get('plugins') or {}).items():
        if not pinfo.get('enabled', True):
            continue
        if 'search' not in (pinfo.get('caps') or []):
            continue
        if source and source != pid:
            continue
        tasks.append(_search_hpp(pid, pinfo.get('name') or pid))

    svc_by_id = {s['id']: s for s in capy_cfg['services']}
    for svc_out in capy_cat.get('services') or []:
        svc_raw = svc_by_id.get(svc_out['id'])
        if not svc_raw or not svc_out.get('online'):
            continue
        for prov in svc_out.get('providers') or []:
            if not prov.get('usable') or not prov.get('enabled'):
                continue
            if source and source != prov['key']:
                continue
            tasks.append(_search_capy(svc_raw, prov))

    groups = await asyncio.gather(*tasks) if tasks else []
    non_empty = [g for g in groups if g.get('items')]
    return {'groups': non_empty}


@router.get('/api/watch/stream')
async def watch_stream_proxy(request: Request, t: str = '', user=Depends(current_user)):
    with connect() as c:
        try:
            kind, headers, status, body_bytes, relay_pair = await hpp_host.serve_stream(
                c, t, request.headers.get('range', ''))
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    if kind == 'hls':
        return Response(body_bytes or b'', media_type='application/vnd.apple.mpegurl', headers=headers)
    upstream, client = relay_pair
    media_type = headers.pop('content-type', None) or 'video/mp4'

    async def relay():
        try:
            async for chunk in upstream.aiter_bytes(64 * 1024):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    return StreamingResponse(relay(), status_code=status, media_type=media_type, headers=headers)


@router.get('/api/watch/part')
async def watch_part_proxy(request: Request, t: str = '', user=Depends(current_user)):
    with connect() as c:
        try:
            kind, headers, status, body_bytes, relay_pair = await hpp_host.serve_part(
                c, t, request.headers.get('range', ''))
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    if kind == 'hls':
        return Response(body_bytes or b'', media_type='application/vnd.apple.mpegurl', headers=headers)
    if kind == 'bytes':
        media_type = headers.pop('Content-Type', None) or 'application/octet-stream'
        return Response(body_bytes or b'', media_type=media_type, headers=headers)
    upstream, client = relay_pair
    media_type = headers.pop('content-type', None) or 'application/octet-stream'

    async def relay():
        try:
            async for chunk in upstream.aiter_bytes(64 * 1024):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    return StreamingResponse(relay(), status_code=status, media_type=media_type, headers=headers)
