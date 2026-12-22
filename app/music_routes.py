"""在线音乐配置、搜索、曲库导入与流式播放。"""
import logging
import re
from urllib.parse import urlparse

import httpx
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from . import lx_runtime, music_login, music_lx, music_online, music_repair, net_guard
from .security import current_user, rate_limit

log = logging.getLogger('love.space')

router = APIRouter()


class MusicImportInput(BaseModel):
    title: str = Field(min_length=1, max_length=120)
    artist: str = Field(default='', max_length=200)
    album: str = Field(default='', max_length=200)
    provider: str = Field(default='netease', max_length=32)
    song_id: str = Field(default='', max_length=64)
    src: str = Field(default='', max_length=700)
    art: str = Field(default='', max_length=700)
    dur: int = Field(default=0, ge=0, le=3600)
    add_to_playlist: bool = True


class MusicConfigInput(BaseModel):
    lx_script: str | None = Field(default=None, max_length=32)
    provider: str | None = Field(default=None, max_length=32)
    api_base: str | None = Field(default=None, max_length=300)
    netease_cookie: str | None = Field(default=None, max_length=4000)
    clear_cookie: bool = False
    quality: str | None = Field(default=None, max_length=32)
    auto_download: bool | None = None


@router.get('/api/music/config')
def music_config(user=Depends(current_user)):
    return {**music_online.get_public_config(), 'login_methods': music_login.methods(),
            'lx_scripts': {k: v['name'] for k, v in lx_runtime.SCRIPTS.items()}}


@router.put('/api/music/config')
def update_music_config(body: MusicConfigInput, user=Depends(current_user)):
    if body.lx_script and body.lx_script not in lx_runtime.SCRIPTS:
        raise HTTPException(422, '未知的洛雪音源脚本')
    if body.provider is not None and body.provider.strip().lower() not in music_online.VALID_PROVIDERS:
        raise HTTPException(422, '不支持的在线音乐来源')
    if body.quality is not None and body.quality.strip().lower() not in music_online.VALID_QUALITIES:
        raise HTTPException(422, '不支持的音质档位')
    if body.api_base is not None and body.api_base.strip():
        parts = urlparse(body.api_base.strip())
        if parts.scheme not in ('http', 'https') or not parts.hostname or parts.username or parts.password:
            raise HTTPException(422, '自建音乐 API 地址格式不正确（需 http:// 或 https:// 开头）')
    try:
        return music_online.save_config(
            lx_script=body.lx_script,
            provider=body.provider,
            api_base=body.api_base,
            netease_cookie=body.netease_cookie,
            clear_cookie=body.clear_cookie,
            quality=body.quality,
            auto_download=body.auto_download,
        )
    except ValueError as exc:
        raise HTTPException(422, str(exc))


@router.post('/api/music/test')
async def test_music_config(user=Depends(current_user)):
    res = await music_online.search_online_music(q='晴天', limit=1)
    items = res.get('items') or []
    if items:
        first = items[0]
        return {
            'ok': True,
            'provider': res.get('provider') or music_online.get_provider(),
            'sample_title': f"{first.get('title', '')} - {first.get('artist', '')}".strip(' -'),
        }
    return {
        'ok': False,
        'provider': res.get('provider') or music_online.get_provider(),
        'error': res.get('error') or '未搜索到结果，请检查网络或接口配置',
    }


@router.get('/api/music/search')
async def music_search(q: str = '', limit: int = 20, source: str = '', user=Depends(current_user)):
    """在线搜歌：优先网易云音乐 / 自建开源音乐 API，失败自动降级兜底。"""
    return await music_online.search_online_music(q=q, limit=limit, source=source)


@router.get('/api/music/lyrics')
async def music_lyrics(id: str = '', provider: str = 'netease', title: str = '', artist: str = '',
                       user=Depends(current_user)):
    try:
        return await music_online.fetch_lyrics(provider, id, title=title, artist=artist)
    except RuntimeError as exc:
        raise HTTPException(502, str(exc)) from exc


@router.get('/api/music/check')
async def music_check(provider: str = 'netease', id: str = '', u: str = '', user=Depends(current_user)):
    """探测指定在线曲目当前是否可下载到音乐库。"""
    return await music_online.check_song_downloadable(
        provider=provider, song_id=id, fallback_url=u,
    )


