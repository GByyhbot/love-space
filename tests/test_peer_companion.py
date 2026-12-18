import importlib

import pytest

from app import db, peer_agg

main = importlib.import_module('app.main')
HOME = '/api/peer/home'
LOCATION = '/api/peer/location'


@pytest.fixture(autouse=True)
def clear_peer(client_a):
    def clear():
        with db.connect() as c:
            c.execute("DELETE FROM app_state WHERE key LIKE 'peer_home:%' OR key LIKE 'peer_settings:%'")
            c.execute('DELETE FROM peer_location_points')
            c.execute("DELETE FROM peer_events WHERE type='arrive_place'")
            c.execute("DELETE FROM notices WHERE title LIKE '%自动提醒%'")
    clear()
    yield
    clear()


def point(t, lat=31.0, **extras):
    return dict({'ts': t, 'lat': lat, 'lng': 121.0, 'acc': 10, 'speed': 0,
                 'id': f'companion-{t}'}, **extras)


def test_arrival_requires_departure_and_two_fixes(client_a, client_b, monkeypatch):
    base = int(db.now()) - 150
    monkeypatch.setattr(main, 'now', lambda: base)
    assert client_a.put(HOME, json={'enabled': True}).status_code == 422
    client_a.post(LOCATION, json={'points': [point(base)]})
    assert client_a.put(HOME, json={'enabled': True}).json() == {'enabled': True}
    assert client_b.get(HOME).json() == {'enabled': False}
    monkeypatch.setattr(main, 'now', lambda: base + 150)
    def send(*points):
        assert client_a.post(LOCATION, json={'points': points}).status_code == 200
    def count():
        with db.connect() as c:
            return c.execute("SELECT count(*) FROM notices WHERE title LIKE '%自动提醒%'").fetchone()[0]
    send(point(base + 1, 31.01), point(base + 33, 31.01))
    send(point(base + 35, backfill=True), point(base + 66, acc=90), point(base + 70))
    assert count() == 0
    send(point(base + 102), point(base + 135))
    send(point(base + 102), point(base + 140))
    assert count() == 1
    assert client_a.get(HOME).json() == {'enabled': True}
    client_a.put('/api/peer/settings', json={'policy': {'global_off': True}})
    assert client_a.get(HOME).json() == {'enabled': False}
    assert client_a.put(HOME, json={'enabled': True}).status_code == 422


def test_no_false_stay_across_outage_or_motion():
    assert not peer_agg.cluster_stays([point(1), point(1900)])
    assert not peer_agg.cluster_stays([point(1), point(400, speed=4)])
    assert peer_agg.cluster_stays([point(1), point(901)])[0]['duration_sec'] == 900
    samples = [point(1), point(61, acc=150), point(152, 31.002)]
    assert [len(r) for r in peer_agg.continuous_runs(samples)] == [1, 1]


def test_query_uses_actual_provider_and_rejects_bad_coordinates(client_a):
    with db.connect() as c:
        start, _ = peer_agg.day_bounds(c, '2026-10-05')
    pts = [point(start + 1, acc=80, provider='amap'), point(start + 2, acc=80),
           point(start + 3, 91), point(start + 4, lng=-181), None]
    assert client_a.post(LOCATION, json={'points': pts}).json()['accepted'] == 2
    result = client_a.get('/api/peer/track?date=2026-10-05').json()['mine']
    assert [p['ts'] for p in result['points']] == [start + 1]



@pytest.mark.parametrize('speed,limit', [(3, 90), (1, 150), (None, 150)])
def test_moving_gap_boundaries(speed, limit):
    pts = [point(10, speed=speed), point(10 + limit, 31.002, speed=speed),
           point(11 + 2 * limit, 31.004, speed=speed)]
    assert [len(r) for r in peer_agg.continuous_runs(pts)] == [2, 1]


def test_home_heartbeat_and_explicit_removal(client_a, monkeypatch):
    base = int(db.now()) - 1300
    monkeypatch.setattr(main, 'now', lambda: base)
    client_a.post(LOCATION, json={'points': [point(base)]})
    assert client_a.put(HOME, json={'enabled': True}).status_code == 200
    for offset, lat in [(60, 31.01), (130, 31.01), (190, 31), (1120, 31)]:
        current = base + offset
        monkeypatch.setattr(main, 'now', lambda: current)
        assert client_a.post(LOCATION, json={'points': [point(current, lat)]}).status_code == 200
    with db.connect() as c:
        assert c.execute("SELECT count(*) FROM peer_events WHERE type='arrive_place'").fetchone()[0] == 1
    assert client_a.put(HOME, json={'enabled': False}).json() == {'enabled': False}
    with db.connect() as c:
        assert not c.execute("SELECT 1 FROM app_state WHERE key LIKE 'peer_home:%'").fetchone()
