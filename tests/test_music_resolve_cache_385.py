"""回归测试（3.8.5）：音乐多源解析早停、短时 TTL 缓存、配置变更失效与失败不缓存。"""
import asyncio

import httpx

from app import music_online


def _reset():
    music_online.clear_resolve_cache()


def test_unblock_early_stops_on_first_valid_source(monkeypatch):
    _reset()
    seen_sources = []

    def handler(req: httpx.Request) -> httpx.Response:
        src = req.url.params.get('source', '')
        types = req.url.params.get('types', '')
        if types == 'search':
            seen_sources.append(src)
            return httpx.Response(200, json=[
                {'id': f'{src}-1', 'name': '晴天', 'artist': ['周杰伦']},
            ])
        if types == 'url':
            return httpx.Response(200, json={'url': f'https://cdn.kuwo.cn/{src}.mp3'})
        return httpx.Response(404)

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            first = await music_online._resolve_unblock_candidates(client, '晴天', '周杰伦')
            second = await music_online._resolve_unblock_candidates(client, '晴天', '周杰伦')
            return first, second

    first, second = asyncio.run(run())
    assert first == ['https://cdn.kuwo.cn/kuwo.mp3']
    assert second == first
    # 首源 kuwo 命中后立即早停；第二次调用命中缓存，零新增请求
    assert seen_sources == ['kuwo']


def test_resolve_cache_hit_config_invalidation_and_ttl_expiry(client_a, monkeypatch):
    _reset()
    monkeypatch.setattr(music_online, 'get_api_base', lambda: '')
    monkeypatch.setattr(music_online, 'get_netease_cookie', lambda: '')
    clock = [1000.0]
    monkeypatch.setattr(music_online.time, 'monotonic', lambda: clock[0])
    calls = []

    def handler(req: httpx.Request) -> httpx.Response:
        calls.append(str(req.url))
        return httpx.Response(200, json={'url': 'https://m7.music.126.net/full.mp3'})

    async def resolve_once():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            return await music_online.resolve_audio_candidates(
                client, provider='netease', song_id='186016', title='晴天', artist='周杰伦',
                include_unblock=True,
            )

    # 首次解析（主源命中完整音频 → 不触发解灰）
    r1 = asyncio.run(resolve_once())
    assert r1[0] == 'https://m7.music.126.net/full.mp3'
    assert len(calls) == 1

    # TTL 内二次解析：零外网请求
    clock[0] += 120.0
    r2 = asyncio.run(resolve_once())
    assert r2 == r1
    assert len(calls) == 1

    # TTL 过期（+301s > 300s）：重新请求
    clock[0] += music_online.RESOLVE_CACHE_TTL_SEC + 1.0
    r3 = asyncio.run(resolve_once())
    assert r3 == r1
    assert len(calls) == 2

    # 源配置变更：立即失效缓存，哪怕仍在 TTL 内也要重解析
    music_online.save_config(quality='exhigh')
    r4 = asyncio.run(resolve_once())
    assert r4 == r1
    assert len(calls) == 3
    music_online.save_config(quality='standard')


def test_resolve_all_sources_failed_does_not_cache(monkeypatch):
    _reset()
    monkeypatch.setattr(music_online, 'get_api_base', lambda: '')
    monkeypatch.setattr(music_online, 'get_netease_cookie', lambda: '')
    calls = []

    def handler(req: httpx.Request) -> httpx.Response:
        calls.append(str(req.url))
        return httpx.Response(503)

    async def resolve_once():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            return await music_online.resolve_audio_candidates(
                client, provider='netease', song_id='40404', title='不存在的歌', artist='某歌手',
                include_unblock=True,
            )

    r1 = asyncio.run(resolve_once())
    count_after_first = len(calls)
    assert count_after_first > 0
    # 降级语义保留：仍返回官方外链兜底
    assert r1 == ['https://music.163.com/song/media/outer/url?id=40404.mp3']

    # 全源失败不写缓存：第二次仍会重新尝试
    asyncio.run(resolve_once())
    assert len(calls) > count_after_first
