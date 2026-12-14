import pytest

BASE = {'title': '青海湖', 'date': '2027-04-01', 'days': 3, 'budget': 100000,
        'entries': [{'type': 'stop', 'name': '西海镇', 'time': '09:00', 'day': 2},
                    {'type': 'pack', 'name': '防晒霜'},
                    {'type': 'cost', 'name': '午餐', 'cents': 3210, 'day': 3}]}


def test_trip_pair_edit_and_stale_write(client_a, client_b):
    data = {'kind': 'trip', 'body': BASE, 'client_id': 'test-trip-1'}
    r = client_a.post('/api/records', json=data)
    assert r.status_code == 200, r.text
    rid = r.json()['id']
    path = '/api/records/' + rid
    assert client_a.post('/api/records', json=data).json()['id'] == rid
    trip = next(t['body'] for t in client_b.get('/api/records?kind=trip').json() if t['id'] == rid)
    assert trip['revision'] == 1 and trip['entries'][2]['cents'] == 3210
    trip['entries'][1]['done'] = True
    payload = {'kind': 'trip', 'body': trip}
    assert client_b.put(path, json=payload).status_code == 200
    assert client_a.put(path, json=payload).status_code == 409
    current = client_a.get(path).json()['body']
    assert current['revision'] == 2 and current['entries'][1]['done']
    assert client_a.delete(path).status_code == 200
    assert client_b.get(path).status_code == 404


@pytest.mark.parametrize('change', [
    {'days': 2}, {'date': '2026-02-30'}, {'budget': -1},
    {'entries': [{'name': '酒店', 'type': 'cost', 'cents': 0}]},
    {'entries': [{'name': '高铁', 'type': 'stop', 'time': '24:80'}]},
])
def test_trip_validation(client_a, change):
    r = client_a.post('/api/records', json={'kind': 'trip', 'body': {**BASE, **change}})
    assert r.status_code == 422


def test_trip_unknown_photo(client_a):
    body = {**BASE, 'entries': [{'type': 'stop', 'name': '日出', 'photo': 'not-visible'}]}
    assert client_a.post('/api/records', json={'kind': 'trip', 'body': body}).status_code == 403
