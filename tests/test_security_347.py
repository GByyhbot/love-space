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
