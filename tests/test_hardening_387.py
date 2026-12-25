"""Regression tests for 3.8.7 hardening sweep."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def test_web_composer_preview_escapes_media_id():
    app_js = (ROOT / 'static' / 'app.js').read_text(encoding='utf-8')
    assert '/media/${m.id}?preview=true' not in app_js
    assert 'function previews()' in app_js
    m = re.search(r'function previews\(\)\{.*?\n', app_js)
    assert m, 'previews() not found in static/app.js'
    assert 'encodeURIComponent(m.id)' in m.group(0)


def test_web_upload_file_has_size_guard_and_timeout():
    app_js = (ROOT / 'static' / 'app.js').read_text(encoding='utf-8')
    assert '250 * 1024 * 1024' in app_js
    m = re.search(r'function uploadFile\(file.*?\n', app_js)
    assert m, 'uploadFile() not found in static/app.js'
    fn = m.group(0)
    assert 'file.size>MAX_UPLOAD_BYTES' in fn
    assert '单个文件不能超过 250 MB' in fn
    assert 'xhr.timeout=180000' in fn
    assert 'xhr.ontimeout=' in fn


def test_watch_shared_public_api_and_aliases():
    import ast
    from app import watch_shared

    assert watch_shared.same_origin('https://a.example/x', 'https://a.example/y')
    assert not watch_shared.same_origin('https://a.example/x', 'https://b.example/x')
    tok = watch_shared.sign_token(b'test-387', {'k': 'v'}, 60)
    assert watch_shared.verify_token(b'test-387', tok)['k'] == 'v'
    assert watch_shared._same_origin is watch_shared.same_origin
    assert watch_shared._sign_token is watch_shared.sign_token
    assert watch_shared._verify_token is watch_shared.verify_token

    for rel in ('app/dramas.py', 'app/main.py'):
        src = (ROOT / rel).read_text(encoding='utf-8')
        assert 'watch_shared._same_origin' not in src, f'{rel} still calls watch_shared._same_origin'
        assert 'watch_shared._sign_token' not in src, f'{rel} still calls watch_shared._sign_token'
        assert 'watch_shared._verify_token' not in src, f'{rel} still calls watch_shared._verify_token'

    main_src = (ROOT / 'app' / 'main.py').read_text(encoding='utf-8')
    tree = ast.parse(main_src)
    for node in tree.body:
        if isinstance(node, ast.ImportFrom):
            assert not any(alias.name == 'hpp_host' for alias in node.names), \
                'hpp_host must not be imported at top level in app/main.py'
        elif isinstance(node, ast.Import):
            assert not any(alias.name in ('hpp_host', 'app.hpp_host') for alias in node.names), \
                'hpp_host must not be imported at top level in app/main.py'


def _fake_sse_request(client):
    from starlette.requests import Request

    token = client.cookies.get('love_session', '')

    async def receive():
        return {'type': 'http.request', 'body': b'', 'more_body': False}

    scope = {
        'type': 'http',
        'method': 'GET',
        'path': '/api/events',
        'headers': [(b'cookie', f'love_session={token}'.encode())],
    }
    return Request(scope, receive)


def test_sse_per_user_evicts_oldest_connection(client_a, monkeypatch):
    import asyncio
    import pytest
    from app import event_routes

    monkeypatch.setattr(event_routes, 'SSE_MAX_PER_USER', 2)
    monkeypatch.setattr(event_routes, 'SSE_MAX_TOTAL', 10)
    uid = client_a.get('/api/me').json()['user']['id']

    async def _run():
        gens = []
        try:
            for _ in range(3):
                resp = await event_routes.events(_fake_sse_request(client_a), user={'id': uid})
                g = resp.body_iterator
                gens.append(g)
                await anext(g)  # retry
                await anext(g)  # padding

            # 1st stream must have been evicted and terminate immediately
            with pytest.raises(StopAsyncIteration):
                await asyncio.wait_for(anext(gens[0]), timeout=1.0)

            assert len(event_routes._SSE_SLOTS.get(uid, [])) == 2
        finally:
            for g in gens:
                await g.aclose()

    asyncio.run(_run())
    assert not event_routes._SSE_SLOTS


def test_sse_global_limit_returns_503(client_a, client_b, monkeypatch):
    import asyncio
    import pytest
    from fastapi import HTTPException
    from app import event_routes

    monkeypatch.setattr(event_routes, 'SSE_MAX_PER_USER', 2)
    monkeypatch.setattr(event_routes, 'SSE_MAX_TOTAL', 2)
    uid_a = client_a.get('/api/me').json()['user']['id']
    uid_b = client_b.get('/api/me').json()['user']['id']

    async def _run():
        gens = []
        try:
            for _ in range(2):
                resp = await event_routes.events(_fake_sse_request(client_a), user={'id': uid_a})
                g = resp.body_iterator
                gens.append(g)
                await anext(g)
                await anext(g)

            with pytest.raises(HTTPException) as exc:
                await event_routes.events(_fake_sse_request(client_b), user={'id': uid_b})
            assert exc.value.status_code == 503

            # Closing one of client_a's streams frees a global slot for client_b
            await gens.pop(0).aclose()
            resp_b = await event_routes.events(_fake_sse_request(client_b), user={'id': uid_b})
            gb = resp_b.body_iterator
            gens.append(gb)
            await anext(gb)
            await anext(gb)
        finally:
            for g in gens:
                await g.aclose()

    asyncio.run(_run())
    assert not event_routes._SSE_SLOTS


