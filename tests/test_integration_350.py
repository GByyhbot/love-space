"""离线模拟五条线路跨越请求中间件、鉴权、旅记读写和旅行路由。"""
import secrets
from urllib.parse import urlsplit

import pytest
from fastapi.testclient import TestClient

from app import journey_maps, proxy_check
from app.config import SPACE_ROUTES
from app.main import app

NAS = '192.168.31.95'
GATEWAY = '172.30.0.1'


@pytest.fixture
def routes(monkeypatch):
    settings = {}
    for _, url in SPACE_ROUTES:
        parsed = urlsplit(url)
        if parsed.scheme == 'https':
            peer = GATEWAY if parsed.hostname == 'love.yangyuhui.xyz' else NAS
            settings[parsed.netloc] = (peer, secrets.token_urlsafe(32))
    assert len(settings) == 4
    monkeypatch.setenv('TRUSTED_PROXY_IPS', '')
    monkeypatch.setenv('PROXY_AUTH_RULES', ','.join(
        f'{peer}|{name}|{token}' for name, (peer, token) in settings.items()))
    return settings


def test_preflight(routes, monkeypatch, capsys):
    assert proxy_check.main() == 0
    output = capsys.readouterr().out
    assert all(token not in output for _, token in routes.values())
    monkeypatch.setenv('PROXY_AUTH_RULES', '')
    assert proxy_check.main() == 1
    monkeypatch.setenv('PROXY_AUTH_RULES', 'bad')
    assert proxy_check.main() == 2


@pytest.mark.parametrize('name,url', SPACE_ROUTES)
def test_five_routes(name, url, routes, client_a, monkeypatch):
    parsed = urlsplit(url)
    tls = parsed.scheme == 'https'
    peer = '192.168.31.20'
    headers = {'X-Love-Space': '1', 'Origin': url.rstrip('/')}
    if tls:
        peer, token = routes[parsed.netloc]
        headers.update({'x-forwarded-host': parsed.hostname, 'x-forwarded-proto': 'https',
                        'x-forwarded-port': str(parsed.port or 443), 'x-love-proxy-token': token})

    async def weather(query):
        return {'city': query.city, 'days': []}

    monkeypatch.setattr(journey_maps, 'weather', weather)
    with TestClient(app, base_url='http://' + NAS + ':1314', headers=headers,
                    client=(peer, 5555), follow_redirects=False) as client:
        assert client.get('/health').status_code == 200
        assert client.post('/api/trips/weather', json={'city': '330100'}).status_code == 401
        login = client.post('/api/login', json={'username': 'lover1', 'password': 'love-space-123'})
        assert login.status_code == 200
        assert ('secure' in login.headers['set-cookie'].lower()) == tls
        # TestClient 看见的是内侧 HTTP 连接，模拟浏览器从外侧 HTTPS 送回 Cookie。
        client.headers['cookie'] = 'love_session=' + login.cookies['love_session']
        assert client.post('/api/trips/weather', json={'city': '330100'}).json()['city'] == '330100'
        payload = dict(kind='trip', body=dict(title=name, date='2027-01-01', days=2,
                       journey=dict(mode='骑行'), entries=[dict(type='stop', name='西湖')]))
        saved = client.post('/api/records', json=payload)
        assert saved.status_code == 200
        path = '/api/records/' + saved.json()['id']
        try:
            assert client.get(path).json()['body']['journey']['mode'] == '骑行'
        finally:
            assert client.delete(path).status_code == 200
