"""双账号跨模块测试。所有写操作都使用临时数据库。"""
from fastapi.testclient import TestClient

from app.event_routes import _sse_probe
from app.main import app
from app.security import digest_token


def identity(client):
    return client.get('/api/me').json()['user']['id']


def probe(client):
    return _sse_probe(digest_token(client.cookies['love_session']), identity(client), True)


def test_logout_only_invalidates_one_session(client_a, client_b, backup_space):
    # 不修改会话级 fixture 的 Cookie。仅在临时库撤销复制过来的会话。
    other = TestClient(app, base_url='https://testserver', headers={'X-Love-Space': '1'})
    try:
        uid = identity(client_a)
        token = client_a.cookies['love_session']
        other.cookies.set('love_session', token)
        assert identity(other) == uid
        assert other.post('/api/logout').status_code == 200
        assert client_a.get('/api/me').status_code == 401
        assert _sse_probe(digest_token(token), uid, True) is None
        assert probe(client_b) is not None
    finally:
        other.close()


def test_profile_is_personal_and_space_is_shared(client_a, client_b, backup_space):
    before = client_b.get('/api/me').json()['user']
    assert client_a.put('/api/profile', json={'id': before['id'], 'name': '甲'}).status_code == 200
    assert client_a.get('/api/me').json()['user']['name'] == '甲'
    assert client_b.get('/api/me').json()['user'] == before
    assert client_a.put('/api/space', json={'name': '两个人', 'chat_bg': 'mint'}).status_code == 200
    assert client_b.put('/api/space', json={'name': '新名字'}).status_code == 200
    shared = client_a.get('/api/me').json()['space']
    assert (shared['name'], shared['chat_bg']) == ('新名字', 'mint')


def test_chat_retry_pin_recall_and_visibility(client_a, client_b, backup_space):
    payload = {'kind': 'chat', 'client_id': 'chat-359', 'body': {'content': '一起散步'}}
    rid = client_a.post('/api/records', json=payload).json()['id']
    assert client_a.post('/api/records', json=payload).json()['id'] == rid
    path = f'/api/records/{rid}'
    assert client_b.get(path).json()['body']['content'] == '一起散步'
    for action in ['pin', 'recall']:
        assert client_b.post(f'{path}/{action}').status_code == 403
    assert client_a.post(path + '/pin').json()['pinned'] is True
    assert client_a.post(path + '/recall').status_code == 200
    body = client_b.get(path).json()['body']
    assert body['recalled'] and not body.get('content')


def test_typing_is_only_visible_to_partner(client_a, client_b, backup_space):
    try:
        assert client_b.post('/api/typing', json={'typing': False}).status_code == 200
        assert client_a.post('/api/typing', json={'typing': True}).status_code == 200
        assert probe(client_a)[5] == 0
        assert probe(client_b)[5] == 1
    finally:
        client_a.post('/api/typing', json={'typing': False})
    assert probe(client_b)[5] == 0
