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

def test_trip_coordinates(client_a):
    stop = dict(type='stop', name='海边', lat=36.5)
    payload = {'kind': 'trip', 'body': {**BASE, 'entries': [stop]}}
    for lng in [None, 181, -200]:
        stop['lng'] = lng
        assert client_a.post('/api/records', json=payload).status_code == 422
    stop['lng'] = 100.2
    result = client_a.post('/api/records', json=payload).json()
    assert result['body']['entries'][0]['lat'] == 36.5
    client_a.delete('/api/records/' + result['id'])


def test_trip_assistance(client_a, monkeypatch):
    import httpx
    import json
    import app.trips as trips

    query = {'destination': '青海湖', 'days': 1}
    monkeypatch.delenv('TRIP_AI_KEY', raising=False)
    assert client_a.post('/api/trips/plan', json=query).status_code == 503
    for key, value in dict(TRIP_AI_URL='https://model.invalid/chat/completions', TRIP_AI_MODEL='m',
                           TRIP_AI_KEY='secret', AMAP_WEB_KEY='secret').items():
        monkeypatch.setenv(key, value)
    stop = dict(day=1, name='海边', time='10:00', photo='foreign', done=True, cents=100)

    async def model(self, url, **kw):
        assert set(json.loads(kw['json']['messages'][1]['content'])) == {'destination', 'days', 'preference'}
        content = json.dumps({'stops': [stop]})
        return httpx.Response(200, request=httpx.Request('POST', url),
                              json={'choices': [{'message': {'content': content}}]})

    async def search(self, request):
        assert request.url.params['keywords'] == '海边'
        return httpx.Response(200, json={'status': '1', 'pois': [{'name': '海边', 'location': '100.2,36.5'}]})

    monkeypatch.setattr(trips.httpx.AsyncClient, 'post', model)
    monkeypatch.setattr(trips.httpx.AsyncHTTPTransport, 'handle_async_request', search)
    entry = client_a.post('/api/trips/plan', json=query).json()['stops'][0]
    assert entry['name'] == '海边' and not entry['done'] and not entry['photo'] and not entry['cents']
    stop['day'] = 2
    assert client_a.post('/api/trips/plan', json=query).status_code == 502
    result = client_a.post('/api/trips/places', json={'keyword': '海边'}).json()['places'][0]
    assert result['lat'] == 36.5 and result['lng'] == 100.2
