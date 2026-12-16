"""小程序 / 跨站客户端：Bearer 令牌鉴权链路。

为什么单独有这套测试：小程序 wx.request 不保存跨站 Cookie，love_session 又是
SameSite=Strict，所以小程序版必须走 Authorization: Bearer。这里把「换令牌 → 带令牌
调写接口 → 登出令牌失效」闭环钉住，并确认 Cookie 老路径完全不受影响。
"""
import pytest
from fastapi.testclient import TestClient

from conftest import HEADERS, PASSWORD  # noqa: F401  conftest 负责建库与初始账号
from app.main import app

# 注意：这里故意不带 conftest 的 HEADERS（X-Love-Space: 1）——校验的是 Bearer 路径
# 不需要这个头也能写；以及没有它时 Cookie 路径仍然被拦。


@pytest.fixture(scope='module', autouse=True)
def _warm_db(client_a, client_b):
    """确保测试库已初始化（conftest 的 session 夹具建好账号与表）。"""
    return client_a, client_b


def new_client():
    return TestClient(app, base_url='https://testserver')


def mp_login(client, username='lover1', password=PASSWORD):
    r = client.post('/api/mp/session', json={'username': username, 'password': password})
    assert r.status_code == 200, r.text
    token = r.json().get('token')
    assert token and len(token) > 20
    return token


def bearer(token):
    return {'Authorization': f'Bearer {token}'}


def test_mp_session_rejects_bad_password():
    c = new_client()
    r = c.post('/api/mp/session', json={'username': 'lover1', 'password': 'wrong-password-xx'})
    assert r.status_code == 401


def test_bearer_can_read_and_write_without_x_love_space():
    c = new_client()
    token = mp_login(c)

    # 读：不带 Cookie、不带 X-Love-Space 也拿到 200
    r = c.get('/api/me', headers=bearer(token))
    assert r.status_code == 200, r.text
    assert r.json()['user']['username'] == 'lover1'

    # 写：不带 X-Love-Space 也能写（Bearer 路径免头）
    r = c.post('/api/records', headers=bearer(token),
               json={'kind': 'post', 'body': {'content': '来自小程序的 Bearer 动态'}, 'client_id': 'mp-bearer-1'})
    assert r.status_code == 200, r.text
    assert r.json()['body']['content'] == '来自小程序的 Bearer 动态'

    # 不带令牌、不带 X-Love-Space 的写请求仍然 403（跨站防护没有退化）
    r = c.post('/api/records', json={'kind': 'post', 'body': {'content': '无头无令牌'}})
    assert r.status_code == 403


def test_bearer_token_revoked_after_mp_logout():
    c = new_client()
    token = mp_login(c)
    assert c.get('/api/me', headers=bearer(token)).status_code == 200
    r = c.post('/api/mp/logout', headers=bearer(token))
    assert r.status_code == 200, r.text
    # 注销后同一个令牌立即失效
    assert c.get('/api/me', headers=bearer(token)).status_code == 401


def test_mp_login_does_not_set_session_cookie():
    c = new_client()
    r = c.post('/api/mp/session', json={'username': 'lover1', 'password': PASSWORD})
    assert r.status_code == 200
    assert 'love_session' not in r.cookies


def test_cookie_path_still_requires_x_love_space_for_writes():
    # 老路径回归：Cookie 会话 + 无 X-Love-Space 的写请求仍被 403 拦下
    c = new_client()
    r = c.post('/api/login', headers=HEADERS,
               json={'username': 'lover2', 'password': PASSWORD})
    assert r.status_code == 200, r.text
    r = c.post('/api/records', json={'kind': 'post', 'body': {'content': 'cookie 无头'}})
    assert r.status_code == 403