@router.get('/api/music/library/{rid}')
def music_file_info(rid: str, user=Depends(current_user)):
    return music_repair.info(rid, user)


@router.post('/api/music/audition')
async def music_audition(body: MusicImportInput, request: Request, user=Depends(current_user)):
    rate_limit(request, 'music-audition', 20, 300)
    try:
        return await music_online.import_song_to_library(
            owner_id=user['id'], **body.model_dump(exclude={'add_to_playlist'}),
            add_to_playlist=False, audition=True)
    except RuntimeError as exc:
        log.warning('music audition failed (provider=%s title=%s): %s', body.provider, body.title, exc)
        # 用 422 返回业务原因，避免反向代理拦截 502 并替换掉 JSON detail 导致客户端只看到通用报错。
        raise HTTPException(422, str(exc))


@router.post('/api/music/library/{rid}/replace')
def replace_music(rid: str, body: music_repair.Replacement, user=Depends(current_user)):
    return music_repair.replace(rid, body, user)


@router.post('/api/music/import')
async def music_import(body: MusicImportInput, user=Depends(current_user)):
    """选中在线音乐后立即下载到媒体库（zone='music'）并去重加入音乐库。"""
    try:
        return await music_online.import_song_to_library(
            owner_id=user['id'],
            title=body.title,
            artist=body.artist,
            album=body.album,
            provider=body.provider,
            song_id=body.song_id,
            src=body.src,
            art=body.art,
            dur=body.dur,
            add_to_playlist=body.add_to_playlist,
        )
    except RuntimeError as exc:
        log.warning('music import failed (provider=%s title=%s): %s', body.provider, body.title, exc)
        raise HTTPException(502, str(exc))


