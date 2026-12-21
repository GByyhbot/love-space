import httpx
import pytest
from fastapi import HTTPException

from app.trips import clean_trip


def sample():
    return dict(title='杭州', date='2027-05-01', days=3, entries=[
        dict(type='stop', name='西湖', uid='a', visit=dict(estimate=5000), leg=dict(mode='骑行')),
        dict(type='cost', name='车费', target='a', transit=True, cents=2000, refund=500)])


def test_upgrade_and_votes():
    body = sample()
    body['entries'].append(dict(type='stop', name='旧地点'))
    old = clean_trip(body, None)
    old['confirmed'] = ['u']
    uid = old['entries'][-1]['uid']
    old['entries'][0].update(diary='雨', arrived='10:00')
    saved = clean_trip(old, old)
    assert saved['entries'][-1]['uid'] == uid and saved['confirmed'] == ['u']
    assert clean_trip(dict(saved, journey={'mode': '步行'}), saved)['confirmed'] == []
    assert clean_trip(dict(saved, entries=[dict(saved['entries'][0], arrived='11:00'),
                                           *saved['entries'][1:]]), saved)['confirmed'] == ['u']


@pytest.mark.parametrize('idx,change', [
    (0, dict(leg={'minutes': -1})), (0, dict(visit={'estimate': True})),
    (0, dict(visit={'kind': '住宿', 'nights': 3})), (0, dict(visit={'deadline': '2027-02-30 00:00'})),
    (1, dict(target='absent')), (1, dict(uid='a')), (1, dict(refund=2001)),
    (1, dict(visit={})), (0, dict(arrived='25:04')), (0, dict(receipt='x'))])
def test_invalid(idx, change):
    body = sample()
    body['entries'][idx].update(change)
    with pytest.raises(HTTPException) as exc:
        clean_trip(body, None)
    assert exc.value.status_code == 422


def test_roundtrip(client_a, client_b):
    body = dict(sample(), journey={'daily': {'2': '地铁'}})
    r = client_a.post('/api/records', json={'kind': 'trip', 'body': body}).json()
    path = '/api/records/' + r['id']
    saved = client_b.get(path).json()['body']
    assert saved['journey']['daily']['2'] == '地铁'
    saved['entries'][1]['receipt'] = 'not-visible'
    assert client_b.put(path, json={'kind': 'trip', 'body': saved}).status_code == 403
    assert client_a.delete(path).status_code == 200


def test_maps(client_a, monkeypatch):
    monkeypatch.setenv('AMAP_WEB_KEY', 'test-password')
    point = {'lat': 30, 'lng': 120}
    body = dict(mode='步行', origin=point, destination=dict(point, lat=31))
    route = '/api/trips/road'
    assert client_a.post(route, json=dict(body, mode='飞机')).status_code == 422

    async def fake(self, req):
        assert req.url.host == 'restapi.amap.com'
        if 'weatherInfo' in req.url.path:
            day = dict(date='2027-01-01', dayweather='晴', nightweather='阴', daytemp='18', nighttemp='5')
            return httpx.Response(200, json=dict(status='1', forecasts=[dict(city='杭州', casts=[day])]))
        if 'walking' not in req.url.path:
            return httpx.Response(200, json=dict(status=1, route={'paths': []}))
        path = dict(distance='111000', cost={'duration': '1000'}, steps=[
            dict(polyline='120,30;120,30.5'), dict(polyline='120,30.5;120,31')])
        return httpx.Response(200, json=dict(status=1, route=dict(paths=[path])))
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', fake)
    r = client_a.post(route, json=body)
    assert len(r.json()['points']) == 3 and r.json()['seconds'] == 1000
    assert client_a.post('/api/trips/weather', json={'city': '330100'}).json()['city'] == '杭州'
    r = client_a.post(route, json=dict(body, mode='骑行'))
    assert r.status_code == 502 and 'test-password' not in r.text


def test_ai_suggestions_are_not_payments():
    import json
    from app.trips import _parse_stops
    raw = dict(day=1, time='9:00', name='西湖', stay=90, estimate_cents=3200,
               minutes=12, mode='骑行', cents=999, receipt='private', booking='已订')
    row = _parse_stops(json.dumps([raw]), 1)['stops'][0]
    assert row['visit']['estimate'] == 3200 and row['visit']['source'] == 'AI'
    assert row['leg']['mode'] == '骑行' and row['leg']['minutes'] == 12
    assert not row['cents'] and not row.get('receipt') and row['visit']['booking'] == '无'
    raw.update(mode='unknown', stay=True, estimate_cents=-1)
    row = _parse_stops(json.dumps([raw]), 1)['stops'][0]
    assert row['visit']['estimate'] is None and row['visit']['stay'] == 0


def test_long_trip_roundtrip_and_partial_edits():
    rows = [dict(type='stop', uid=f'p{i}', name=f'行程{i}', day=i % 366 + 1,
                 visit=dict(source='AI', stay=60, estimate=1800), leg=dict(mode='自驾', minutes=30))
            for i in range(1800)]
    rows.extend(dict(type='cost', name='支付', target=f'p{i}', cents=2400) for i in range(700))
    saved = clean_trip(dict(title='跨年旅行', date='2028-01-01', days=366, entries=rows), None)
    assert clean_trip(saved, saved)['entries'] == saved['entries']
    with pytest.raises(HTTPException) as err:
        clean_trip(dict(saved, entries=rows + [dict(type='pack', name='证件')]), saved)
    assert err.value.status_code == 422


def test_actual_changes_keep_confirmation_and_reject_stale_updates():
    saved = clean_trip(sample(), None)
    saved = clean_trip(dict(confirm=True, revision=saved['revision']), saved, 'a')
    stop, payment = saved['entries']
    actual = dict(saved, entries=[dict(stop, arrived='11:00', done=True, diary='晴'),
                                  dict(payment, refund=800)])
    current = clean_trip(actual, saved)
    assert current['confirmed'] == ['a']
    with pytest.raises(HTTPException) as err:
        clean_trip(actual, current)
    assert err.value.status_code == 409
    edit = dict(current, entries=[dict(current['entries'][0], leg=dict(mode='步行')), current['entries'][1]])
    assert clean_trip(edit, current)['confirmed'] == []
