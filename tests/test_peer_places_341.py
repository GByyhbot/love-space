import pytest

from app import db, peer_agg, peer_home

PATH = '/api/peer/places'
LOCATION = '/api/peer/location'
HOME = {'lat': 31.0, 'lng': 121.0}
WORK = {'lat': 31.01, 'lng': 121.02}


def save(client, kind, **payload):
    response = client.put(PATH, json=dict(kind=kind, **payload))
    assert response.status_code == 200, response.text
    assert 'no-store' in response.headers['cache-control']
    return response.json()


def test_places_are_private_and_independent(client_a, client_b, backup_space):
    assert not save(client_a, 'home', point=HOME)['arrival']
    assert save(client_a, 'work', point=WORK)['home'] == HOME
    assert client_b.get(PATH).json() == dict(home=None, work=None, arrival=False, center=None)
    assert save(client_a, 'arrival', enabled=True)['arrival']
    assert save(client_a, 'arrival', enabled=False)['home'] == HOME
    save(client_a, 'arrival', enabled=True)
    result = save(client_a, 'home', delete=True)
    assert not result['arrival'] and not result['home'] and result['work'] == WORK
    assert client_a.put(PATH, json=dict(kind='arrival', enabled=True)).status_code == 422
    assert not save(client_a, 'work', delete=True)['work']


@pytest.mark.parametrize('point', [None, {}, dict(lat=True, lng=121), dict(lat=0, lng=0),
                                   dict(lat=40, lng=181), dict(lat=91, lng=121)])
def test_invalid_selection_keeps_old_pin(client_a, backup_space, point):
    save(client_a, 'home', point=HOME)
    assert client_a.put(PATH, json=dict(kind='home', point=point)).status_code == 422
    assert client_a.get(PATH).json()['home'] == HOME


def test_upgrade_and_relocation(client_a, backup_space):
    point = dict(HOME, id='legacy-341', ts=db.now(), acc=10, speed=0)
    client_a.post(LOCATION, json={'points': [point]})
    assert client_a.put('/api/peer/home', json={'enabled': True}).status_code == 200
    assert client_a.get(PATH).json()['home'] == HOME
    with db.connect() as c:
        key = c.execute("SELECT key FROM app_state WHERE key LIKE 'peer_home:%'").fetchone()[0]
        user = key.split(':', 1)[1]
        peer_home.save(c, user, dict(HOME, away=True, since=1, last=2))
    assert save(client_a, 'home', point=WORK)['arrival']
    with db.connect() as c:
        state = peer_home.load(c, user)
        assert not state['away'] and 'since' not in state and state['lat'] == WORK['lat']
    client_a.put('/api/peer/settings', json={'policy': {'global_off': True}})
    data = client_a.get(PATH).json()
    assert data['home'] == WORK and not data['arrival']
    assert client_a.put(PATH, json=dict(kind='arrival', enabled=True)).status_code == 422


def test_work_label_only_visible_to_owner(client_a, client_b, backup_space):
    with db.connect() as c:
        start, _ = peer_agg.day_bounds(c, '2026-10-05')
    save(client_a, 'work', point=WORK)
    pts = [dict(WORK, ts=start+i, id=f'work-{i}', speed=0, acc=10) for i in (1, 302)]
    assert client_a.post(LOCATION, json={'points': pts}).json()['accepted'] == 2
    path = '/api/peer/track?date=2026-10-05'
    assert client_a.get(path).json()['mine']['stays'][0]['place_name'] == '单位'
    assert client_b.get(path).json()['peer']['stays'][0]['place_name'] != '单位'


def test_old_latest_and_synthetic_heartbeat(client_a, backup_space):
    now = int(db.now())
    for point in (dict(WORK, ts=now*1000), dict(HOME, ts=now-100)):
        assert client_a.post(LOCATION, json={'latest': point}).status_code == 200
    assert client_a.get(PATH).json()['center'] == WORK
    assert not peer_home.reliable(dict(HOME, id='pl-hb-1', ts=now, acc=5), now)
