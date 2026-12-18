import hashlib


def send(client, blob, offset, chunk, mime='audio/mpeg'):
    return client.post('/api/media/chunk', data={
        'digest': hashlib.sha256(blob).hexdigest(), 'total': len(blob), 'offset': offset,
    }, files={'file': ('track.mp3', chunk, mime)})


def test_chunk_retry_isolated_and_verified(client_a, client_b, backup_space):
    blob = b'ID3' + b'x' * 3000
    assert send(client_a, blob, 0, blob[:512]).json() == {'offset': 512}
    assert send(client_a, blob, 0, blob[:512]).json() == {'offset': 512}
    assert send(client_b, blob, 512, blob[512:]).json() == {'offset': 0}
    done = send(client_a, blob, 512, blob[512:]).json()
    assert done['offset'] == len(blob)
    assert send(client_a, blob, 0, blob[:512]).json()['id'] == done['id']
    assert client_a.get('/media/' + done['id']).content == blob


def test_chunk_corruption_restarts_and_keeps_format_checks(client_a, backup_space):
    blob = b'ID3example'
    assert send(client_a, blob, 0, b'ID3exampLe').status_code == 422
    assert send(client_a, blob, 0, blob[:4]).json() == {'offset': 4}
    assert send(client_a, blob, 4, blob[4:]).json()['id']
    assert send(client_a, blob, 0, blob, 'image/jpeg').status_code == 422
    assert send(client_a, blob, -1, blob).status_code == 422
    assert send(client_a, blob, 1, blob).status_code == 422



def test_history_includes_quotes_and_excludes_recalled(client_a, backup_space):
    from app import db
    with db.connect() as c:
        user = c.execute('SELECT id FROM users LIMIT 1').fetchone()[0]
        for rid, recalled in [('old', False), ('hidden', True)]:
            body = {'content': '收到', 'reply_to': {'text': '周末去Park'}, 'recalled': recalled}
            c.execute("INSERT INTO records(id,kind,author,body,created,updated) VALUES(?,'chat',?,?,1,1)",
                      (rid, user, db.body_encode('chat', rid, body)))
    hits = client_a.get('/api/records', params={'kind': 'chat', 'q': 'park', 'limit': 60})
    assert [r['id'] for r in hits.json()] == ['old']
