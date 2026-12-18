"""2.8.7 道路吸附 + 交通方式分档单测（完全离线、无 Key 可跑）。"""

from __future__ import annotations

import datetime as dt
import json
import math
import time
from pathlib import Path

import httpx
import pytest

from app import db, main, peer, peer_agg, track_snap
from fastapi.testclient import TestClient

HEADERS = {'X-Love-Space': '1'}
FIXTURES = Path(__file__).resolve().parent / 'fixtures'


def _offset(lat: float, lng: float, dn_m: float, de_m: float) -> tuple[float, float]:
    dlat = dn_m / 111320.0
    dlng = de_m / (111320.0 * math.cos(math.radians(lat)))
    return round(lat + dlat, 6), round(lng + dlng, 6)


def _uid(client: TestClient) -> str:
    return client.get('/api/me', headers=HEADERS).json()['user']['id']


def _today(c) -> str:
    return dt.datetime.now(peer_agg.space_tz(c)).strftime('%Y-%m-%d')


def _publish(client: TestClient, pts: list[dict]) -> None:
    r = client.post('/api/peer/location', headers=HEADERS, json={'points': pts})
    assert r.status_code == 200, r.text


@pytest.fixture(autouse=True)
def _clean_snap_state(monkeypatch):
    track_snap.reset_runtime_state()
    monkeypatch.delenv('AMAP_WEB_KEY', raising=False)
    yield
    track_snap.reset_runtime_state()


def test_prune_spur_fixture_bidirectional_and_rule_a():
    spur_doc = json.loads((FIXTURES / 'grasp_spur_287.json').read_text(encoding='utf-8'))
    raw = spur_doc['raw']
    snapped = spur_doc['snapped_rel']

    pre_len = track_snap.polyline_distance_m(snapped)
    assert abs(pre_len - 11592.4) < 1.0

    # Positive (Rule C): both spurious branches pruned, drop within [500, 800] m, total ~10852 m
    pruned_c, details_c = track_snap.prune_snapped_spurs(snapped, raw)
    post_len_c = track_snap.polyline_distance_m(pruned_c)
    drop_c = pre_len - post_len_c
    assert len(details_c) == 2
    assert 500.0 <= drop_c <= 800.0
    assert abs(post_len_c - 10852.4) < 5.0
    # Endpoints anchored within 50 m of raw endpoints
    assert math.hypot(pruned_c[0]['x'] - raw[0]['x'], pruned_c[0]['y'] - raw[0]['y']) <= 50.0
    assert math.hypot(pruned_c[-1]['x'] - raw[-1]['x'], pruned_c[-1]['y'] - raw[-1]['y']) <= 50.0
    # No remaining sub-segment with gap <= 30 m and path_len >= 500 m
    n = len(pruned_c)
    cum = [0.0] * n
    for k in range(1, n):
        cum[k] = cum[k - 1] + math.hypot(
            pruned_c[k]['x'] - pruned_c[k - 1]['x'],
            pruned_c[k]['y'] - pruned_c[k - 1]['y'],
        )
    for i in range(n - 2):
        for j in range(i + 2, n):
            gap = math.hypot(pruned_c[j]['x'] - pruned_c[i]['x'], pruned_c[j]['y'] - pruned_c[i]['y'])
            assert not (gap <= 30.0 and (cum[j] - cum[i]) >= 500.0)
    # Monotonic timestamps & anchored ends
    assert pruned_c[0]['t'] == raw[0]['t']
    assert pruned_c[-1]['t'] == raw[-1]['t']
    assert all(pruned_c[k]['t'] >= pruned_c[k - 1]['t'] for k in range(1, n))

    # Reverse redline: constant-speed true detour must have 0 points removed
    detour_doc = json.loads((FIXTURES / 'grasp_detour_287.json').read_text(encoding='utf-8'))
    d_pre = track_snap.polyline_distance_m(detour_doc['snapped_rel'])
    d_pruned, d_details = track_snap.prune_snapped_spurs(detour_doc['snapped_rel'], detour_doc['raw'])
    assert d_details == []
    assert len(d_pruned) == len(detour_doc['snapped_rel'])
    assert track_snap.polyline_distance_m(d_pruned) == pytest.approx(d_pre, abs=1e-6)

    # Rule A fallback (no timestamps): prunes <= 700 m spur, preserves 900 m true backtrack
    pruned_a, details_a = track_snap.prune_snapped_spurs(snapped, None)
    assert len(details_a) == 2 and all(d['rule'] == 'A' for d in details_a)
    assert track_snap.polyline_distance_m(pruned_a) == pytest.approx(post_len_c, abs=1.0)

    long_backtrack = [
        {'x': 0.0, 'y': 0.0},
        {'x': 100.0, 'y': 0.0},
        {'x': 100.0, 'y': 450.0},
        {'x': 110.0, 'y': 450.0},
        {'x': 110.0, 'y': 0.0},
        {'x': 300.0, 'y': 0.0},
    ]  # 910 m detour (> 700 m fallback limit), gap = 10 m
    long_kept, long_details = track_snap.prune_snapped_spurs(long_backtrack, None)
    assert long_details == []
    assert len(long_kept) == len(long_backtrack)


