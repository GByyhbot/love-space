"""Offline Capy playback through the authenticated application routes."""
import re

import httpx
import pytest

from app import dramas, widgets, watch_shared


@pytest.fixture
def capy(monkeypatch):
    base = 'http://192.168.1.55:8788'
    svc = {'id': 'capy', 'base': base, 'token': 'secret-ticket'}
    monkeypatch.setattr(dramas, 'load_config', lambda c: {'services': [svc], 'enabled_customized': False})
    monkeypatch.setattr(watch_shared, 'effective_proxy_decision', lambda *a, **kw: (None, False, 'direct'))
    for name in ('_core', '_stream_probe', '_list_cache', '_providers'):
        monkeypatch.setattr(dramas, name, {})
    requests = []
    routes = {}

    def handle(req):
        requests.append(req)
        if req.url.host != '192.168.1.55':
            assert 'authorization' not in req.headers
            assert 'secret-ticket' not in str(req.url)
        path = req.url.path
        if path.endswith('/items/id'):
            return httpx.Response(200, json={'id': 'id', 'title': 'demo', 'episodes': [routes['episode']]})
        if path.endswith('/browse'):
            return httpx.Response(200, json={'items': [{'id': 'id', 'title': 'demo', 'poster': '/pic'}]})
        if path.endswith('/providers'):
            return httpx.Response(200, json={'providers': [{'id': 'demo', 'title': 'Demo', 'capabilities': ['browse', 'detail', 'playback']}]})
        return routes[path](req)

    monkeypatch.setattr(dramas, '_transport', httpx.MockTransport(handle))
    return routes, requests


ROOT = '/api/dramas/capy/demo/id'


def test_variant_range_resolve_and_diagnostic(capy, client_a):
    routes, requests = capy
    binary = bytes(range(256)) * 60
    routes['episode'] = {'mediaUrl': 'https://cdn.example/landing', 'resolveUrl': '/resolve'}
    routes['/resolve'] = lambda r: httpx.Response(200, json={'data': {'videoUrl': '/jump'}})
    routes['/jump'] = lambda r: httpx.Response(302, headers={'Location': 'https://cdn.example/master'})
    routes['/master'] = lambda r: httpx.Response(416) if 'range' in r.headers else httpx.Response(
        200, text='#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=123\nsub/variant\n')
    routes['/sub/variant'] = lambda r: httpx.Response(
        200, text='#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key"\nseg.ts\n')
    routes['/sub/seg.ts'] = lambda r: httpx.Response(200, content=binary)
    routes['/sub/key'] = lambda r: httpx.Response(200, content=b'1234567890123456')
    routes['/pic'] = lambda r: httpx.Response(200, content=b'picture', headers={'Content-Type': 'image/jpeg'})
    assert client_a.get(ROOT + '/playback/1').json() == {'format': 'hls'}
    master = client_a.get(ROOT + '/stream/1').text
    child = client_a.get(master.splitlines()[-1])
    assert 'mpegurl' in child.headers['content-type']
    assert client_a.get(re.search(r'URI="([^"]+)"', child.text)[1]).content == b'1234567890123456'
    assert client_a.get(child.text.splitlines()[-1]).content == binary
    assert sum(r.url.path == '/resolve' for r in requests) == 1
    row = client_a.get('/api/dramas/capy/demo?category=test').json()['items'][0]
    assert client_a.get(row['poster']).content == b'picture'
    report = client_a.get('/api/drama-check/capy/demo')
    assert '首片有数据' in report.text
    assert not any(v in report.text for v in ['secret-ticket', 'cdn.example', 'http://'])


