"""2.9.4 原图定位 MediaStore 路线 · 服务端守卫测试（全数落地）。

覆盖：
· 分支 1（EXIF 优先）：文件自带真 EXIF GPS 时，即使端侧附带不同坐标也严格用 EXIF 且 gps_source='exif'；
· 分支 2（端侧兜底）：无 EXIF GPS（含 0/0 + NUL 形态）+ 端侧合法 WGS-84 坐标 → 落库端侧值、gps_source='mediastore'、地图接口返回正确 GCJ-02 点；
· 分支 3（双无则空 + 脏值不阻断）：不传 / 单边 / (0,0) / 越界 / 非数字 → 一律 HTTP 200 上传成功，三列均为 NULL；
· 附加 1：音视频即便附带坐标也不落 gps_* 与 gps_source；
· 附加 2：worker._backfill_one_exif 与 manage_exif.run_backfill_exif 重扫 mediastore 行时不抹空坐标，文件有真 EXIF 时升格为 exif。
"""

from __future__ import annotations

import io
import os
import shutil
import sys
from datetime import datetime, timezone

import pytest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from app import db, exif_meta, manage_exif, worker  # noqa: E402


def _deg_to_dms_rat(v: float):
    from PIL.TiffImagePlugin import IFDRational

    v = abs(v)
    d = int(v)
    m = int((v - d) * 60)
    s = (v - d - m / 60.0) * 3600.0
    return (IFDRational(d, 1), IFDRational(m, 1), IFDRational(round(s * 10000), 10000))


def _make_jpeg_bytes(*, exif_lat=None, exif_lng=None, zero_gps=False) -> bytes:
    from PIL import Image
    from PIL.TiffImagePlugin import IFDRational

    im = Image.new('RGB', (16, 16), (90, 140, 210))
    exif = Image.Exif()
    exif[36867] = '2026:12:02 09:30:25'
    exif[36881] = '+08:00'
    if exif_lat is not None and exif_lng is not None:
        g = exif.get_ifd(0x8825)
        g[1] = 'N' if exif_lat >= 0 else 'S'
        g[2] = _deg_to_dms_rat(exif_lat)
        g[3] = 'E' if exif_lng >= 0 else 'W'
        g[4] = _deg_to_dms_rat(exif_lng)
    elif zero_gps:
        g = exif.get_ifd(0x8825)
        g[1] = '\x00'
        g[2] = (IFDRational(0, 1), IFDRational(0, 1), IFDRational(0, 1))
        g[3] = '\x00'
        g[4] = (IFDRational(0, 1), IFDRational(0, 1), IFDRational(0, 1))
    buf = io.BytesIO()
    im.save(buf, 'JPEG', exif=exif)
    return buf.getvalue()


def _clear_upload_rate_limit():
    with db.connect() as c:
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'upload:%'")


def _cleanup_media(mid: str, record_id: str | None = None):
    with db.connect() as c:
        if record_id:
            c.execute('DELETE FROM records WHERE id=?', (record_id,))
        row = c.execute('SELECT zone,mime,created,ext FROM media WHERE id=?', (mid,)).fetchone()
        c.execute('DELETE FROM media WHERE id=?', (mid,))
    if row is not None:
        (db.media_dir(row['zone'], row['mime'], row['created']) / (mid + row['ext'])).unlink(missing_ok=True)


def test_parse_client_gps_validation():
    assert exif_meta.parse_client_gps('31.2304', '121.4737') == pytest.approx((31.2304, 121.4737))
    assert exif_meta.parse_client_gps(None, '121.4737') == (None, None)
    assert exif_meta.parse_client_gps('', '121.4737') == (None, None)
    assert exif_meta.parse_client_gps('0', '0') == (None, None)
    assert exif_meta.parse_client_gps('90.1', '120') == (None, None)
    assert exif_meta.parse_client_gps('31.2', '-180.5') == (None, None)
    assert exif_meta.parse_client_gps('nan', '120') == (None, None)
    assert exif_meta.parse_client_gps('not-a-num', '120') == (None, None)