def test_chunk_and_stitch_over_500_points(monkeypatch):
    base_lat, base_lng = 31.2304, 121.4737
    pts = []
    for k in range(620):
        la, ln = _offset(base_lat, base_lng, 0.0, k * 15.0)
        pts.append({'ts': 1000.0 + k, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 15.0})

    payload = track_snap.build_grasproad_payload(pts)
    assert len(payload) == 620
    chunks = track_snap.chunk_payload(payload)
    assert [len(ch) for ch in chunks] == [500, 121]
    assert chunks[0][-1]['x'] == chunks[1][0]['x']
    assert chunks[0][-1]['y'] == chunks[1][0]['y']
    assert chunks[1][0]['tm'] == 0

    calls = []

    def fake_call(piece, key, *, timeout_sec=6.0):
        calls.append(len(piece))
        return [{'lat': it['y'], 'lng': it['x']} for it in piece], None

    monkeypatch.setattr(track_snap, 'call_grasproad', fake_call)
    res = track_snap.snap_segment(None, 'u1', '2026-11-28', pts, key='dummy-test-key')
    assert res['snapped'] is True
    assert calls == [500, 121]
    # Overlap stitch point dropped -> still 620 unique points
    assert len(res['points']) == 620


def test_missing_key_timeout_and_auth_cooldown(client_a, client_b, monkeypatch):
    day = '2026-10-01'
    with db.connect() as c:
        start, _ = peer_agg.day_bounds(c, day)
        uid = _uid(client_a)

    lat0, lng0 = 31.2304, 121.4737
    pts = []
    for k in range(10):
        la, ln = _offset(lat0, lng0, 0.0, k * 120.0)
        pts.append({'id': f'c-{k}', 'ts': start + 3600 + k * 10, 'lat': la, 'lng': ln, 'acc': 8.0, 'speed': 12.0})
    _publish(client_a, pts)

    # 1. Missing key -> 0 calls, clean fallback
    called = {'n': 0}

    def fake_timeout(piece, key, *, timeout_sec=6.0):
        called['n'] += 1
        return None, 'TimeoutException'

    monkeypatch.setattr(track_snap, 'call_grasproad', fake_timeout)
    r0 = client_a.get(f'/api/peer/track?date={day}', headers=HEADERS)
    assert r0.status_code == 200
    assert called['n'] == 0
    assert r0.json()['mine']['snapped'] is False

    # 2. Timeout fallback + 5-min segment negative cache
    monkeypatch.setenv('AMAP_WEB_KEY', 'test-key-should-never-leak')
    r1 = client_a.get(f'/api/peer/track?date={day}', headers=HEADERS)
    assert r1.status_code == 200
    body1 = r1.json()['mine']
    assert body1['snapped'] is False
    assert body1['display_distance_m'] == body1['distance_m']
    assert 'test-key-should-never-leak' not in r1.text
    assert called['n'] == 1

    r2 = client_a.get(f'/api/peer/track?date={day}', headers=HEADERS)
    assert r2.status_code == 200
    assert called['n'] == 1, 'segment negative cache should block repeat call within 5 min'

    # 3. Auth error triggers 10-min global cooldown across different segments
    track_snap.reset_runtime_state()
    auth_calls = {'n': 0}

    def fake_auth_fail(piece, key, *, timeout_sec=6.0):
        auth_calls['n'] += 1
        return None, '10001'

    monkeypatch.setattr(track_snap, 'call_grasproad', fake_auth_fail)
    res_a = track_snap.snap_segment(None, uid, day, pts, key='dummy')
    assert res_a['snapped'] is False
    pts_other = [dict(p, lat=p['lat'] + 0.01) for p in pts]
    res_b = track_snap.snap_segment(None, uid, day, pts_other, key='dummy')
    assert res_b['snapped'] is False
    assert auth_calls['n'] == 1, 'global auth cooldown should skip second call'