@router.get('/api/music/stream')
async def music_stream(request: Request, u: str = '', provider: str = '', id: str = '', title: str = '', artist: str = '',
                       user=Depends(current_user)):
    """音频/封面同源转发：按优先级解析、支持 Range/206、仅在主源不可用时才触发多源解灰。"""
    url = music_online.music_url(u)
    sid = (id or '').strip()[:64]
    prov = (provider or '').strip().lower()[:32]
    # 若 u 是网易云外链，提取 song_id 以便外链受限时自动走开源/自建 API 解析
    if not sid and url and 'music.163.com/song/media/outer/url' in url:
        m = re.search(r'[?&]id=(\d+)', url)
        if m:
            sid = m.group(1)
            prov = prov or 'netease'
    if not url and not sid and not title.strip():
        raise HTTPException(400, '音频地址不正确')

    def _validate_music_redirect(target_url: str) -> None:
        if not music_online.music_url(target_url, max_len=2048, allow_http_cdn=True):
            raise ValueError('redirect host not allowed')

    range_header = (request.headers.get('range') or '').strip()
    client = httpx.AsyncClient(
        timeout=httpx.Timeout(20.0, connect=8.0),
        trust_env=False,
        follow_redirects=True,
        transport=music_online.music_transport(),
        event_hooks={'response': [net_guard.make_redirect_guard(_validate_music_redirect)]},
    )
    # 封面图片等静态 URL 仅放行真正光栅图片魔数，防止绕过音频校验透传 HTML/JSON
    is_image = bool(url and any(ext in url.lower() for ext in ('.jpg', '.jpeg', '.png', '.webp', 'param=')))
    verified_image_mime = ''
    trial_backup_url = ''

    def _stream_headers(cand: str) -> dict[str, str]:
        if '163.com' in cand or '126.net' in cand:
            hdrs = dict(music_online._NETEASE_HEADERS)
        else:
            hdrs = {'User-Agent': music_online._NETEASE_HEADERS['User-Agent']}
            if 'bilivideo.com' in cand:
                hdrs['Referer'] = 'https://www.bilibili.com/'
            elif 'qqmusic.qq.com' in cand or 'tc.qq.com' in cand:
                hdrs['Referer'] = 'https://y.qq.com/'
            elif 'kugou.com' in cand or 'kugou.net' in cand:
                hdrs['Referer'] = 'https://www.kugou.com/'
            elif 'kuwo.cn' in cand:
                hdrs['Referer'] = 'https://www.kuwo.cn/'
        if not is_image and range_header:
            hdrs['Range'] = range_header
        return hdrs

    async def _open_candidate(cand: str, *, skip_short: bool) -> tuple | None:
        nonlocal trial_backup_url, verified_image_mime
        try:
            if not music_online.music_url(cand, max_len=2048, allow_http_cdn=True):
                return None
            req = client.build_request('GET', cand, headers=_stream_headers(cand))
            resp = await client.send(req, stream=True)
            if resp.status_code >= 400:
                await resp.aclose()
                return None
            ct = (resp.headers.get('content-type') or '').lower()
            if not is_image and ('text/html' in ct or 'application/json' in ct):
                await resp.aclose()
                return None
            if not is_image and skip_short and resp.status_code == 200:
                try:
                    cl = int(resp.headers.get('content-length') or 0)
                except (TypeError, ValueError):
                    cl = 0
                if 0 < cl < music_online.TRIAL_MAX_BYTES:
                    await resp.aclose()
                    if not trial_backup_url:
                        trial_backup_url = cand
                    return None
            ait = resp.aiter_bytes(64 * 1024)
            try:
                chunk0 = await ait.__anext__()
            except StopAsyncIteration:
                await resp.aclose()
                return None
            if is_image:
                img_mime = net_guard.detect_raster_image_mime(chunk0[:32])
                if not img_mime:
                    await resp.aclose()
                    return None
                verified_image_mime = img_mime
            elif resp.status_code == 200 and not music_online.sniff_audio_format(chunk0[:32], ct):
                await resp.aclose()
                return None
            return (resp, ait, chunk0)
        except Exception as exc:
            log.debug('music stream candidate failed (%s): %s', cand, exc)
            return None

    upstream = None
    first_chunk = b''
    try:
        if is_image or (not sid and not title.strip()):
            candidates = [url] if url else []
        else:
            candidates = await music_online.resolve_audio_candidates(
                client, provider=prov, song_id=sid, fallback_url=url,
                title=title, artist=artist, include_unblock=False,
            )

        for idx, cand in enumerate(candidates):
            res = await _open_candidate(cand, skip_short=(idx < len(candidates) - 1 or bool(title.strip())))
            if res is not None:
                resp, ait, first_chunk = res
                upstream = (resp, ait)
                break

        # 仅当主源全部失败或仅有 30 秒试听时，才按需触发多源解灰
        if (upstream is None and not is_image and title.strip()
                and prov not in music_lx.PLATFORMS and not prov.startswith('lx:')):
            unblock_urls = await music_online._resolve_unblock_candidates(client, title, artist)
            for idx, cand in enumerate(unblock_urls):
                res = await _open_candidate(cand, skip_short=(idx < len(unblock_urls) - 1))
                if res is not None:
                    resp, ait, first_chunk = res
                    upstream = (resp, ait)
                    break

        if upstream is None and trial_backup_url:
            res = await _open_candidate(trial_backup_url, skip_short=False)
            if res is not None:
                resp, ait, first_chunk = res
                upstream = (resp, ait)
    except BaseException:
        await client.aclose()
        raise

    if upstream is None:
        await client.aclose()
        raise HTTPException(502, '试听线路暂时打不开')

    resp, ait = upstream
    headers = {'Cache-Control': 'private, max-age=3600' if not is_image else 'private, max-age=86400'}
    for hdr in ('content-length', 'content-range', 'accept-ranges'):
        val = resp.headers.get(hdr)
        if val:
            headers[hdr.title()] = val

    async def relay():
        try:
            if first_chunk:
                yield first_chunk
            async for chunk in ait:
                yield chunk
        finally:
            await resp.aclose()
            await client.aclose()

    mime = (resp.headers.get('content-type') or '').lower()
    if is_image:
        mime = verified_image_mime or 'image/jpeg'
    else:
        fmt = music_online.sniff_audio_format(first_chunk[:32], mime)
        if fmt:
            mime = fmt[0]
        elif 'm4p' in mime or 'm4a' in mime or mime.startswith('audio/x-'):
            mime = 'audio/mp4'
    return StreamingResponse(
        relay(),
        status_code=resp.status_code if resp.status_code in (200, 206) else 200,
        media_type=mime or ('image/jpeg' if is_image else 'audio/mpeg'),
        headers=headers)
