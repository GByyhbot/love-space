"""3.4.7 访问边界、沙箱及备份统计回归。仅在进程内使用测试客户端。"""
import pytest
from fastapi import HTTPException, Request
from fastapi.testclient import TestClient

from app import hpp_host
from app.backups import backup_bytes
from app.main import app
from app.security import client_ip, rate_limit

HEADERS = {'X-Love-Space': '1'}
PROXY = '172.20.0.9'
LUCKY = 'love-space.yangyuhui.xyz:4019'


@pytest.fixture(autouse=True)
def proxy_env(monkeypatch):
    monkeypatch.setenv('TRUSTED_PROXY_IPS', PROXY)
    monkeypatch.setenv('PUBLIC_URL', 'https://love.example.com')


def request_for(peer, ip):
    return Request({'type': 'http', 'scheme': 'http', 'client': (peer, 3000),
                    'headers': [(b'host', b'nas'), (b'x-real-ip', ip.encode()),
                                (b'x-forwarded-for', ip.encode())]})


@pytest.mark.parametrize('peer', ['2001:db8::5', '203.0.113.2', '::ffff:203.0.113.2'])
@pytest.mark.parametrize('host', ['nas', '192.168.31.95:1314', 'love.example.com'])
def test_plain_public_never_gets_lan_exception(peer, host):
    headers = {**HEADERS, 'host': host, 'origin': 'https://love.example.com',
               'x-forwarded-proto': 'https', 'x-forwarded-host': 'localhost'}
    with TestClient(app, client=(peer, 9090), headers=headers, follow_redirects=False) as c:
        result = c.get('/api/routes?q=1')
        assert result.status_code == 308
        assert result.headers['location'] == 'https://love.example.com/api/routes?q=1'
        assert c.post('/api/login', json={}).status_code == 403
        assert c.get('/health').status_code == 200


def test_missing_public_url_is_closed(monkeypatch):
    monkeypatch.delenv('PUBLIC_URL')
    with TestClient(app, client=('2001:db8::1', 5000)) as c:
        assert c.get('/api/routes').status_code == 403


def test_rate_bucket_uses_socket_unless_trusted():
    first = request_for('::ffff:192.168.1.3', '198.51.100.1')
    second = request_for('192.168.1.3', '198.51.100.2')
    assert client_ip(first) == client_ip(second) == '192.168.1.3'
    rate_limit(first, 'test347', limit=1)
    with pytest.raises(HTTPException) as err:
        rate_limit(second, 'test347', limit=1)
    assert err.value.status_code == 429
    assert client_ip(request_for('::ffff:' + PROXY, '2001:db8:0::1')) == '2001:db8::1'
    assert client_ip(request_for(PROXY, 'invalid')) == PROXY


def test_trusted_tls_login_and_origin(client_a, monkeypatch):
    monkeypatch.setenv('SECURE_COOKIES', 'false')
    headers = {**HEADERS, 'x-forwarded-host': LUCKY, 'x-forwarded-proto': 'https',
               'origin': 'https://' + LUCKY, 'x-real-ip': '198.51.100.15'}
    with TestClient(app, base_url='http://nas', client=(PROXY, 9000), headers=headers) as c:
        response = c.post('/api/login', json={'username': 'lover1', 'password': 'love-space-123'})
        assert response.status_code == 200
        assert 'secure' in response.headers['set-cookie'].lower()
        assert 'strict-transport-security' in response.headers
        for bad in ('null', 'https://other.example', 'http://' + LUCKY, 'https://love.example.com:9000'):
            assert c.post('/api/login', headers={'origin': bad}, json={}).status_code == 403
        assert c.post('/api/login', headers={'x-forwarded-proto': 'http'}, json={}).status_code == 403
        assert c.get('/api/routes', headers={'x-forwarded-proto': 'https,http'}).status_code == 400
        assert c.get('/api/routes', headers={'x-forwarded-host': '[broken'}).status_code == 400


def test_proxy_cannot_initialize_as_loopback(monkeypatch):
    monkeypatch.setenv('TRUSTED_PROXY_IPS', '127.0.0.1')
    monkeypatch.delenv('SETUP_TOKEN', raising=False)
    with TestClient(app, client=('127.0.0.1', 9090), headers=HEADERS) as c:
        response = c.post('/api/setup', headers={'x-forwarded-proto': 'https'},
                          json={'username': 'owner', 'password': 'love-space-123', 'name': 'owner'})
        assert response.status_code == 403
        assert 'SETUP_TOKEN' in response.text


def test_hpp_requires_deno_even_when_node_available(monkeypatch):
    monkeypatch.setattr(hpp_host.shutil, 'which', lambda name: '/bin/node' if name == 'node' else None)
    with pytest.raises(hpp_host.HppError) as error:
        hpp_host._runner_cmd()
    assert error.value.status == 503
    assert error.value.code == 'SANDBOX_UNAVAILABLE'


def test_completed_backup_sizes(tmp_path, client_a, monkeypatch):
    assert backup_bytes(tmp_path / 'missing') == 0
    (tmp_path / 'old.zip').write_bytes(b'123')
    (tmp_path / 'current.zip.enc').write_bytes(b'12345')
    (tmp_path / 'pending.zip.enc.tmp').write_bytes(b'xx')
    (tmp_path / 'pending.partial').write_bytes(b'xx')
    (tmp_path / 'directory.zip').mkdir()
    (tmp_path / 'other.zip').symlink_to(tmp_path / 'old.zip')
    assert backup_bytes(tmp_path) == 8
    from app import backups
    old = client_a.get('/api/storage').json()
    monkeypatch.setattr(backups, 'backup_bytes', lambda directory: 8)
    new = client_a.get('/api/storage').json()
    assert new['backups'] == 8
    assert new['total'] - new['db'] - 8 == old['total'] - old['db'] - old['backups']


