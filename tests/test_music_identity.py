import asyncio

import httpx
import pytest

from app import music_online


def test_music_cross_source_rejects_unrelated_same_title_and_wrong_version(monkeypatch):
    monkeypatch.setattr(music_online, 'UNBLOCK_SOURCES', ('kuwo',))
    requested = []
    rows = [
        {'id': '1', 'name': '另一首歌', 'artist': ['Xiao Shen Yang', '沈春阳']},
        {'id': '2', 'name': '你懂得', 'artist': ['其他歌手']},
        {'id': '3', 'name': '你懂得 (Live)', 'artist': ['Xiao Shen Yang', '沈春阳']},
        {'id': '4', 'name': '你懂得', 'artist': ['沈春阳']},
        {'id': '5', 'name': '你懂得'},
    ]

    def handler(req):
        if req.url.params['types'] == 'search':
            return httpx.Response(200, json=rows)
        requested.append(req.url.params['id'])
        return httpx.Response(200, json={'url': 'https://sycdn.kuwo.cn/verified.mp3'})

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            return await music_online._resolve_unblock_candidates(client, '你懂得', 'Xiao Shen Yang & 沈春阳')

    assert asyncio.run(run()) == []
    assert requested == []
    rows.append({'id': '6', 'name': '你懂得', 'artist': ['沈春阳', 'XIAO SHEN YANG']})
    assert asyncio.run(run()) == ['https://sycdn.kuwo.cn/verified.mp3']
    assert requested == ['6']


def test_music_legacy_lookup_requires_version_and_artist():
    async def run():
        def handler(req):
            return httpx.Response(200, json={'result': {'songs': [
                {'id': 1, 'name': '你懂得', 'ar': [{'name': '其他人'}]},
                {'id': 2, 'name': '你懂得 (现场版)', 'ar': [{'name': '小沈阳'}]},
                {'id': 3, 'name': '你懂得', 'ar': [{'name': '沈春阳'}, {'name': '小沈阳'}]},
            ]}})
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            lookup = music_online._find_netease_song_id_via_api
            assert await lookup(client, 'https://test.local', '你懂得', '小沈阳 / 沈春阳') == '3'
            assert await lookup(client, 'https://test.local', '你懂得', '小沈阳') == ''
            assert await lookup(client, 'https://test.local', '你懂得', '') == ''
    asyncio.run(run())


@pytest.mark.parametrize('actual', [
    (177, '另一首歌', '小沈阳 / 沈春阳'),
    (177, '你懂得', '其他人'),
    (30, '你懂得', '小沈阳 / 沈春阳'),
])
def test_contradictory_audio_metadata_rejected(actual):
    with pytest.raises(RuntimeError, match='不符'):
        music_online._check_music_identity('你懂得', '小沈阳 / 沈春阳', 177, actual)


def test_matching_audio_and_id_bound_url(monkeypatch):
    music_online._check_music_identity('你懂得', '小沈阳 / 沈春阳', 177, (179, '你懂得', '沈春阳 & 小沈阳'))
    monkeypatch.setattr(music_online, 'get_api_base', lambda: 'https://test.local')

    def handler(req):
        if req.url.path == '/song/url/v1':
            return httpx.Response(200, json={'data': [
                {'id': 1, 'url': 'https://music.163.com/wrong.mp3'},
                {'id': 2, 'url': 'https://music.163.com/right.mp3'},
            ]})
        return httpx.Response(404)

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            return await music_online.resolve_audio_candidates(
                client, provider='netease', song_id='2',
                fallback_url='https://music.163.com/song/media/outer/url?id=1.mp3')
    urls = asyncio.run(run())
    assert urls[0] == 'https://music.163.com/right.mp3'
    assert not any('wrong' in url or 'id=1.' in url for url in urls)
