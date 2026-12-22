from app import exif_meta, album_routes as m


def test_b1_cluster_anchored_to_cover_within_100m(monkeypatch):
    """裁定 2 守卫：各缩放档位下，簇坐标必须锚定在封面照片真实 GCJ-02 坐标（误差 < 100 m）。"""
    sample = [
        # Real-world ~28.7 km pair (Xining downtown vs outer district)
        {'id': 'oldest', 'created': 100.0, 'taken_at': 1000.0, 'has_gps': True,
         '_gps_lat': 36.729259, '_gps_lng': 101.753934},
        {'id': 'newest', 'created': 200.0, 'taken_at': 2000.0, 'has_gps': True,
         '_gps_lat': 36.741181, '_gps_lng': 101.431545},
        # Tight <10m pair near newest
        {'id': 'near_newest', 'created': 150.0, 'taken_at': 1500.0, 'has_gps': True,
         '_gps_lat': 36.741220, '_gps_lng': 101.431590},
        # Distant city (Shanghai)
        {'id': 'shanghai', 'created': 180.0, 'taken_at': 1800.0, 'has_gps': True,
         '_gps_lat': 31.2304, '_gps_lng': 121.4737},
    ]
    gcj_by_id = {
        it['id']: exif_meta.wgs84_to_gcj02(it['_gps_lat'], it['_gps_lng'])
        for it in sample
    }
    monkeypatch.setattr(m, '_photo_candidates', lambda c, album='', include_gps=False: sample)

    for z in (4.0, 8.0, 10.0, 12.0, 16.0):
        out = m.photos_map(zoom=z)
        assert out['coord_sys'] == 'gcj02'
        assert out['total_with_gps'] == 4
        assert sum(cl['count'] for cl in out['clusters']) == 4
        for cl in out['clusters']:
            cover_lat, cover_lng = gcj_by_id[cl['cover_id']]
            err_m = m._haversine_m(cl['lat'], cl['lng'], cover_lat, cover_lng)
            assert err_m < 100.0, f'zoom={z} cluster {cl["id"]} offset {err_m:.1f}m >= 100m'

    # Finer granularity splits 28.7km pair at city/district zoom (>=10)
    out_city = m.photos_map(zoom=10.0)
    assert len(out_city['clusters']) == 3
    ids_per_cluster = {frozenset(cl['photo_ids']) for cl in out_city['clusters']}
    assert frozenset(['oldest']) in ids_per_cluster
    assert frozenset(['newest', 'near_newest']) in ids_per_cluster


def test_b1_gcj02_bbox_filters_after_conversion(monkeypatch):
    """GCJ-02 视口 bbox 直接过滤转换后坐标，避免 WGS-84 边缘偏移漏点。"""
    wgs_lat, wgs_lng = 31.2304, 121.4737
    gcj_lat, gcj_lng = exif_meta.wgs84_to_gcj02(wgs_lat, wgs_lng)
    # Construct a tight GCJ-02 box around the converted coordinate that excludes raw WGS-84
    min_lat = (wgs_lat + gcj_lat) / 2.0 if gcj_lat > wgs_lat else gcj_lat - 0.001
    max_lat = gcj_lat + 0.001
    min_lng = (wgs_lng + gcj_lng) / 2.0 if gcj_lng > wgs_lng else gcj_lng - 0.001
    max_lng = gcj_lng + 0.001

    sample = [
        {'id': 'sh1', 'created': 1.0, 'taken_at': 10.0, 'has_gps': True,
         '_gps_lat': wgs_lat, '_gps_lng': wgs_lng},
    ]
    monkeypatch.setattr(m, '_photo_candidates', lambda c, album='', include_gps=False: sample)
    out = m.photos_map(min_lat=min_lat, max_lat=max_lat, min_lng=min_lng, max_lng=max_lng, zoom=12.0)
    assert out['total_with_gps'] == 1
    assert out['clusters'][0]['cover_id'] == 'sh1'
