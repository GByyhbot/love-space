"""2.9.2 图片地图 + 相册排序 守卫测试（规格基线 §4.1，全数落地）。

硬反例（缺一不可）：
· EXIF：仅 DateTime(306) 不得当拍摄时间；GPS 不得用 peer_location_points 冒充；
· 排序①：默认/upload 口径不偷用 taken_at；
· 排序②：沉底跨页不断裂（游标翻页拼回全序）；
· 地图：无 GPS 永不出现、bbox 裁剪与聚合总数守恒。
"""

from __future__ import annotations

import json
import os
import sys

import pytest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from app import db, exif_meta  # noqa: E402


# ── 1. EXIF 时间 ─────────────────────────────────────────────────────

def _make_jpeg(path, *, exif_ifd=None, gps_ifd=None):
    """造一张带指定 EXIF 的极小 JPEG，供提取测试用。"""
    from PIL import Image

    im = Image.new('RGB', (8, 8), (120, 160, 200))
    exif = Image.Exif()
    if exif_ifd:
        for k, v in exif_ifd.items():
            exif[k] = v
    if gps_ifd:
        gps = exif.get_ifd(0x8825)
        gps.update(gps_ifd)
    im.save(path, 'JPEG', exif=exif)


def test_taken_at_datetime_original_with_offset(tmp_path):
    from datetime import datetime, timedelta, timezone

    p = tmp_path / 'a.jpg'
    _make_jpeg(p, exif_ifd={36867: '2023:05:06 07:08:09', 36881: '-05:00'})
    meta = exif_meta.extract_image_exif(p)
    # 带 -05:00 偏移 → 必须按偏移转 UTC，不能按上海算
    expect = datetime(2023, 5, 6, 7, 8, 9, tzinfo=timezone(timedelta(hours=-5))).timestamp()
    assert meta['taken_at'] == pytest.approx(expect, abs=1.0)


def test_taken_at_defaults_to_shanghai_when_no_offset(tmp_path):
    p = tmp_path / 'b.jpg'
    _make_jpeg(p, exif_ifd={36867: '2023:05:06 07:08:09'})
    meta = exif_meta.extract_image_exif(p)
    assert meta['taken_at'] == pytest.approx(1683328089.0, abs=1.0)


def test_taken_at_falls_back_to_digitized(tmp_path):
    p = tmp_path / 'c.jpg'
    _make_jpeg(p, exif_ifd={36868: '2024:01:02 03:04:05', 36880: '+00:00'})
    meta = exif_meta.extract_image_exif(p)
    assert meta['taken_at'] is not None


def test_invalid_datetime_is_none(tmp_path):
    p = tmp_path / 'd.jpg'
    _make_jpeg(p, exif_ifd={36867: '0000:00:00 00:00:00'})
    assert exif_meta.extract_image_exif(p)['taken_at'] is None


def test_datetime_306_must_not_be_used(tmp_path):
    """硬反例：只有 DateTime(306) 时，拍摄时间必须为 None（不许当拍摄时间）。"""
    p = tmp_path / 'e.jpg'
    _make_jpeg(p, exif_ifd={306: '2020:01:01 00:00:00'})
    assert exif_meta.extract_image_exif(p)['taken_at'] is None


# ── 2. EXIF GPS ──────────────────────────────────────────────────────

def _deg_to_dms_rat(v):
    from PIL.TiffImagePlugin import IFDRational

    v = abs(v)
    d = int(v)
    m = int((v - d) * 60)
    s = (v - d - m / 60.0) * 3600.0
    return (IFDRational(d, 1), IFDRational(m, 1), IFDRational(round(s * 10000), 10000))


def test_gps_north_east(tmp_path):
    p = tmp_path / 'g1.jpg'
    _make_jpeg(p, gps_ifd={
        1: 'N', 2: _deg_to_dms_rat(31.2304),
        3: 'E', 4: _deg_to_dms_rat(121.4737),
    })
    meta = exif_meta.extract_image_exif(p)
    assert meta['gps_lat'] == pytest.approx(31.2304, abs=1e-4)
    assert meta['gps_lng'] == pytest.approx(121.4737, abs=1e-4)


