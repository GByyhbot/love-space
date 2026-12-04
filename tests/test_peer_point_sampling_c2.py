from app import db, peer, peer_agg
from tests.conftest import HEADERS


def test_point_sampling_trigger_and_stationary_freshness(client_a, client_b):
    """C2 点位采样：记录 trigger 触发源；静止保鲜仅刷 latest 不写冗余历史点；道路吸附退役。"""
    # Store 1 real point with trigger='motion'
    ts = 1796200000.0
    r1 = client_a.post('/api/peer/location', headers=HEADERS, json={
        'points': [{
            'id': 'pt-c2-1',
            'ts': ts,
            'lat': 36.741,
            'lng': 101.431,
            'acc': 14.0,
            'trigger': 'sig_motion',
            'provider': 'amap',
        }],
        'latest': {
            'lat': 36.741, 'lng': 101.431, 'acc': 14.0,
            'battery': 88, 'charging': False, 'net': 'cell', 'wifi': '',
        },
    })
    assert r1.status_code == 200 and r1.json()['accepted'] == 1

    # Stationary freshness: points=[] + latest updates updated without creating points
    r2 = client_a.post('/api/peer/location', headers=HEADERS, json={
        'points': [],
        'latest': {
            'lat': 36.741, 'lng': 101.431, 'acc': 18.0,
            'battery': 87, 'charging': False, 'net': 'wifi', 'wifi': 'HomeWiFi',
        },
    })
    assert r2.status_code == 200 and r2.json()['accepted'] == 0

    with db.connect() as c:
        uid = c.execute("SELECT id FROM users WHERE username='lover1'").fetchone()['id']
        row = c.execute('SELECT trigger FROM peer_location_points WHERE id=?', ('pt-c2-1',)).fetchone()
        assert row['trigger'] == 'sig_motion'
        day = peer._space_day(c, ts)
        trk = peer_agg.track_for(c, uid, day, peer.load_policy(c, uid))
        assert trk['snapped'] is False
        assert trk['transport_segments'] == []
        assert trk['points'][0]['trigger'] == 'sig_motion'


def test_collector_state_persists_sample_interval(client_a):
    r = client_a.put('/api/peer/collector-state', headers=HEADERS,
                     json={'expected': True, 'sample_interval_min': 60})
    assert r.status_code == 200, r.text
    assert r.json()['sample_interval_min'] == 60
    r_bad = client_a.put('/api/peer/collector-state', headers=HEADERS,
                         json={'expected': True, 'sample_interval_min': 15})
    assert r_bad.status_code == 422
    # Reset cleanly back to 30m default
    client_a.put('/api/peer/collector-state', headers=HEADERS,
                 json={'expected': False, 'sample_interval_min': 30})



def test_continuous_runs_do_not_join_sparse_points_or_outages():
    rows = [
        {'ts': 100, 'trigger': ''},
        {'ts': 130, 'trigger': ''},
        {'ts': 160, 'trigger': 'timer'},
        {'ts': 190, 'trigger': ''},
        {'ts': 2090, 'trigger': ''},
        {'ts': 2120, 'trigger': ''},
    ]
    assert [[p['ts'] for p in run] for run in peer_agg.continuous_runs(rows)] == [
        [100, 130], [190], [2090, 2120],
    ]


def test_collector_state_switches_only_on_explicit_mode_or_legacy_interval(client_a):
    url = '/api/peer/collector-state'
    rsp = client_a.put(url, headers=HEADERS,
                       json={'expected': True, 'sampling_mode': 'continuous'})
    assert rsp.status_code == 200
    assert rsp.json()['sampling_mode'] == 'continuous'
    rsp = client_a.put(url, headers=HEADERS, json={'expected': True})
    assert rsp.json()['sampling_mode'] == 'continuous'
    rsp = client_a.put(url, headers=HEADERS,
                       json={'expected': True, 'sample_interval_min': 60})
    assert rsp.json()['sampling_mode'] == 'point'
    assert rsp.json()['sample_interval_min'] == 60
