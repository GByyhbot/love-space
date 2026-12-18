import hashlib
import io
import os
import time

from PIL import Image
from app import db


def photo():
    buf = io.BytesIO()
    Image.new('RGB', (17, 19), 'purple').save(buf, 'PNG')
    return buf.getvalue()


def test_chunk_resume_receipt_and_account_isolation(client_a, client_b, backup_space):
    raw = photo()
    meta = dict(digest=hashlib.sha256(raw).hexdigest(), total=len(raw),
                filename='a.png', mime='image/png', gps_lat='32.2', gps_lng='120.1')
    def status(client, data):
        return client.post('/api/media/chunk/status', json=data).json()
    def send(offset, data):
        return client_a.post('/api/media/chunk', data={**meta, 'offset': offset},
                             files={'file': ('a.png', data, 'image/png')}).json()
    assert send(0, raw[:20]) == {'offset': 20}
    assert status(client_a, meta) == {'offset': 20}
    assert status(client_b, meta) == {'offset': 0}
    assert status(client_a, dict(meta, gps_lat='33.2')) == {'offset': 0}
    mid = send(20, raw[20:])['id']
    assert status(client_a, meta) == {'offset': len(raw), 'id': mid}
    assert send(0, raw[:20])['id'] == mid
    assert client_a.post('/api/records', json={'kind': 'post', 'body': {
        'media': [mid], 'album_only': True}}).status_code == 200
    assert status(client_a, meta) == {'offset': 0}


def test_visible_photos_only(client_a, client_b, backup_space):
    raw = photo()
    digest = hashlib.sha256(raw).hexdigest()
    mid = client_a.post('/api/media', files={'file': ('original.png', raw, 'image/png')}).json()['id']
    def check():
        return client_b.post('/api/photos/duplicates', json={
            'files': [{'size': len(raw), 'digest': digest},
                      {'size': len(raw), 'digest': 'a' * 64}]}).json()
    assert check()['duplicates'] == []
    assert client_a.post('/api/records', json={'kind': 'post', 'body': {
        'media': [mid], 'album_only': True}}).status_code == 200
    assert check() == {'complete': True, 'duplicates': [digest]}
    with db.connect() as c:
        c.execute("""UPDATE records SET body=json_set(body,'$.album','hidden') WHERE kind='post'""")
        c.execute("""INSERT INTO records(id,kind,author,body,created,updated)
                     SELECT 'hidden','album',author,?,created,updated FROM records WHERE kind='post' LIMIT 1""",
                  (db.dumps({'lock_mode': 'personal'}),))
    assert check()['duplicates'] == []


def test_partial_cleanup_admin_only(client_a, client_b, backup_space):
    def make(ch, ext, age):
        p = db.DATA / 'tmp' / ('resume-' + ch * 64 + ext)
        p.write_bytes(b'abc')
        os.utime(p, (time.time() - age,) * 2)
        return p
    old = make('a', '.part', 4000)
    active = make('b', '.part', 30)
    receipt = make('c', '.done', 4000)
    other = make('z', '.part', 4000)
    assert client_b.post('/api/storage/clear-partials').status_code == 403
    assert client_a.get('/api/storage').json()['partial_uploads']['reclaimable'] == 3
    assert client_a.post('/api/storage/clear-partials').json()['removed'] == 3
    assert not old.exists() and active.exists() and receipt.exists() and other.exists()
    assert client_a.post('/api/storage/clear-partials').json()['removed'] == 0