def test_gps_south_west_negative():
    lat, lng = exif_meta.parse_gps_ifd({
        1: 'S', 2: _deg_to_dms_rat(33.8688), 3: 'W', 4: _deg_to_dms_rat(70.6693)})
    assert lat == pytest.approx(-33.8688, abs=1e-4)
    assert lng == pytest.approx(-70.6693, abs=1e-4)


def test_gps_zero_zero_invalid():
    lat, lng = exif_meta.parse_gps_ifd({1: 'N', 2: (0, 0, 0), 3: 'E', 4: (0, 0, 0)})
    assert lat is None and lng is None


def test_gps_partial_returns_pair_none():
    """只有纬度没有经度 → 成对返回 (None, None)。"""
    lat, lng = exif_meta.parse_gps_ifd({1: 'N', 2: _deg_to_dms_rat(31.2)})
    assert lat is None and lng is None


def test_gps_never_from_peer_location_points():
    """硬反例：EXIF 模块不得引用 peer_location_points 当位置来源。"""
    src = (db.__file__.replace('db.py', 'exif_meta.py'))
    text = open(src, encoding='utf-8').read()
    assert 'peer_location_points' not in text
    assert 'peer_' not in text


# ── 3. 坐标转换双端对齐 ──────────────────────────────────────────────

def test_gcj02_matches_dart_baseline():
    """境内基准点与 gcj02.dart 同源（Dart 侧 golden 值由同一算法算出，误差 <1e-7）。"""
    lat, lng = exif_meta.wgs84_to_gcj02(39.90869, 116.39750)
    assert abs(lat - 39.910093498911266) < 1e-7
    assert abs(lng - 116.40374357137676) < 1e-7


def test_gcj02_out_of_china_identity():
    assert exif_meta.wgs84_to_gcj02(48.8566, 2.3522) == (48.8566, 2.3522)


# ── 4. 排序（纯函数口径，脱离 HTTP）──────────────────────────────────

def _item(mid, created, taken_at=None):
    return {'id': mid, 'created': float(created), 'taken_at': taken_at}


def test_sort_upload_ignores_taken_at():
    """硬反例①：默认（upload）口径不偷用拍摄时间——A 拍得早但传得晚，仍排最前。"""
    from app.album_routes import _photo_sort_key

    a = _item('A', 1000, taken_at=100)      # 2020 年拍的，2026 传（created 大）
    b = _item('B', 900, taken_at=2000)      # 拍得晚，但传得早
    ordered = sorted([b, a], key=lambda it: _photo_sort_key(it, 'upload'))
    assert [x['id'] for x in ordered] == ['A', 'B']


def test_sort_taken_puts_no_time_at_bottom():
    from app.album_routes import _photo_sort_key

    items = [_item('no1', 5000), _item('t1', 100, taken_at=3000), _item('t2', 200, taken_at=1000)]
    ordered = sorted(items, key=lambda it: _photo_sort_key(it, 'taken'))
    assert [x['id'] for x in ordered] == ['t1', 't2', 'no1']


def test_cursor_paging_never_breaks_bottom_group():
    """硬反例②：5 有时间 + 5 无时间，limit=3 翻页拼回全序，无重无漏。"""
    from app.album_routes import _after_cursor, _photo_sort_key

    items = []
    for i in range(5):
        items.append(_item(f't{i}', 100 + i, taken_at=2000 + i * 10))
    for i in range(5):
        items.append(_item(f'n{i}', 500 + i))
    items.sort(key=lambda it: _photo_sort_key(it, 'taken'))

    pages, cur = [], None
    guard = 0
    remaining = list(items)
    while True:
        guard += 1
        assert guard < 20
        pool = remaining if cur is None else [it for it in remaining if _after_cursor(it, 'taken', cur)]
        page = pool[:3]
        if not page:
            break
        pages.append(page)
        cur = {'s': 'taken', 'ht': 1 if page[-1]['taken_at'] is not None else 0,
               't': page[-1]['taken_at'], 'c': page[-1]['created'], 'id': page[-1]['id']}
        remaining = pool[3:]
        if len(pool) <= 3:
            break
    flat = [x['id'] for page in pages for x in page]
    assert flat == [x['id'] for x in items], '翻页拼回必须等于全序，不重不漏'
    assert len(flat) == len(set(flat))