def test_segment_cache_hit_ongoing_tail_throttle_and_cleanup(client_a, monkeypatch):
    day = '2026-10-02'
    with db.connect() as c:
        start, _ = peer_agg.day_bounds(c, day)
        uid = _uid(client_a)

    monkeypatch.setenv('AMAP_WEB_KEY', 'dummy-key')
    lat0, lng0 = 31.2304, 121.4737
    seg1 = [
        {'id': f's1-{k}', 'ts': start + 3600 + k * 10,
         'lat': _offset(lat0, lng0, 0.0, k * 120.0)[0],
         'lng': _offset(lat0, lng0, 0.0, k * 120.0)[1], 'acc': 8.0, 'speed': 12.0}
        for k in range(10)
    ]
    _publish(client_a, seg1)

    snap_calls = []

    def fake_snap(piece, key, *, timeout_sec=6.0):
        snap_calls.append(len(piece))
        # Return slightly shifted points to verify cache returns snapped path
        return [{'lat': it['y'] + 0.0001, 'lng': it['x']} for it in piece], None

    monkeypatch.setattr(track_snap, 'call_grasproad', fake_snap)

    with db.connect() as c:
        policy = peer.load_policy(c, uid)
        t1 = peer_agg.track_for(c, uid, day, policy)
        assert t1['snapped'] is True
        assert len(snap_calls) == 1
        c.commit()

        # Second call same data -> 0 external calls (cache hit)
        t2 = peer_agg.track_for(c, uid, day, policy)
        assert t2['snapped'] is True
        assert len(snap_calls) == 1
        assert t2['display_points'] == t1['display_points']

    # Add a stay (>80m away from seg1 end) + second car segment later in the day -> seg1 stays cached, only seg2 calls
    stay_mid = [
        {'id': f'st-{k}', 'ts': start + 4200 + k * 150,
         'lat': _offset(lat0, lng0, 150.0, 1080.0)[0],
         'lng': _offset(lat0, lng0, 150.0, 1080.0)[1], 'acc': 8.0, 'speed': 0.0}
        for k in range(4)
    ]
    seg2 = [
        {'id': f's2-{k}', 'ts': start + 5400 + k * 10,
         'lat': _offset(lat0, lng0, 300.0 + k * 120.0, 1080.0)[0],
         'lng': _offset(lat0, lng0, 300.0 + k * 120.0, 1080.0)[1], 'acc': 8.0, 'speed': 12.0}
        for k in range(8)
    ]
    _publish(client_a, stay_mid + seg2)

    with db.connect() as c:
        t3 = peer_agg.track_for(c, uid, day, peer.load_policy(c, uid))
        assert t3['snapped'] is True
        assert len(snap_calls) == 2

    # Ongoing tail throttle (Ruling 3): <180s & <5 new points reuses previous snap + appends raw tail
    track_snap.reset_runtime_state()
    tail_calls = {'n': 0}

    def fake_tail_snap(piece, key, *, timeout_sec=6.0):
        tail_calls['n'] += 1
        return [{'lat': it['y'] + 0.0002, 'lng': it['x']} for it in piece], None

    monkeypatch.setattr(track_snap, 'call_grasproad', fake_tail_snap)
    now_t = start + 3600 + 200
    base_tail = [dict(p) for p in seg1]
    res_t1 = track_snap.snap_segment(None, uid, day, base_tail, is_ongoing_tail=True, key='k', now=now_t)
    assert res_t1['snapped'] is True and tail_calls['n'] == 1

    extra2 = [
        {'ts': start + 3600 + 100, 'lat': _offset(lat0, lng0, 0.0, 1200.0)[0],
         'lng': _offset(lat0, lng0, 0.0, 1200.0)[1], 'acc': 8.0, 'speed': 12.0},
        {'ts': start + 3600 + 110, 'lat': _offset(lat0, lng0, 0.0, 1320.0)[0],
         'lng': _offset(lat0, lng0, 0.0, 1320.0)[1], 'acc': 8.0, 'speed': 12.0},
    ]
    res_t2 = track_snap.snap_segment(
        None, uid, day, base_tail + extra2, is_ongoing_tail=True, key='k', now=now_t + 60.0,
    )
    assert res_t2['snapped'] is True
    assert res_t2.get('throttled') is True
    assert tail_calls['n'] == 1
    assert len(res_t2['points']) == len(res_t1['points']) + 2

    # >=5 new points triggers re-snap
    extra5 = [
        {'ts': start + 3600 + 100 + m * 10, 'lat': _offset(lat0, lng0, 0.0, 1200.0 + m * 120.0)[0],
         'lng': _offset(lat0, lng0, 0.0, 1200.0 + m * 120.0)[1], 'acc': 8.0, 'speed': 12.0}
        for m in range(5)
    ]
    res_t3 = track_snap.snap_segment(
        None, uid, day, base_tail + extra5, is_ongoing_tail=True, key='k', now=now_t + 90.0,
    )
    assert res_t3['snapped'] is True and tail_calls['n'] == 2

    # 15-day cleanup removes expired rows from peer_track_snap_cache
    with db.connect() as c:
        old_ts = time.time() - (peer.POINT_RETENTION_DAYS + 2) * 86400
        c.execute(
            'INSERT OR REPLACE INTO peer_track_snap_cache '
            '(user,day,seg_hash,raw_count,snapped_json,snapped_distance_m,spur_pruned,created) '
            'VALUES (?,?,?,?,?,?,?,?)',
            (uid, '2020-01-01', 'v1:oldrow', 2, '[{"ts":1,"lat":31,"lng":121},{"ts":2,"lat":31,"lng":121}]',
             0.0, 0, old_ts),
        )
        peer.cleanup_expired(c, time.time())
        left = c.execute("SELECT COUNT(*) FROM peer_track_snap_cache WHERE seg_hash='v1:oldrow'").fetchone()[0]
        assert left == 0