NAS = '192.168.31.95'
GATEWAY = '172.30.0.1'
STATUS = '/api/admin/proxy-status'
TOKEN = 'x-love-proxy-token'
ROUTES = [
    (NAS, LUCKY),
    (NAS, 'love-space.iepose.cn'),
    (NAS, 'love.350921.xyz'),
    (GATEWAY, 'love.yangyuhui.xyz'),
]


@pytest.fixture
def shared(monkeypatch):
    import secrets
    tokens = [secrets.token_urlsafe(32) for _ in ROUTES]
    rules = ','.join(f'{peer}|{host}|{key}' for (peer, host), key in zip(ROUTES, tokens))
    monkeypatch.setenv('PROXY_AUTH_RULES', rules)
    return tokens


def forwarded(host, token):
    return {'x-forwarded-proto': 'https', 'x-forwarded-host': host, TOKEN: token,
            'x-real-ip': '198.51.100.3', 'x-forwarded-for': '198.51.100.4'}


@pytest.mark.parametrize('index', range(4))
def test_shared_routes(shared, client_a, index):
    peer, host = ROUTES[index]
    headers = forwarded(host, shared[index])
    with TestClient(app, base_url='http://nas', client=(peer, 8000)) as c:
        assert c.get(STATUS, headers=headers).status_code == 401
        headers['cookie'] = 'love_session=' + client_a.cookies['love_session']
        response = c.get(STATUS, headers=headers)
        assert response.status_code == 200
        assert response.headers['cache-control'] == 'no-store'
        assert response.json() == {'mode': 'credential', 'scheme': 'https',
                                   'host': host.split(':')[0], 'port': 4019 if not index else 443,
                                   'peer': peer, 'client_source': 'peer'}
        assert shared[index] not in response.text
        assert c.get('/api/routes', headers=headers).status_code == 200
        headers[TOKEN] = shared[(index + 1) % len(shared)]
        assert c.get('/api/routes', headers=headers).status_code == 403


def test_shared_never_downgrades_to_lan(shared):
    with TestClient(app, base_url='http://nas', client=(NAS, 8000)) as c:
        for path in ['/api/routes', '/health', STATUS]:
            assert c.get(path).status_code == 403
        good = forwarded(LUCKY, shared[0])
        for change in ({TOKEN: ''}, {'x-forwarded-port': '443'}, {'x-forwarded-proto': 'http'},
                       {'x-forwarded-host': ROUTES[1][1]}, {'x-forwarded-host': 'unknown.example'}):
            assert c.get('/api/routes', headers={**good, **change}).status_code == 403
        assert c.get('/api/routes', headers=[*good.items(), (TOKEN, shared[0])]).status_code == 403
        good.update({'x-forwarded-host': LUCKY.split(':')[0], 'x-forwarded-port': '4019'})
        assert c.get('/api/routes', headers=good).status_code == 200
        assert c.get('/api/routes', headers=forwarded(ROUTES[3][1], shared[3])).status_code == 403
    with TestClient(app, base_url='http://nas', client=('192.168.31.20', 9000)) as c:
        assert c.get('/api/routes', headers=good).status_code == 403
        assert c.get('/api/routes').status_code == 200


def test_proxy_status_permissions(shared, client_a, client_b):
    assert client_b.get(STATUS).status_code == 403
    assert client_a.get(STATUS).json()['mode'] == 'direct'
    with TestClient(app, base_url='http://nas', client=('192.168.31.20', 9000)) as c:
        assert c.get(STATUS, headers={'cookie': 'love_session=' + client_a.cookies['love_session']}).status_code == 403


def test_shared_strips_credentials(shared, client_a):
    from app.security import current_user

    def check(request: Request):
        assert TOKEN not in request.headers
        assert client_ip(request) == NAS
        return {'admin': True}

    app.dependency_overrides[current_user] = check
    try:
        with TestClient(app, base_url='http://nas', client=(NAS, 8000)) as c:
            assert c.get(STATUS, headers=forwarded(LUCKY, shared[0])).status_code == 200
    finally:
        del app.dependency_overrides[current_user]


def test_rule_conflicts_fail_closed(shared, monkeypatch):
    from app.request_context import proxy_rules
    item = f'{NAS}|{LUCKY}|{shared[0]}'
    for raw in ['*', f'{NAS}|{LUCKY}|short', f'{PROXY}|{LUCKY}|{shared[0]}',
                item + f',{NAS}|{LUCKY}|{shared[1]}', item + f',{GATEWAY}|other.host|{shared[0]}']:
        monkeypatch.setenv('PROXY_AUTH_RULES', raw)
        with pytest.raises(ValueError) as error:
            proxy_rules()
        assert shared[0] not in str(error.value)


def test_shared_secure_login_and_direct_lan_distinction(shared, client_a):
    headers = {**HEADERS, **forwarded(LUCKY, shared[0]), 'origin': 'https://' + LUCKY}
    with TestClient(app, base_url='http://nas', client=(NAS, 8000)) as c:
        response = c.post('/api/login', headers=headers,
                          json={'username': 'lover1', 'password': 'love-space-123'})
        assert response.status_code == 200
        assert 'secure' in response.headers['set-cookie'].lower()
        assert 'strict-transport-security' in response.headers
    with TestClient(app, base_url='http://nas', client=('192.168.31.20', 9000)) as c:
        assert c.get('/api/routes').status_code == 200
        assert c.post('/api/login', headers={**HEADERS, 'x-forwarded-proto': 'https'}, json={}).status_code == 403
