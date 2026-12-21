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


@pytest.mark.parametrize('base,expected', [
    ('https://model.invalid', 'https://model.invalid/v1/chat/completions'),
    ('https://model.invalid/v1/', 'https://model.invalid/v1/chat/completions'),
    ('https://model.invalid/gateway/v1/?version=1',
     'https://model.invalid/gateway/v1/chat/completions?version=1'),
    ('https://model.invalid/custom/chat/completions?version=1',
     'https://model.invalid/custom/chat/completions?version=1'),
])
def test_trip_ai_single_request(monkeypatch, base, expected):
    import asyncio
    import json
    import httpx
    from app import trips

    monkeypatch.setenv('TRIP_AI_URL', base)
    monkeypatch.setenv('TRIP_AI_MODEL', 'test-model')
    monkeypatch.setenv('TRIP_AI_KEY', 'Bearer secret')
    calls = []

    async def model(self, url, **kw):
        calls.append(url)
        assert kw['headers']['Authorization'] == 'Bearer secret'
        assert not self.follow_redirects
        content = json.dumps({'stops': [
            {'day': '2', 'time': '9：00', 'name': '灵隐寺', 'note': None, 'photo': 'ignored'},
            {'day': 1, 'time': '12:00', 'name': '西湖', 'done': True},
        ]})
        parts = [{'type': 'text', 'text': '<think>规划</think>\n```JSON\n'},
                 {'type': 'text', 'text': content + '\n```'}]
        return httpx.Response(200, json={'choices': [{'message': {'content': parts}}]})

    monkeypatch.setattr(trips.httpx.AsyncClient, 'post', model)
    result = asyncio.run(trips.suggest_trip(trips.TravelPrompt(destination='杭州', days=2)))
    assert calls == [expected]
    a, b = result['stops']
    assert a['day'] == 1
    assert not a['done'] and not b['photo'] and not b['note']
    assert b['time'] == '09:00' and b['day'] == 2


@pytest.mark.parametrize('status,code,hint', [
    (401, 'invalid_api_key', '授权'), (403, '', '权限'),
    (404, 'model_not_found', '模型不可用'), (404, '', '路径'),
    (429, 'insufficient_quota', '额度'), (429, '', '受限'),
    (400, '', '兼容性'), (503, '', '暂时不可用'), (200, 'invalid_api_key', '授权'),
    (302, '', '路径'), (504, '', '超时'),
])
def test_trip_ai_safe_provider_errors(status, code, hint):
    import httpx
    from app import trips
    response = httpx.Response(status, json={'error': {'code': code, 'message': 'private-key'}})
    with pytest.raises(trips.HTTPException) as exc:
        trips._model_content(response)
    assert hint in exc.value.detail and 'private-key' not in exc.value.detail
    assert exc.value.status_code in (502, 504)


@pytest.mark.parametrize('body,hint', [
    ({'choices': []}, '结构'),
    ({'choices': [{'finish_reason': 'length'}]}, '长度'),
    ({'choices': [{'message': {'content': None}}]}, '正文'),
    ({'choices': [{'message': {'refusal': 'private'}}]}, '调整'),
])
def test_trip_ai_incomplete_response(body, hint):
    import httpx
    from app import trips
    with pytest.raises(trips.HTTPException) as exc:
        trips._model_content(httpx.Response(200, json=body))
    assert hint in exc.value.detail


@pytest.mark.parametrize('day,time', [(True, '09:00'), ('-1', '09:00'), (1, '25:00'),
                                      (1, ''), (2, '10:00'), (1, '12:99')])
def test_trip_ai_rejects_invalid_stops(day, time):
    import json
    from app import trips
    with pytest.raises(trips.HTTPException):
        trips._parse_stops(json.dumps([{'name': '西湖', 'day': day, 'time': time}]), 1)


def test_trip_ai_missing_day_and_truncated_results():
    from app import trips
    raw = '[{"day":1,"time":"9:00","name":"西湖"}]'
    assert trips._parse_stops(raw, 1)['stops'][0]['time'] == '09:00'
    with pytest.raises(trips.HTTPException, match='第 2 天'):
        trips._parse_stops(raw, 2)
    with pytest.raises(trips.HTTPException):
        trips._parse_stops(raw[:-1], 1)


@pytest.mark.parametrize('url', ['http://model.invalid', 'https://', 'https://model.invalid/v1/responses',
                                 'https://model.invalid/v1/messages', 'https://user@model.invalid'])
def test_trip_ai_invalid_endpoint(url):
    from app import trips
    with pytest.raises(trips.HTTPException) as exc:
        trips._trip_endpoint(url)
    assert exc.value.status_code == 503


def test_trip_ai_upstream_timeout(monkeypatch):
    import asyncio
    import httpx
    from app import trips
    monkeypatch.setenv('TRIP_AI_URL', 'https://model.invalid/v1')
    monkeypatch.setenv('TRIP_AI_MODEL', 'm')
    monkeypatch.setenv('TRIP_AI_KEY', 'secret')
    calls = []

    async def timeout(*args, **kwargs):
        calls.append(1)
        raise httpx.ReadTimeout('private request')

    monkeypatch.setattr(trips.httpx.AsyncClient, 'post', timeout)
    with pytest.raises(trips.HTTPException) as exc:
        asyncio.run(trips.suggest_trip(trips.TravelPrompt(destination='杭州', days=1)))
    assert calls == [1] and exc.value.status_code == 504
    assert 'private' not in exc.value.detail