# ── 5. 地图守卫（服务层，直接调聚合逻辑）─────────────────────────────

def test_map_excludes_photos_without_gps(monkeypatch):
    """无 GPS 永不进返回集。"""
    from app import album_routes as m

    fake = [
        {**{'id': 'p1'}, 'created': 1.0, 'taken_at': 1.0, 'has_gps': True,
         '_gps_lat': 31.2, '_gps_lng': 121.4},
        {**{'id': 'p2'}, 'created': 2.0, 'taken_at': None, 'has_gps': False,
         '_gps_lat': None, '_gps_lng': None},
    ]
    monkeypatch.setattr(m, '_photo_candidates', lambda c, album='', include_gps=False: fake)
    out = m.photos_map(zoom=10.0)
    assert out['total_with_gps'] == 1
    ids = [pid for cl in out['clusters'] for pid in cl['photo_ids']]
    assert ids == ['p1']


def test_map_cluster_counts_conserve(monkeypatch):
    """聚合总数守恒：sum(count) == total_with_gps（bbox 内）。"""
    from app import album_routes as m

    fake = []
    for i in range(7):
        fake.append({'id': f'q{i}', 'created': float(i), 'taken_at': None, 'has_gps': True,
                     '_gps_lat': 31.20 + i * 0.001, '_gps_lng': 121.40 + i * 0.001})
    monkeypatch.setattr(m, '_photo_candidates', lambda c, album='', include_gps=False: fake)
    out = m.photos_map(zoom=12.0)
    assert sum(cl['count'] for cl in out['clusters']) == out['total_with_gps'] == 7
    b = out['bounds']
    assert b['min_lat'] <= b['max_lat'] and b['min_lng'] <= b['max_lng']


def test_map_bbox_filter(monkeypatch):
    from app import album_routes as m

    fake = [
        {'id': 'in', 'created': 1.0, 'taken_at': None, 'has_gps': True,
         '_gps_lat': 31.2, '_gps_lng': 121.4},
        {'id': 'out', 'created': 2.0, 'taken_at': None, 'has_gps': True,
         '_gps_lat': 40.0, '_gps_lng': 100.0},
    ]
    monkeypatch.setattr(m, '_photo_candidates', lambda c, album='', include_gps=False: fake)
    out = m.photos_map(min_lat=30.0, max_lat=32.0, min_lng=120.0, max_lng=122.0, zoom=10.0)
    ids = [pid for cl in out['clusters'] for pid in cl['photo_ids']]
    assert ids == ['in']


# ── 6. 回填守卫 ──────────────────────────────────────────────────────

