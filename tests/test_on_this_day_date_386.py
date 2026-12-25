"""回归测试（3.8.6）：/api/on-this-day 支持可选跨日期回看参数 date（MM-DD / YYYY-MM-DD / 02-29）。"""
HEADERS = {'X-Love-Space': '1'}


def test_on_this_day_custom_date_and_validation(client_a):
    r_note = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'note',
        'body': {'title': '跨日期回忆', 'content': '测试 06-15', 'date': '2023-06-15'},
    })
    assert r_note.status_code == 200, r_note.text
    rid = r_note.json()['id']

    for param in ('06-15', '2026-06-15'):
        r = client_a.get('/api/on-this-day', params={'date': param})
        assert r.status_code == 200, r.text
        items = [it for g in r.json() for it in g['items']]
        assert any(it['id'] == rid for it in items)

    assert client_a.get('/api/on-this-day', params={'date': '02-29'}).status_code == 200
    assert client_a.get('/api/on-this-day', params={'date': '02-31'}).status_code == 422
    assert client_a.get('/api/on-this-day', params={'date': '13-01'}).status_code == 422
    assert client_a.get('/api/on-this-day', params={'date': 'bad'}).status_code == 422

    client_a.delete(f'/api/records/{rid}', headers=HEADERS)
