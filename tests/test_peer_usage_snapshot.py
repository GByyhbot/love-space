import datetime as dt
from zoneinfo import ZoneInfo

from app import db, peer, peer_agg
from tests.conftest import HEADERS


def _day_start(day: str, tz_name: str = 'Asia/Shanghai') -> float:
    return dt.datetime.strptime(day, '%Y-%m-%d').replace(
        tzinfo=ZoneInfo(tz_name)).timestamp()


def test_usage_snapshot_idempotent_monotonic_and_max_unlocks(client_a, client_b):
    day = '2026-10-15'
    s0 = _day_start(day)
    snap_v1 = {
        'day': day,
        'snapshot_end': s0 + 3600.0,
        'screen_sec': 600,
        'unlocks': 5,
        'folded_count': 1,
        'screen_windows': [[s0 + 100.0, s0 + 700.0]],
        'apps': [
            {'pkg': 'com.wechat', 'app': '微信', 'sec': 400, 'masked': False},
            {'pkg': 'masked.other', 'app': '其他应用', 'sec': 100, 'masked': True},
        ],
        'sessions': [
            {'pkg': 'com.wechat', 'app': '微信', 'start': s0 + 100.0, 'end': s0 + 500.0, 'dur': 400, 'masked': False},
            {'pkg': 'masked.other', 'app': '其他应用', 'start': s0 + 550.0, 'end': s0 + 650.0, 'dur': 100, 'masked': True},
        ],
    }

    r1 = client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json=snap_v1)
    assert r1.status_code == 200, r1.text
    assert r1.json()['updated'] is True

    # Repeat identical upload -> idempotent (not doubled)
    r2 = client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json=snap_v1)
    assert r2.status_code == 200
    d1 = client_a.get('/api/peer/usage-daily', params={'date': day}).json()['mine']
    assert d1['screen_sec'] == 600
    assert d1['unlocks'] == 5
    assert d1['top_apps'][0] == {'app': '微信', 'sec': 400}

    # Older snapshot_end rejected (monotonic non-regression)
    older = {**snap_v1, 'snapshot_end': s0 + 1800.0, 'screen_sec': 120, 'unlocks': 1}
    r_old = client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json=older)
    assert r_old.status_code == 200
    assert r_old.json()['updated'] is False
    d_after_old = client_a.get('/api/peer/usage-daily', params={'date': day}).json()['mine']
    assert d_after_old['screen_sec'] == 600

    # Higher unlocks already in peer_usage_daily is preserved via MAX
    with db.connect() as c:
        uid = c.execute("SELECT id FROM users WHERE username='lover1'").fetchone()['id']
        c.execute('UPDATE peer_usage_daily SET unlocks=9 WHERE user=? AND day=?', (uid, day))
    newer = {**snap_v1, 'snapshot_end': s0 + 4000.0, 'unlocks': 7}
    r_new = client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json=newer)
    assert r_new.status_code == 200 and r_new.json()['updated'] is True
    d_max = client_a.get('/api/peer/usage-daily', params={'date': day}).json()['mine']
    assert d_max['unlocks'] == 9


