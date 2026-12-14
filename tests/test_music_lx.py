import asyncio
from unittest.mock import AsyncMock

import httpx
import pytest

from app import music_online as music, music_lx


@pytest.fixture(autouse=True)
def isolate(monkeypatch):
    monkeypatch.delenv('MUSIC_GO_API_BASE', raising=False)
    monkeypatch.setattr(music, '_SEARCH_CACHE', {})
    monkeypatch.setattr(music, '_annotate_library_status', lambda rows: rows)
    monkeypatch.setattr(music, 'get_api_base', lambda: 'http://netease-api:3000')


def test_switch_sources_and_aggregate_without_crossing_platforms(monkeypatch):
    calls = []
    async def get(client, url, params, **headers):
        calls.append(url)
        if 'kugou' in url:
            return {'data': {'info': [{'songname': '你懂得', 'hash': 'A'*32,
                                       'singername': '小沈阳', 'duration': '177'}]}}
        return {'abslist': [{'SONGNAME': '你懂得', 'MUSICRID': 'MUSIC_77', 'DURATION': '177'}]}
    monkeypatch.setattr(music_lx, '_get', get)
    for source in ('kugou', 'kuwo', 'lx', 'kuwo'):
        data = asyncio.run(music.search_online_music('你懂得', source=source))
        assert data['provider'] == source
        expected = {'kugou': 'a'*32, 'kuwo': '77'}
        assert [row['provider'] for row in data['items']] == (list(expected) if source == 'lx' else [source])
        for item in data['items']:
            assert item['id'] == expected[item['provider']] and item['dur'] == 177
    assert len(calls) == 4


@pytest.mark.parametrize('source', ['gdstudio', 'netease', 'meting', 'itunes'])
def test_manual_source_never_silently_falls_back(monkeypatch, source):
    mocks = {}
    for name in ['self_hosted', 'netease_direct', 'gdstudio', 'itunes']:
        mocks[name] = AsyncMock(return_value=[])
        monkeypatch.setattr(music, '_search_' + name, mocks[name])
    data = asyncio.run(music.search_online_music('晚安', source=source))
    assert data == {'provider': source, 'items': []}
    assert {k for k, v in mocks.items() if v.called} == {
        'gdstudio': {'gdstudio'}, 'netease': {'netease_direct', 'self_hosted'},
        'meting': {'self_hosted'}, 'itunes': {'itunes'}}[source]


def test_lx_exact_id_and_host_only(monkeypatch):
    async def check():
        def respond(req):
            if req.url.host == 'm.kugou.com':
                assert req.url.params['hash'] == 'a'*32
                return httpx.Response(200, json={'url': 'https://x.kugou.com/a.mp3', 'hash': 'b'*32})
            assert req.url.params['rid'] == '77'
            return httpx.Response(200, json={'url': 'https://cdn.kuwo.cn/b.mp3'})
        async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as client:
            assert await music.resolve_audio_candidates(client, provider='kuwo', song_id='77') == [
                'https://cdn.kuwo.cn/b.mp3']
            assert not await music.resolve_audio_candidates(
                client, provider='kugou', song_id='a'*32, title='晚安', include_unblock=True,
                fallback_url='https://music.163.com/other.mp3')
            monkeypatch.setattr(music_lx, '_get', AsyncMock(return_value={'url': 'https://cdn.kuwo.cn.example.com/foo'}))
            assert not await music.resolve_audio_candidates(client, provider='kuwo', song_id='77')
    asyncio.run(check())


def test_optional_gateway_search_audio_and_lyrics(monkeypatch):
    monkeypatch.setenv('MUSIC_GO_API_BASE', 'http://go-music:8080')
    def respond(req):
        assert req.url.host == 'go-music' and not req.headers.get('Cookie')
        if req.url.path.endswith('/search'):
            assert req.url.params['sources'] == 'kugou'
            data = {'songs': [{'source': 'kuwo', 'id': '55', 'name': '其他'},
                              {'source': 'kugou', 'id': '123', 'name': '你懂得'}]}
        else:
            assert req.url.params['id'] == '123' and req.url.params['source'] == 'kugou'
            data = {'url': 'https://a.kugou.com/a.mp3', 'lyric': '[00:01]测试'}
        return httpx.Response(200, json={'code': 200, 'data': data})
    async def check():
        async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as client:
            rows = await music_lx.search(client, 'kugou', '你懂得', 20, music.music_url)
            assert [it['id'] for it in rows] == ['go:123']
            assert await music_lx.resolve(client, 'kugou', 'go:123', 'standard') == 'https://a.kugou.com/a.mp3'
            assert await music_lx.lyrics(client, 'kugou', 'go:123') == '[00:01]测试'
    asyncio.run(check())


def test_legacy_kuwo_search_quoting():
    raw = r"""{'abslist':[{'SONGNAME':'Let\'s "Go"', 'ARTIST':"A'B"}]}"""
    row = music_lx._legacy_search(raw)['abslist'][0]
    assert row['SONGNAME'] == 'Let\'s "Go"' and row['ARTIST'] == "A'B"


def test_unavailable_platform_never_imports_by_name(monkeypatch):
    monkeypatch.setattr(music, 'find_existing_library_song', lambda *a, **kw: None)
    monkeypatch.setattr(music, 'resolve_audio_candidates', AsyncMock(return_value=[]))
    fallback = AsyncMock(return_value=[])
    monkeypatch.setattr(music, '_resolve_unblock_candidates', fallback)
    with pytest.raises(RuntimeError, match='平台权限'):
        asyncio.run(music.import_song_to_library(
            owner_id='test', title='你懂得', artist='小沈阳', provider='kuwo', song_id='77',
        ))
    fallback.assert_not_awaited()