def test_branch1_exif_priority_over_client_gps(client_a):
    """分支 1：文件自带真 EXIF GPS 时，忽略端侧附带坐标，落库为 EXIF 且 gps_source='exif'。"""
    _clear_upload_rate_limit()
    jpg = _make_jpeg_bytes(exif_lat=31.2304, exif_lng=121.4737)
    r = client_a.post(
        '/api/media',
        files={'file': ('exif.jpg', jpg, 'image/jpeg')},
        data={'gps_lat': '39.9042', 'gps_lng': '116.4074'},
    )
    assert r.status_code == 200, r.text
    mid = r.json()['id']
    try:
        with db.connect() as c:
            row = c.execute(
                'SELECT gps_lat,gps_lng,gps_source,exif_scanned FROM media WHERE id=?', (mid,)
            ).fetchone()
        assert row['gps_lat'] == pytest.approx(31.2304, abs=1e-4)
        assert row['gps_lng'] == pytest.approx(121.4737, abs=1e-4)
        assert row['gps_source'] == 'exif'
        assert row['exif_scanned'] == 1
    finally:
        _cleanup_media(mid)


def test_branch2_mediastore_fallback_and_map_gcj02(client_a):
    """分支 2：文件无有效 GPS（含 0/0+NUL）时采信端侧坐标，source='mediastore'，地图出 GCJ 点。"""
    _clear_upload_rate_limit()
    jpg = _make_jpeg_bytes(zero_gps=True)
    wgs_lat, wgs_lng = 30.5728, 104.0668
    r = client_a.post(
        '/api/media',
        files={'file': ('1000215561.jpg', jpg, 'image/jpeg')},
        data={'gps_lat': str(wgs_lat), 'gps_lng': str(wgs_lng)},
    )
    assert r.status_code == 200, r.text
    mid = r.json()['id']
    rec_id = None
    try:
        with db.connect() as c:
            row = c.execute(
                'SELECT taken_at,gps_lat,gps_lng,gps_source,exif_scanned FROM media WHERE id=?',
                (mid,),
            ).fetchone()
        assert row['taken_at'] is not None
        assert row['gps_lat'] == pytest.approx(wgs_lat, abs=1e-6)
        assert row['gps_lng'] == pytest.approx(wgs_lng, abs=1e-6)
        assert row['gps_source'] == 'mediastore'
        assert row['exif_scanned'] == 1

        rec = client_a.post(
            '/api/records',
            json={
                'kind': 'post',
                'body': {'content': '', 'media': [mid], 'album_only': True},
                'client_id': f'gps-294-{mid}',
            },
        )
        assert rec.status_code == 200, rec.text
        rec_id = rec.json()['id']

        mp = client_a.get('/api/photos/map?zoom=16')
        assert mp.status_code == 200, mp.text
        body = mp.json()
        assert body['coord_sys'] == 'gcj02'
        exp_lat, exp_lng = exif_meta.wgs84_to_gcj02(wgs_lat, wgs_lng)
        matched = [
            cl for cl in body['clusters']
            if abs(cl['lat'] - exp_lat) < 1e-4 and abs(cl['lng'] - exp_lng) < 1e-4
        ]
        assert matched, f'地图接口未找到预期的 GCJ-02 点: {body}'
    finally:
        _cleanup_media(mid, rec_id)


@pytest.mark.parametrize('payload', [
    {},
    {'gps_lat': '31.2304'},
    {'gps_lng': '121.4737'},
    {'gps_lat': '0', 'gps_lng': '0'},
    {'gps_lat': '91.0', 'gps_lng': '121.4737'},
    {'gps_lat': '31.2304', 'gps_lng': '181.0'},
    {'gps_lat': 'bad', 'gps_lng': '121.4737'},
])
def test_branch3_invalid_or_missing_gps_never_blocks_upload(client_a, payload):
    """分支 3：无 EXIF 且端侧坐标缺失/单边/(0,0)/越界/非数字 → 一律 200 上传成功且三列 NULL。"""
    _clear_upload_rate_limit()
    jpg = _make_jpeg_bytes()
    r = client_a.post(
        '/api/media',
        files={'file': ('nogps.jpg', jpg, 'image/jpeg')},
        data=payload,
    )
    assert r.status_code == 200, r.text
    mid = r.json()['id']
    try:
        with db.connect() as c:
            row = c.execute(
                'SELECT gps_lat,gps_lng,gps_source FROM media WHERE id=?', (mid,)
            ).fetchone()
        assert row['gps_lat'] is None
        assert row['gps_lng'] is None
        assert row['gps_source'] is None
    finally:
        _cleanup_media(mid)


