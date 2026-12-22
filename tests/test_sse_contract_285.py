"""2.8.5 护栏：SSE 契约级测试（审计 P2-7「双端无 SSE 测试」）。

不测实现细节，钉四件契约：
① 未登录连 /api/events 被拒；
② 签名构成：内容变化 → 前段变化；peer 数据变化 → 仅第 7 段变化（互不串扰）；
③ 事件帧形状：data 帧含 rev（7 段）与既定布尔字段；
④ 注释/心跳帧不破坏帧解析（连上后先到的帧序列能被逐帧吃下）。

⚠️ 一处如实说明（令文允许按代码实情断言）：
令文提到「聊天动作不出现在铃铛口径内」。实际代码里事件层签名第 3 段 `unread`
取的是 `notices` 全量未读（`event_routes.py 的 _sse_probe`，**不含 chat 排除**），而 chat 记录
确实会 `db.notice(event='chat')` 落库（`record_routes.py 的 create_record` + `db.py:841`）。
也就是说**事件层与「铃铛排除 chat」本就不同构**，排除发生在消费端而非这里。
本文件按实情断言，不改代码去迎合令文。
"""
import asyncio
import json

import pytest
from fastapi.testclient import TestClient
from starlette.requests import Request

from app import db
from app.main import app
from app.event_routes import events, _sse_payload, _sse_probe


@pytest.fixture
def anon():
    with TestClient(app, base_url='https://testserver',
                    headers={'X-Love-Space': '1'}) as c:
        yield c


def _uid(client):
    return client.get('/api/me').json()['user']['id']


def _probe(uid):
    """签名七段（不查会话，专注构成）。"""
    return _sse_probe('not-a-real-token', uid, False)


def _signature(t):
    return ':'.join(str(x) for x in t)


# ① 未登录被拒
def test_events_requires_login(anon):
    r = anon.get('/api/events')
    assert r.status_code == 401


# ② 签名构成：内容段与 peer 段互不串扰
def test_signature_content_and_peer_segments_are_independent(client_a):
    uid = _uid(client_a)
    before = _probe(uid)

    client_a.post('/api/records',
                  json={'kind': 'post', 'body': {'content': '签名构成用'}})
    after = _probe(uid)

    assert after[0] > before[0], '新建记录必须推进 content_revision（签名第 1 段）'
    assert after[6] == before[6], '纯内容变化不许动 peer_revision（第 7 段）'

    # peer 侧独立：开共享 → 报一个定位点
    client_a.put('/api/peer/settings',
                 json={'location': True, 'track': True, 'events': True, 'sos': True})
    mid = _probe(uid)
    client_a.post('/api/peer/location',
                  json={'points': [{'id': 'sse-test-pt-1', 'ts': 1700000000.0,
                                    'lat': 31.2, 'lng': 121.4}]})
    after2 = _probe(uid)
    assert after2[6] > mid[6], 'peer 数据变化必须推进第 7 段'
    assert after2[0] == mid[0], 'peer 变化不许动 content_revision（只刷地图，不整站刷新）'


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


# ③ + ④ 真实流：注释帧可解析，再变化后出 data 帧且形状正确
def test_stream_frames_shape_and_comment_frames(client_a, client_b):
    uid = _uid(client_a)

    async def _run():
        resp = await events(_fake_request(client_a), user={'id': uid})
        assert resp.media_type == 'text/event-stream'
        gen = resp.body_iterator
        try:
            f0 = await anext(gen)
            f1 = await anext(gen)
            assert f0.startswith('retry: 3000'), f0
            assert f1.startswith(':'), f'第二帧应是注释帧：{f1}'
            assert not f0.startswith('data:') and not f1.startswith('data:')

            client_b.post('/api/records',
                          json={'kind': 'post', 'body': {'content': '触发一帧'}})
            f2 = await asyncio.wait_for(anext(gen), timeout=2.0)
            assert f2.startswith('data:'), f2
            return f2.strip()
        finally:
            await gen.aclose()

    data_line = asyncio.run(_run())

    payload = json.loads(data_line[5:].strip())
    assert set(payload) == {'refresh', 'unread', 'chat', 'other', 'typing', 'peer', 'watch', 'rev', 'ts'}, payload
    assert isinstance(payload['ts'], int) and payload['ts'] > 1700000000000
    segs = payload['rev'].split(':')
    assert len(segs) == 8, f'签名必须 8 段（含 peer_revision 与 watch_revision）：{payload["rev"]}'
    assert int(segs[1]) >= 0 and isinstance(payload['unread'], int)
    assert isinstance(payload['refresh'], bool) and isinstance(payload['peer'], bool)
    assert isinstance(payload['watch'], bool)


# ③ 附带：payload 语义（chat 单独变 → 只 chat=True，不整站刷新）
def test_payload_semantics_single_segment():
    prev = '10:1:0:5:5:0:3:2'
    # 只有 chat_revision 变
    p = _sse_payload(10, 1, 0, prev, chat_revision=6, other_revision=5,
                     peer_typing=0, peer_revision=3, watch_revision=2)
    assert p['chat'] is True and p['other'] is False
    assert p['refresh'] is False, '只聊天变化不该要求整站刷新'
    # only peer 变
    p2 = _sse_payload(10, 1, 0, prev, chat_revision=5, other_revision=5,
                      peer_typing=0, peer_revision=4, watch_revision=2)
    assert p2['peer'] is True and p2['watch'] is False and p2['refresh'] is False
    # only watch 变
    pw = _sse_payload(10, 1, 0, prev, chat_revision=5, other_revision=5,
                      peer_typing=0, peer_revision=3, watch_revision=3)
    assert pw['watch'] is True and pw['peer'] is False and pw['refresh'] is False
    # 旧签名缺 peer/watch 段 → 宁多不漏
    p3 = _sse_payload(10, 1, 0, '10:1:0:5:5', chat_revision=5, other_revision=5,
                      peer_typing=0, peer_revision=9, watch_revision=9)
    assert p3['peer'] is True and p3['watch'] is True


def test_watch_put_bumps_only_watch_revision(client_a):
    uid = _uid(client_a)
    before = _probe(uid)
    r = client_a.put('/api/watch', json={'playing': False, 'position': 12.5})
    assert r.status_code == 200, r.text
    after = _probe(uid)
    assert after[7] > before[7], '一起看状态更新必须推进第 8 段 watch_revision'
    assert after[0] == before[0], '一起看状态更新不许动 content_revision'
    assert after[6] == before[6], '一起看状态更新不许动 peer_revision'


# ③ 附带（如实记录不同构）：chat 记录会落 notices，事件层 unread 计入
def test_chat_notice_counts_in_unread_segment(client_a, client_b):
    uid = _uid(client_a)
    before = _probe(uid)[2]
    client_b.post('/api/records',
                  json={'kind': 'chat', 'body': {'content': '悄悄话'}})
    after = _probe(uid)[2]
    assert after == before + 1, (
        '事件层 unread 取 notices 全量（含 chat）；「铃铛排除 chat」在消费端，'
        '两者本就不同构——此处按代码实情断言')
    # 清掉这条 chat 通知，避免影响后续用例的未读基线
    with db.connect() as c:
        c.execute("DELETE FROM notices WHERE user_id=? AND event='chat'", (uid,))