def test_usage_snapshot_two_layer_tail_stitch_no_double_count(client_a, client_b):
    day = '2026-10-16'
    s0 = _day_start(day)
    snap_end = s0 + 3600.0

    with db.connect() as c:
        uid = c.execute("SELECT id FROM users WHERE username='lover1'").fetchone()['id']
        pol = peer.load_policy(c, uid)
        # Seed authoritative snapshot up to snap_end (600s total)
        peer.save_usage_snapshot(c, uid, peer.validate_usage_snapshot({
            'day': day,
            'snapshot_end': snap_end,
            'screen_sec': 600,
            'unlocks': 4,
            'screen_windows': [[s0 + 100.0, s0 + 700.0]],
            'apps': [{'pkg': 'com.a', 'app': 'AppA', 'sec': 500, 'masked': False}],
            'sessions': [{'pkg': 'com.a', 'app': 'AppA', 'start': s0 + 100.0, 'end': s0 + 600.0, 'dur': 500, 'masked': False}],
        }), pol, now=snap_end)
        # Historical peer_event INSIDE [s0, snap_end] must NOT double-count
        peer.create_state_event(c, uid, kind='state.screen',
                                payload={'on': False, 'session_sec': 500},
                                client_id='dup-in-snap', ts=s0 + 650.0)
        # Real-time tail event strictly AFTER snap_end (200s window)
        peer.create_state_event(c, uid, kind='state.screen',
                                payload={'on': False, 'session_sec': 200},
                                client_id='tail-screen', ts=snap_end + 500.0)
        peer.create_state_event(c, uid, kind='usage.session',
                                payload={'pkg': 'com.b', 'app': 'AppB', 'start': snap_end + 300.0, 'end': snap_end + 480.0, 'dur': 180, 'masked': False},
                                client_id='tail-sess', ts=snap_end + 480.0)

        led = peer_agg.reconcile_usage_day(c, uid, day, pol, now=snap_end + 600.0)
        assert led['screen_sec'] == 800  # 600 snapshot + 200 tail, dup-in-snap ignored
        assert {x['app']: x['sec'] for x in led['top_apps']} == {'AppA': 500, 'AppB': 180}

        # Fallback path without snapshot on another day remains intact
        other_day = '2026-10-17'
        s1 = _day_start(other_day)
        peer.create_state_event(c, uid, kind='state.screen',
                                payload={'on': False, 'session_sec': 300},
                                client_id='legacy-s1', ts=s1 + 900.0)
        led_legacy = peer_agg.reconcile_usage_day(c, uid, other_day, pol, now=s1 + 1200.0)
        assert led_legacy['screen_sec'] == 300


def test_usage_snapshot_policy_and_masking_guards(client_a, client_b):
    day = '2026-10-18'
    s0 = _day_start(day)

    # Second masking violation -> 422
    bad_mask = {
        'day': day,
        'snapshot_end': s0 + 100.0,
        'screen_sec': 60,
        'apps': [{'pkg': 'com.secret.real', 'app': 'Bank', 'sec': 60, 'masked': True}],
        'sessions': [],
    }
    r_bad = client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json=bad_mask)
    assert r_bad.status_code == 422

    try:
        # app_level='off' strips apps & sessions while keeping screen_sec
        r_pol = client_a.put('/api/peer/settings', headers=HEADERS, json={
            'policy': {
                'global_off': False, 'paused_until': None,
                'location_level': 'exact', 'usage_level': 'full',
                'app_level': 'off', 'network_level': 'ssid',
                'battery': True, 'battery_alert': True,
                'sensitive_pkgs': [], 'fold_short': True,
            },
        })
        assert r_pol.status_code == 200, r_pol.text
        ok_snap = {
            'day': day,
            'snapshot_end': s0 + 500.0,
            'screen_sec': 240,
            'unlocks': 3,
            'screen_windows': [[s0 + 100.0, s0 + 340.0]],
            'apps': [{'pkg': 'com.a', 'app': 'AppA', 'sec': 200, 'masked': False}],
            'sessions': [{'pkg': 'com.a', 'app': 'AppA', 'start': s0 + 100.0, 'end': s0 + 300.0, 'dur': 200, 'masked': False}],
        }
        assert client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json=ok_snap).status_code == 200
        daily = client_a.get('/api/peer/usage-daily', params={'date': day}).json()['mine']
        assert daily['screen_sec'] == 240
        assert 'top_apps' not in daily

        # usage_level='off' -> 422
        assert client_a.put('/api/peer/settings', headers=HEADERS, json={
            'policy': {
                'global_off': False, 'paused_until': None,
                'location_level': 'exact', 'usage_level': 'off',
                'app_level': 'stream', 'network_level': 'ssid',
                'battery': True, 'battery_alert': True,
                'sensitive_pkgs': [], 'fold_short': True,
            },
        }).status_code == 200
        r_off = client_a.post('/api/peer/usage-snapshot', headers=HEADERS, json={**ok_snap, 'snapshot_end': s0 + 600.0})
        assert r_off.status_code == 422
    finally:
        client_a.put('/api/peer/settings', headers=HEADERS, json={
            'policy': {
                'global_off': False, 'paused_until': None,
                'location_level': 'exact', 'usage_level': 'full',
                'app_level': 'stream', 'network_level': 'ssid',
                'battery': True, 'battery_alert': True,
                'sensitive_pkgs': [], 'fold_short': True,
            },
        })