def test_fallback_progressive_and_range(capy, client_a):
    routes, requests = capy
    routes['episode'] = {'url': 'https://cdn.example/page', 'playSources': [
        {'videoUrl': 'https://cdn.example/film'}]}
    routes['/page'] = lambda r: httpx.Response(200, text='<html>not media</html>')
    routes['/film'] = lambda r: httpx.Response(206, content=b'0123', headers={
        'Content-Type': 'video/mp4', 'Content-Range': 'bytes 4-7/20'})
    assert client_a.get(ROOT + '/playback/1').json()['format'] == 'progressive'
    res = client_a.get(ROOT + '/stream/1', headers={'Range': 'bytes=4-7'})
    assert res.status_code == 206 and res.content == b'0123'
    assert res.headers['content-range'] == 'bytes 4-7/20'
    assert requests[-1].headers['range'] == 'bytes=4-7'


def test_stale_stream_refreshed_once(capy, client_a):
    routes, requests = capy
    routes['episode'] = {'streamUrl': 'https://cdn.example/old'}
    routes['/old'] = lambda r: httpx.Response(200, content=b'video') if 'range' in r.headers else httpx.Response(403)
    routes['/new'] = lambda r: httpx.Response(200, content=b'new')
    assert client_a.get(ROOT + '/playback/1').json()['format'] == 'progressive'
    routes['episode'] = {'streamUrl': 'https://cdn.example/new'}
    assert client_a.get(ROOT + '/stream/1').content == b'new'
    assert sum(r.url.path.endswith('/items/id') for r in requests) == 2


def test_cover_fallback_and_header_filter():
    raw = {'title': 'x', 'id': 'id', 'cover': {'url': 'https://img.example/pic',
           'headers': {'Referer': 'https://site.example/', 'Cookie': 'private', 'Authorization': 'private'}}}
    row = widgets.item(raw)
    dramas._poster(row, widgets.poster_ref(raw), 'https://capy.example', 'capy:demo', True)
    assert row['cover_fallback'] == 'https://img.example/pic'
    assert row['cover_headers']['Referer'] == 'https://site.example/'
    assert 'private' not in str(row)


def test_routing_recomputed_on_redirect(capy, client_a, monkeypatch):
    routes, _ = capy
    decisions = []
    create = dramas._client

    def capture(proxy_url=None, **kwargs):
        decisions.append(proxy_url)
        return create(proxy_url=proxy_url, **kwargs)

    monkeypatch.setattr(dramas, '_client', capture)
    monkeypatch.setattr(watch_shared, 'effective_proxy_decision', lambda *a, **kw: ('http://proxy.example', True, 'proxy'))
    routes['episode'] = {'streamUrl': '/jump'}
    routes['/jump'] = lambda r: httpx.Response(302, headers={'Location': 'https://cdn.example/file'})
    routes['/file'] = lambda r: httpx.Response(200, content=b'video')
    assert client_a.get(ROOT + '/stream/1').content == b'video'
    assert decisions[-4:] == [None, 'http://proxy.example', None, 'http://proxy.example']


def test_refresh_and_invalid_media_bounded(capy, client_a):
    routes, requests = capy
    routes['episode'] = {'streamUrl': '/missing'}
    routes['/missing'] = lambda r: httpx.Response(403)
    assert client_a.get(ROOT + '/playback/1').status_code == 502
    assert sum(r.url.path.endswith('/items/id') for r in requests) == 2
    assert sum(r.url.path == '/missing' for r in requests) == 4
    routes['episode'] = {'streamUrl': '/new'}
    routes['/new'] = lambda r: httpx.Response(200, content=b'video')
    assert client_a.get(ROOT + '/playback/1?fresh=true').json()['format'] == 'progressive'
    assert client_a.get('/api/drama-part?t=invalid').status_code == 403


def test_range_refusal_retries_only_at_start(capy, client_a):
    routes, requests = capy
    routes['episode'] = {'streamUrl': '/file'}
    routes['/file'] = lambda r: httpx.Response(416, headers={'content-range': 'bytes */4'}) if (
        'range' in r.headers) else httpx.Response(200, content=b'film', headers={'content-type': 'video/mp4'})
    assert client_a.get(ROOT + '/stream/1', headers={'Range': 'bytes=0-'}).content == b'film'
    assert client_a.get(ROOT + '/stream/1', headers={'Range': 'bytes=8-'}).status_code == 416
    assert requests[-1].headers['range'] == 'bytes=8-'