def test_street_and_off_zero_external_calls(client_a, monkeypatch):
    day = '2026-10-03'
    with db.connect() as c:
        start, _ = peer_agg.day_bounds(c, day)
        uid = _uid(client_a)

    lat0, lng0 = 31.2304, 121.4737
    pts = [
        {'id': f'p-{k}', 'ts': start + 3600 + k * 10,
         'lat': _offset(lat0, lng0, 0.0, k * 120.0)[0],
         'lng': _offset(lat0, lng0, 0.0, k * 120.0)[1], 'acc': 8.0, 'speed': 12.0}
        for k in range(8)
    ]
    _publish(client_a, pts)
    monkeypatch.setenv('AMAP_WEB_KEY', 'dummy-key')

    ext = {'n': 0}

    def boom(*a, **kw):
        ext['n'] += 1
        raise AssertionError('must never call external grasproad in street/off mode')

    monkeypatch.setattr(track_snap, 'call_grasproad', boom)
    monkeypatch.setattr(track_snap, 'snap_segment', boom)

    with db.connect() as c:
        st = peer_agg.track_for(c, uid, day, {'location_level': 'street'})
        assert st['level'] == 'street'
        assert st['snapped'] is False
        assert st['display_points'] == []
        assert st['transport_segments'] == []
        assert st['display_distance_m'] is None

        off = peer_agg.track_for(c, uid, day, {'location_level': 'off'})
        assert off['level'] == 'off'
        assert off['snapped'] is False
        assert off['display_points'] == []
        assert off['transport_segments'] == []
    assert ext['n'] == 0