def test_non_image_ignores_client_gps(client_a):
    """附加：音频/视频即便附带合法坐标也不落 gps_* 与 gps_source。"""
    _clear_upload_rate_limit()
    # 构造极简合法 ID3/MP3 头部通过魔数校验
    mp3_bytes = b'ID3\x03\x00\x00\x00\x00\x00\x00' + b'\xff\xfb\x90\x00' + b'\x00' * 32
    r = client_a.post(
        '/api/media',
        files={'file': ('a.mp3', mp3_bytes, 'audio/mpeg')},
        data={'gps_lat': '31.2304', 'gps_lng': '121.4737'},
    )
    assert r.status_code == 200, r.text
    mid = r.json()['id']
    try:
        with db.connect() as c:
            row = c.execute(
                'SELECT gps_lat,gps_lng,gps_source FROM media WHERE id=?', (mid,)
            ).fetchone()
        assert row['gps_lat'] is None
        assert row['gps_lng'] is None
        assert row['gps_source'] is None
    finally:
        _cleanup_media(mid)


def test_backfill_rescan_preserves_mediastore_coordinates(client_a):
    """附加：worker._backfill_one_exif 与 manage_exif.run_backfill_exif 重扫 mediastore 行不抹空坐标。"""
    _clear_upload_rate_limit()
    jpg = _make_jpeg_bytes(zero_gps=True)
    r = client_a.post(
        '/api/media',
        files={'file': ('keep_ms.jpg', jpg, 'image/jpeg')},
        data={'gps_lat': '30.5728', 'gps_lng': '104.0668'},
    )
    assert r.status_code == 200, r.text
    mid = r.json()['id']
    try:
        with db.connect() as c:
            row = dict(c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone())
        # 1) worker 重扫无 GPS 原图 → 必须保留 mediastore 坐标与 source
        worker._backfill_one_exif(row)
        with db.connect() as c:
            after_w = c.execute(
                'SELECT gps_lat,gps_lng,gps_source,exif_scanned FROM media WHERE id=?', (mid,)
            ).fetchone()
        assert after_w['gps_lat'] == pytest.approx(30.5728, abs=1e-6)
        assert after_w['gps_lng'] == pytest.approx(104.0668, abs=1e-6)
        assert after_w['gps_source'] == 'mediastore'
        assert after_w['exif_scanned'] == 1

        # 2) manage_exif 重扫（将该行重置为 exif_scanned=0 模拟重试）→ 仍保留 mediastore 坐标
        with db.connect() as c:
            c.execute('UPDATE media SET exif_scanned=0 WHERE id=?', (mid,))
        manage_exif.run_backfill_exif(batch=50, retry_failed=True, report_path='')
        with db.connect() as c:
            after_m = c.execute(
                'SELECT gps_lat,gps_lng,gps_source,exif_scanned FROM media WHERE id=?', (mid,)
            ).fetchone()
        assert after_m['gps_lat'] == pytest.approx(30.5728, abs=1e-6)
        assert after_m['gps_lng'] == pytest.approx(104.0668, abs=1e-6)
        assert after_m['gps_source'] == 'mediastore'
        assert after_m['exif_scanned'] == 1

        # 3) 若磁盘文件被替换为真 EXIF GPS 图再重扫 → 升格为 exif 坐标与 gps_source='exif'
        fpath = db.media_dir(row['zone'], row['mime'], row['created']) / (mid + row['ext'])
        fpath.write_bytes(_make_jpeg_bytes(exif_lat=31.2304, exif_lng=121.4737))
        worker._backfill_one_exif(row)
        with db.connect() as c:
            after_ex = c.execute(
                'SELECT gps_lat,gps_lng,gps_source FROM media WHERE id=?', (mid,)
            ).fetchone()
        assert after_ex['gps_lat'] == pytest.approx(31.2304, abs=1e-4)
        assert after_ex['gps_lng'] == pytest.approx(121.4737, abs=1e-4)
        assert after_ex['gps_source'] == 'exif'
    finally:
        _cleanup_media(mid)
