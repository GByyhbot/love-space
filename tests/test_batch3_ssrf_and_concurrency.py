"""Batch 3 安全与并发回归测试：
1. 统一 SSRF 防护（net_guard）：拦截回环/私网/元数据/CGNAT 100.64.0.0/10（含阿里云 100.100.100.200）及 IPv4-mapped IPv6
2. /api/proxy 拦截 100.100.100.200 与内网目标；PUT /api/music/config 拒绝回环与元数据 IP，同时保持 Docker sidecar 域名可用
3. /api/music/stream is_image 分支校验真实图片魔数，拒绝伪装 HTML/JSON
4. dramas.clean_base 拦截元数据/回环地址；notifications DNS 缓存关闭（防重绑定）
5. track_snap._cache_write 写后立即释放 SQLite 写事务（不在 HTTP 期间持锁），进程内失败/冷却缓存有锁与容量上限
"""
import io

import httpx
import pytest
from PIL import Image

from app import db, dramas, main as main_mod, net_guard, notifications, track_snap

HEADERS = {'X-Love-Space': '1'}


def _png_bytes():
    buf = io.BytesIO()
    Image.new('RGB', (4, 4), (20, 120, 200)).save(buf, 'PNG')
    return buf.getvalue()


def test_net_guard_blocks_private_cgnat_metadata_and_mapped_ipv6():
    blocked = [
        '127.0.0.1',
        '10.0.0.1',
        '172.16.0.1',
        '192.168.1.1',
        '169.254.169.254',
        '100.64.0.1',
        '100.100.100.200',
        '100.127.255.254',
        '0.0.0.0',
        '::1',
        'fe80::1',
        'fc00::1',
        '::ffff:127.0.0.1',
        '::ffff:100.100.100.200',
    ]
    for ip in blocked:
        assert not net_guard.is_public_ip(ip), f'expected blocked: {ip}'
    for ip in ('8.8.8.8', '1.1.1.1', '2606:4700:4700::1111'):
        assert net_guard.is_public_ip(ip), f'expected public: {ip}'


def test_net_guard_detect_raster_image_mime():
    assert net_guard.detect_raster_image_mime(_png_bytes()) == 'image/png'
    assert net_guard.detect_raster_image_mime(b'\xff\xd8\xff\xe0hello') == 'image/jpeg'
    assert net_guard.detect_raster_image_mime(b'RIFF1234WEBPVP8 ') == 'image/webp'
    assert net_guard.detect_raster_image_mime(b'<html><script>alert(1)</script></html>') is None
    assert net_guard.detect_raster_image_mime(b'{"error":"not image"}') is None


def test_ai_proxy_blocks_cgnat_metadata(client_a):
    r = client_a.post(
        '/api/proxy',
        headers=HEADERS,
        json={
            'url': 'http://100.100.100.200/latest/meta-data/',
            'headers': {},
            'body': {},
        },
    )
    assert r.status_code == 400


def test_music_config_rejects_loopback_and_metadata_but_allows_sidecar(client_a):
    for bad in (
        'http://127.0.0.1:8000',
        'http://localhost:8000',
        'http://169.254.169.254',
        'http://100.100.100.200',
    ):
        r = client_a.put(
            '/api/music/config',
            headers=HEADERS,
            json={'api_base': bad},
        )
        assert r.status_code == 422, f'expected 422 for {bad}, got {r.status_code}'

    ok = client_a.put(
        '/api/music/config',
        headers=HEADERS,
        json={'api_base': 'http://netease-api:3000'},
    )
    assert ok.status_code == 200


def test_music_stream_image_branch_requires_real_image_magic(client_a, monkeypatch):
    def _make_fake_client(payload: bytes, content_type: str):
        class _FakeResp:
            def __init__(self):
                self.status_code = 200
                self.headers = {'content-type': content_type}

            async def aiter_bytes(self, chunk_size=None):
                yield payload

            async def aclose(self):
                pass

        class _FakeAsyncClient:
            def __init__(self, *a, **kw):
                pass

            def build_request(self, method, url, headers=None):
                return (method, url, headers)

            async def send(self, req, stream=False):
                return _FakeResp()

            async def aclose(self):
                pass

        return _FakeAsyncClient

    # 伪装成图片 URL，但上游返回 HTML：必须被拒绝（502）
    monkeypatch.setattr(httpx, 'AsyncClient', _make_fake_client(b'<html>evil</html>', 'image/jpeg'))
    r_bad = client_a.get('/api/music/stream', params={'u': 'https://p1.music.126.net/cover.jpg'})
    assert r_bad.status_code == 502

    # 合法 PNG 魔数：放行并按探测到的真实 MIME 返回
    png = _png_bytes()
    monkeypatch.setattr(httpx, 'AsyncClient', _make_fake_client(png, 'application/octet-stream'))
    r_ok = client_a.get('/api/music/stream', params={'u': 'https://p1.music.126.net/cover.jpg'})
    assert r_ok.status_code == 200
    assert r_ok.headers['content-type'].startswith('image/png')
    assert r_ok.content == png


def test_dramas_clean_base_and_notifications_no_dns_cache():
    for bad in ('http://127.0.0.1:8080', 'http://169.254.169.254', 'http://100.100.100.200'):
        with pytest.raises(dramas.DramaError):
            dramas.clean_base(bad)
    assert notifications._HOST_CACHE_TTL == 0


def test_track_snap_cache_write_commits_immediately_and_caches_are_locked(client_a):
    with db.connect() as c:
        uid = c.execute('SELECT id FROM users LIMIT 1').fetchone()['id']
        pts = [
            {'ts': 1700000000, 'lat': 39.9001, 'lng': 116.4001},
            {'ts': 1700000010, 'lat': 39.9005, 'lng': 116.4005},
        ]
        track_snap._cache_write(c, uid, '2026-01-01', 'batch3-key', 2, pts, 123.4, 0, 1700000100.0)
        # 写入后立即提交，不在后续外网请求期间持有 SQLite 排他写锁
        assert not c.in_transaction
        row = c.execute(
            'SELECT raw_count, snapped_distance_m FROM peer_track_snap_cache WHERE user=? AND day=? AND seg_hash=?',
            (uid, '2026-01-01', 'batch3-key'),
        ).fetchone()
        assert row is not None and row['raw_count'] == 2
    assert hasattr(track_snap, '_CACHE_LOCK')
    assert track_snap._SEG_FAIL_MAX > 0 and track_snap._TAIL_SNAP_MAX > 0
