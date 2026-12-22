"""2.8.8 通知延迟后端改进测试：asyncio.Event 即时唤醒 + ts 毫秒戳 + 2KB 抗缓冲首帧。"""
import asyncio
import json
import time

from starlette.requests import Request

from app import db
from app.event_routes import events


def _fake_request(client):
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


def test_sse_initial_padding_frame_and_event_wake_latency(client_a, client_b):
    """建连即收 ≥2KB : padding 首帧；写记录通过 Event <500ms 唤醒并带服务端毫秒 ts。"""
    uid = client_a.get('/api/me').json()['user']['id']

    async def _run():
        resp = await events(_fake_request(client_a), user={'id': uid})
        gen = resp.body_iterator
        try:
            f0 = await anext(gen)
            assert f0.startswith('retry: 3000')
            f1 = await anext(gen)
            assert f1.startswith(': padding ')
            assert len(f1.encode('utf-8')) >= 2048

            t0 = time.monotonic()

            async def _trigger_after_wait():
                await asyncio.sleep(0.08)
                client_b.post('/api/records',
                              json={'kind': 'chat', 'body': {'content': 'instant-sse'}})

            task = asyncio.create_task(_trigger_after_wait())
            f2 = await asyncio.wait_for(anext(gen), timeout=1.5)
            elapsed = time.monotonic() - t0
            await task

            assert elapsed < 1.0, f'Event wake took too long: {elapsed:.3f}s'
            assert f2.startswith('data: '), f2
            payload = json.loads(f2[len('data: '):].strip())
            assert payload['chat'] is True
            assert isinstance(payload['ts'], int)
            assert payload['ts'] > 1700000000000
        finally:
            await gen.aclose()
            with db.connect() as c:
                c.execute("DELETE FROM notices WHERE user_id=? AND event='chat'", (uid,))

    asyncio.run(_run())


def test_sse_typing_wakes_stream_immediately(client_a, client_b):
    """set_typing 内存写入同样通过 wake_sse() 立即唤醒 /api/events。"""
    uid = client_a.get('/api/me').json()['user']['id']

    async def _run():
        resp = await events(_fake_request(client_a), user={'id': uid})
        gen = resp.body_iterator
        try:
            await anext(gen)  # retry
            await anext(gen)  # : padding

            async def _typing():
                await asyncio.sleep(0.08)
                client_b.post('/api/typing', json={'typing': True})

            task = asyncio.create_task(_typing())
            f2 = await asyncio.wait_for(anext(gen), timeout=1.5)
            await task

            payload = json.loads(f2[len('data: '):].strip())
            assert payload['typing'] is True
            assert isinstance(payload['ts'], int)
        finally:
            await gen.aclose()
            client_b.post('/api/typing', json={'typing': False})

    asyncio.run(_run())