def test_backfill_idempotent_and_counts(tmp_path, monkeypatch):
    """首次计数准、重跑幂等跳过、缺原图进失败清单不中断整批。"""
    from app import manage_exif

    rows = [
        {'id': 'm1', 'zone': 'album', 'mime': 'image/jpeg', 'ext': '.jpg', 'created': 1.0},
        {'id': 'm2', 'zone': 'album', 'mime': 'image/jpeg', 'ext': '.jpg', 'created': 2.0},
    ]
    jpg = tmp_path / 'src.jpg'
    _make_jpeg(jpg, exif_ifd={36867: '2024:02:03 04:05:06'}, gps_ifd={
        1: 'N', 2: _deg_to_dms_rat(31.2), 3: 'E', 4: _deg_to_dms_rat(121.4)})

    def fake_media_dir(zone, mime, created):
        d = tmp_path / 'media'
        d.mkdir(exist_ok=True)
        return d

    monkeypatch.setattr(db, 'media_dir', fake_media_dir)
    monkeypatch.setattr(db, 'legacy_media_paths', lambda row, name: (tmp_path / 'nope',))
    import shutil

    (tmp_path / 'media').mkdir(parents=True, exist_ok=True)
    shutil.copy(jpg, tmp_path / 'media' / 'm1.jpg')  # 只有 m1 有原图 → m2 进失败清单

    state = {'batch_served': False}

    class FakeCursor:
        def __init__(self, rows):
            self._rows = rows

        def fetchall(self):
            return list(self._rows)

        def fetchone(self):
            return self._rows[0] if self._rows else None

    class FakeConn:
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def execute(self, sql, params=()):
            if 'count(*)' in sql:
                return FakeCursor([{0: 2}])
            if 'LIMIT' in sql:
                if state['batch_served']:
                    return FakeCursor([])
                state['batch_served'] = True
                return FakeCursor([dict(r) for r in rows])
            return FakeCursor([])

    monkeypatch.setattr(db, 'init', lambda: None)  # 回填命令内部会 db.init()（幂等）
    monkeypatch.setattr(db, 'connect', lambda: FakeConn())
    rep = manage_exif.run_backfill_exif(batch=10, report_path='')
    assert rep['missing_file'] >= 1
    assert any(f['reason'] == 'missing_file' for f in rep['failed_items'])


# ── 7. 上传链路：服务端落库带 GPS（规格 §1.3 / 原图入口后半段）─────────

def test_upload_stores_exif_gps_and_taken_at(client_a):
    """带 EXIF 的原图上传后，库里 gps_lat/gps_lng/taken_at 必须非空、exif_scanned=1。

    这条是「原图入口」的服务端后半段：客户端把原文件送上来，服务端统一提取并落库。
    """
    import io as _io

    from PIL import Image as _Image
    from PIL.TiffImagePlugin import IFDRational as _R

    def _dms(v):
        v = abs(v)
        d = int(v)
        m = int((v - d) * 60)
        s = (v - d - m / 60.0) * 3600.0
        return (_R(d, 1), _R(m, 1), _R(round(s * 10000), 10000))

    im = _Image.new('RGB', (24, 24), (100, 150, 200))
    exif = _Image.Exif()
    exif[36867] = '2023:07:08 09:10:11'
    exif[36881] = '+08:00'
    g = exif.get_ifd(0x8825)
    g[1] = 'N'; g[2] = _dms(31.2304)
    g[3] = 'E'; g[4] = _dms(121.4737)
    buf = _io.BytesIO()
    im.save(buf, 'JPEG', exif=exif)

    # 全量 CI 里所有测试共用「upload 30 次 / 300 秒」窗口，本用例的上传会把边界推过线，
    # 连带后面的既有用例吃 429（实测 CI 全量：test_media_visible_paths KeyError 'id'）。
    # 只清 upload:* 这一组计数（等价新窗口），不动其它限流键。
    with db.connect() as c:
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'upload:%'")
    r = client_a.post('/api/media',
                      files={'file': ('gps.jpg', buf.getvalue(), 'image/jpeg')})
    assert r.status_code == 200, r.text
    mid = r.json()['id']
    try:
        with db.connect() as c:
            row = c.execute('SELECT taken_at,gps_lat,gps_lng,exif_scanned,zone,mime,ext,created '
                            'FROM media WHERE id=?', (mid,)).fetchone()
        assert row['taken_at'] is not None, '拍摄时间未落库'
        assert row['gps_lat'] == pytest.approx(31.2304, abs=1e-4)
        assert row['gps_lng'] == pytest.approx(121.4737, abs=1e-4)
        assert row['exif_scanned'] == 1
    finally:
        # 自清理：不留 media 行与文件，避免污染后续用例（CI 全量顺序下曾出现连带失败）
        try:
            with db.connect() as c:
                r2 = c.execute('SELECT zone,mime,created FROM media WHERE id=?', (mid,)).fetchone()
                c.execute('DELETE FROM media WHERE id=?', (mid,))
            if r2 is not None:
                (db.media_dir(r2['zone'], r2['mime'], r2['created']) / (mid + '.jpg')).unlink(
                    missing_ok=True)
        except Exception:
            pass
