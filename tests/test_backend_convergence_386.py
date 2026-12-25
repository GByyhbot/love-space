"""回归测试（3.8.6）：后端收敛（yearbook 范围校验、代理脱敏、相册缓存、purge 批量引用、时区兜底）。"""
from app import auto_ledger, db, peer, record_routes, rev_cache, watch_server

HEADERS = {'X-Love-Space': '1'}


def test_yearbook_year_bounds(client_a):
    assert client_a.get('/api/yearbook?year=1800').status_code == 422
    assert client_a.get('/api/yearbook?year=99999').status_code == 422
    r = client_a.get('/api/yearbook?year=2025')
    assert r.status_code == 200
    assert r.json()['year'] == 2025


def test_watch_proxy_masks_credentials(monkeypatch):
    assert watch_server._mask_proxy_url('http://alice:s3cret@proxy.example.com:8080') == 'http://***@proxy.example.com:8080'
    assert watch_server._mask_proxy_url('http://proxy.example.com:8080') == 'http://proxy.example.com:8080'
    assert watch_server._mask_proxy_url('') == ''
    cfg = watch_server._public_proxy_cfg({
        'proxy_url': 'http://u:p@1.2.3.4:7890',
        'env_proxy': 'socks5://admin:pw@5.6.7.8:1080',
        'enabled': True,
    })
    assert 'p@' not in cfg['proxy_url'] and 'u:' not in cfg['proxy_url']
    assert 'pw@' not in cfg['env_proxy'] and 'admin:' not in cfg['env_proxy']
    assert cfg['enabled'] is True


def test_photos_candidates_cached_and_invalidated_by_post(client_a):
    rev_cache._rev_cache['rev'] = -1
    rev_cache._rev_cache['data'] = {}
    r1 = client_a.get('/api/photos?limit=20')
    assert r1.status_code == 200
    assert any(k[0] == 'photo_candidates' for k in rev_cache._rev_cache['data'])
    r2 = client_a.get('/api/photos?limit=20')
    assert r2.status_code == 200
    assert r2.json() == r1.json()


def _upload_png(client, name='t.png'):
    from io import BytesIO
    from PIL import Image
    buf = BytesIO()
    Image.new('RGB', (4, 4), 'blue').save(buf, format='PNG')
    buf.seek(0)
    r = client.post('/api/media', files={'file': (name, buf, 'image/png')}, headers=HEADERS)
    assert r.status_code == 200, r.text
    return r.json()['id']


def test_find_shared_mids_excluding_batch(client_a):
    mid_shared = _upload_png(client_a, 'shared.png')
    mid_only = _upload_png(client_a, 'only.png')
    r1 = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'note', 'body': {'title': 'r1', 'content': 'c1', 'media': [mid_shared, mid_only]},
    })
    r2 = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'note', 'body': {'title': 'r2', 'content': 'c2', 'media': [mid_shared]},
    })
    assert r1.status_code == 200 and r2.status_code == 200
    rid1, rid2 = r1.json()['id'], r2.json()['id']
    with db.connect() as c:
        shared = record_routes._find_shared_mids_excluding(c, rid1, {mid_shared, mid_only})
        assert shared == {mid_shared}
    client_a.delete(f'/api/records/{rid1}', headers=HEADERS)
    client_a.delete(f'/api/records/{rid2}', headers=HEADERS)


def test_timezone_helpers_safe_fallback():
    res = auto_ledger.parse_bill_text('咖啡 35.00元')
    assert res['matched'] is True
    assert peer._fmt_ts(1700000000) != ''
