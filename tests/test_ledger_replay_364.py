"""移动端丢失首次响应时，以同一个 client_id 重发账单。"""


def test_replayed_ledger_returns_original_receipt(client_a):
    user = client_a.get('/api/me').json()['user']['id']
    payload = {'kind': 'ledger', 'client_id': 'ledger-retry-364',
               'body': {'amount': 3.64, 'scope': 'personal', 'category': '出行'}}
    first = client_a.post('/api/records', json=payload)
    assert first.status_code == 200, first.text
    retry = client_a.post('/api/records', json=payload)
    assert retry.status_code == 200
    receipt = retry.json()
    assert receipt['id'] and receipt['id'] == first.json()['id']
    assert receipt['author'] == user
    assert receipt['kind'] == 'ledger'
    assert receipt['client_id'] == payload['client_id']
    rows = client_a.get('/api/records', params={'kind': 'ledger'}).json()
    assert [r['id'] for r in rows if r['client_id'] == payload['client_id']] == [receipt['id']]
