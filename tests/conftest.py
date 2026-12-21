import os
import tempfile

# 必须在导入 app 之前设置：隔离的数据目录 + 关闭后台线程 + 开启服务端 HPP 供沙箱测试覆盖
os.environ.setdefault('DATA_DIR', tempfile.mkdtemp(prefix='love-test-'))
os.environ.setdefault('RUN_WORKER', 'false')
os.environ.setdefault('WATCH_SERVER_HPP', '1')

import pytest
from fastapi.testclient import TestClient

# 必须晚于上面的环境变量设置
from app.main import app  # noqa: E402

# 从 test_acceptance.py 搬过来：登录客户端要能被所有测试模块共用，
# 放在测试文件里的话每个模块都会重新 setup 一遍，第二次必然 409。
HEADERS = {'X-Love-Space': '1'}
PASSWORD = 'love-space-123'


@pytest.fixture(scope='session')
def client_a():
    with TestClient(app, base_url='https://testserver', headers=HEADERS, client=('127.0.0.1', 5001)) as client:
        r = client.post('/api/setup', headers=HEADERS,
                        json={'username': 'lover1', 'password': PASSWORD, 'name': '小兔'})
        assert r.status_code == 200, r.text
        yield client


@pytest.fixture(scope='session')
def client_b(client_a):
    token = client_a.post('/api/invite', headers=HEADERS).json()['token']
    with TestClient(app, base_url='https://testserver', headers=HEADERS) as client:
        r = client.post('/api/join', headers=HEADERS,
                        json={'username': 'lover2', 'password': PASSWORD, 'name': '小熊', 'token': token})
        assert r.status_code == 200, r.text
        yield client




@pytest.fixture
def backup_space(client_a, monkeypatch, tmp_path):
    """真实空媒体库，仅复用登录态。其他模块的模拟附件没有对应的磁盘原件。"""
    from app import db, period
    shared = db.DATA
    root = tmp_path / 'backup-space'
    root.mkdir()
    (root / 'secret.key').write_bytes((shared / 'secret.key').read_bytes())
    monkeypatch.setattr(db, 'DATA', root)
    db.init()
    with db.connect() as c:
        c.execute('ATTACH DATABASE ? AS auth', (str(shared / 'love.db'),))
        for table in ('users', 'sessions', 'settings'):
            c.execute(f'INSERT OR REPLACE INTO main.{table} SELECT * FROM auth.{table}')
    period.init()
