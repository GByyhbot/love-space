import pytest
from app import db, music_online


@pytest.fixture
def song(client_a, monkeypatch):
    monkeypatch.setenv('MUSIC_AUTO_DOWNLOAD', 'false')
    with db.connect() as c:
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'upload:%'")
    def upload(name, content):
        res = client_a.post('/api/media', headers={'X-Love-Space': '1'},
                            files={'file': (name, b'ID3' + content, 'audio/mpeg')})
        assert res.status_code == 200, res.text
        return res.json()['id']
    mid = upload('原版.mp3', b'old')
    rid = client_a.post('/api/records', json={'kind': 'music',
                        'body': {'title': '试听测试', 'media': [mid], 'lyrics': '第一行'}}).json()['id']
    path = '/api/music/library/' + rid
    payload = dict(mid=upload('正确.mp3', b'new'), updated=client_a.get(path).json()['updated'])
    yield path, mid, payload
    with db.connect() as c:
        c.execute('DELETE FROM records WHERE id=?', (rid,))
        for m in (mid, payload['mid']):
            db.purge_media_files(c, m)


def test_replace_preserves_mid_and_rejects_stale_or_reused_file(song, client_a, client_b):
    path, mid, payload = song
    url = '/media/' + mid
    first = client_b.get(url)
    assert first.content == b'ID3old'
    assert client_b.get('/media/' + payload['mid']).status_code == 404
    assert client_b.post(path+'/replace', json=payload).status_code >= 400
    assert client_a.post(path+'/replace', json={**payload, 'updated': 0}).status_code == 409
    assert client_b.get(url).content == first.content
    result = client_a.post(path+'/replace', json=payload)
    assert result.status_code == 200, result.text
    assert result.json()['mid'] == mid
    assert client_b.get(path).json()['name'] == '正确.mp3'
    assert client_b.get(url, headers={'If-None-Match': first.headers['etag']}).content == b'ID3new'
    assert client_a.post(path+'/replace', json=payload).status_code == 409
    body = client_a.get('/api/records/'+path.split('/')[-1]).json()['body']
    assert body['lyrics'] == '第一行' and body['song']['mid'] == mid


def test_publish_failure_rolls_back(song, client_a, monkeypatch):
    path, mid, payload = song
    def fail(*args):
        raise OSError('disk error')
    monkeypatch.setattr(db, 'publish_music', fail)
    from app import music_repair
    with db.connect() as c:
        user = {'id': c.execute('SELECT owner FROM media WHERE id=?', (mid,)).fetchone()[0]}
    with pytest.raises(OSError):
        music_repair.replace(path.split('/')[-1], music_repair.Replacement(**payload), user)
    assert client_a.get('/media/'+mid).content == b'ID3old'
    assert client_a.get('/media/'+payload['mid']).content == b'ID3new'


def test_online_audition_bypasses_library(song, client_a, monkeypatch):
    import httpx
    from unittest.mock import AsyncMock
    path, mid, payload = song
    monkeypatch.setattr(music_online, 'find_existing_library_song', lambda *a, **k: pytest.fail('cache reused'))
    monkeypatch.setattr(music_online, 'resolve_audio_candidates', AsyncMock(return_value=['https://music.163.com/a.mp3']))
    class Stream:
        status_code = 200
        headers = {'content-type': 'audio/mpeg'}
        async def __aenter__(self): return self
        async def __aexit__(self, *args): pass
        async def aiter_bytes(self, chunk_size):
            yield b'ID3'+bytes(1024*1024)
    monkeypatch.setattr(httpx.AsyncClient, 'stream', lambda *a, **k: Stream())
    monkeypatch.setattr(music_online, '_probe_music', lambda path: (177, '', ''))
    r = client_a.post('/api/music/audition', json={'title':'试听测试', 'song_id':'321','dur':177})
    assert r.status_code == 200, r.text
    temp = r.json()['mid']
    with db.connect() as c:
        row = c.execute('SELECT * FROM media WHERE id=?', (temp,)).fetchone()
        assert not row['attached'] and not row['zone']
        db.purge_media_files(c, temp)
    assert client_a.get('/media/'+mid).content == b'ID3old'


def test_partner_can_correct_shared_song_but_not_delete_it(song, client_a, client_b):
    path, mid, payload = song
    record = '/api/records/' + path.split('/')[-1]
    author = client_a.get(record).json()['author']
    upload = client_b.post('/api/media', headers={'X-Love-Space': '1'},
                           files={'file': ('搭档纠错.mp3', b'ID3fixed', 'audio/mpeg')})
    assert upload.status_code == 200, upload.text
    result = client_b.post(path + '/replace', json={**payload, 'mid': upload.json()['id']})
    assert result.status_code == 200, result.text
    assert result.json()['mid'] == mid
    assert client_b.delete(record).status_code == 403
    assert client_a.get(record).json()['author'] == author
    for client in (client_a, client_b):
        assert client.get('/media/' + mid).content == b'ID3fixed'
        assert client.get(path).json()['name'] == '搭档纠错.mp3'
    assert client_a.post(path + '/replace', json=payload).status_code == 409
    assert client_a.delete(record).status_code == 200