def test_transport_classification_ruling1_2_and_distance_identity(client_a, monkeypatch):
    day = '2026-10-04'
    with db.connect() as c:
        start, _ = peer_agg.day_bounds(c, day)
        uid = _uid(client_a)

    # Ruling 1 test: many red-light still pairs (<0.5 m/s) + fast moving pairs (>7 m/s) -> still classified as car!
    lat0, lng0 = 31.2304, 121.4737
    mixed = [{'ts': start + 100.0, 'lat': lat0, 'lng': lng0}]
    t = start + 100.0
    de = 0.0
    # 6 still hops (0.1 m/s)
    for _ in range(6):
        t += 10.0
        de += 1.0
        la, ln = _offset(lat0, lng0, 0.0, de)
        mixed.append({'ts': t, 'lat': la, 'lng': ln})
    # 5 fast car hops (12 m/s) -> without still filter, median would be < 0.5; with still filter, median = 12 m/s -> car
    for _ in range(5):
        t += 10.0
        de += 120.0
        la, ln = _offset(lat0, lng0, 0.0, de)
        mixed.append({'ts': t, 'lat': la, 'lng': ln})
    kind_mixed, med_mixed = track_snap.classify_transport(mixed)
    assert kind_mixed == 'car' and med_mixed > 10.0

    # End-to-end Stay 1 -> Walk leg (1.5 m/s) -> Stay 2 -> Bike leg (4 m/s) -> Stay 3 -> Car leg (12 m/s) -> Stay 4
    pts = []
    # Stay 1 around 0m
    for k in range(3):
        la, ln = _offset(lat0, lng0, 0.0, k * 2.0)
        pts.append({'id': f'st1-{k}', 'ts': start + 1000 + k * 200, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 0.0})
    # Walk leg: 5 pts east, 150m/100s = 1.5 m/s
    for k in range(1, 6):
        la, ln = _offset(lat0, lng0, 0.0, k * 100.0)
        pts.append({'id': f'wk-{k}', 'ts': start + 1400 + k * 66.0, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 1.5})
    # Stay 2 around 600m
    for k in range(3):
        la, ln = _offset(lat0, lng0, 0.0, 600.0 + k * 2.0)
        pts.append({'id': f'st2-{k}', 'ts': start + 2000 + k * 200, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 0.0})
    # Bike leg: 5 pts north, 200m/50s = 4.0 m/s
    for k in range(1, 6):
        la, ln = _offset(lat0, lng0, k * 200.0, 600.0)
        pts.append({'id': f'bk-{k}', 'ts': start + 2500 + k * 50.0, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 4.0})
    # Stay 3 around (1100, 600)
    for k in range(3):
        la, ln = _offset(lat0, lng0, 1100.0, 600.0 + k * 2.0)
        pts.append({'id': f'st3-{k}', 'ts': start + 3200 + k * 200, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 0.0})
    # Car leg: 5 pts east, 600m/50s = 12.0 m/s
    for k in range(1, 6):
        la, ln = _offset(lat0, lng0, 1100.0, 600.0 + k * 600.0)
        pts.append({'id': f'cr-{k}', 'ts': start + 3700 + k * 50.0, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 12.0})
    # Stay 4 around (1100, 3700)
    for k in range(3):
        la, ln = _offset(lat0, lng0, 1100.0, 3700.0 + k * 2.0)
        pts.append({'id': f'st4-{k}', 'ts': start + 4200 + k * 200, 'lat': la, 'lng': ln, 'acc': 5.0, 'speed': 0.0})

    _publish(client_a, pts)
    monkeypatch.setenv('AMAP_WEB_KEY', 'dummy')
    snap_reqs = []

    def fake_car_only(piece, key, *, timeout_sec=6.0):
        snap_reqs.append(len(piece))
        # Curve middle points slightly north to make snapped distance > raw distance
        out = []
        for idx, it in enumerate(piece):
            lat_off = 0.001 if 0 < idx < len(piece) - 1 else 0.0
            out.append({'lat': it['y'] + lat_off, 'lng': it['x']})
        return out, None

    monkeypatch.setattr(track_snap, 'call_grasproad', fake_car_only)
    with db.connect() as c:
        res = peer_agg.track_for(c, uid, day, peer.load_policy(c, uid))

    # Ruling 2: only the car leg (1 call) was sent to grasproad
    assert len(snap_reqs) == 1
    assert [s['transport'] for s in res['transport_segments']] == ['walk', 'bike', 'car']
    assert [s['snapped'] for s in res['transport_segments']] == [False, False, True]
    assert res['snapped'] is True
    s_walk, s_bike, s_car = res['transport_segments']
    assert s_car['distance_m'] > s_car['raw_distance_m']
    summary = res['transport_summary']
    assert summary['walk_m'] == s_walk['distance_m']
    assert summary['bike_m'] == s_bike['distance_m']
    assert summary['car_m'] == s_car['distance_m']
    assert round(summary['walk_m'] + summary['bike_m'] + summary['car_m'], 1) == res['display_distance_m']
    # A flat sum would join missing intervals at the ends of each leg.
    distance = sum(peer_agg.total_distance_m(
        res['display_points'][r['start_idx']:r['start_idx'] + r['point_count']])
        for r in res['track_runs'])
    assert distance == pytest.approx(res['display_distance_m'], abs=0.2)
