"""只在临时数据目录内演练恢复，验证真实记录、分库与附件可读。"""
import io
import sqlite3

import pytest
from PIL import Image

from app import backups, db, period, security


def test_restore_pair_and_attachment(client_a, client_b, backup_space, tmp_path, monkeypatch):
    password = 'isolated-test-only-360'
    monkeypatch.setenv('BACKUP_PASSWORD', password)
    monkeypatch.delenv('BACKUP_EXTRA_DIR', raising=False)
    author = client_a.get('/api/me').json()['user']['id']
    payload = b'ID3' + b'restore-360' * 1024
    media = client_a.post('/api/media', files={'file': ('sample.mp3', payload, 'audio/mpeg')})
    assert media.status_code == 200
    mid = media.json()['id']
    record = client_a.post('/api/records', json={
        'kind': 'chat', 'client_id': 'restore-360',
        'body': {'content': '临时恢复演练', 'media': [mid]},
    })
    assert record.status_code == 200
    rid = record.json()['id']
    assert client_b.get('/media/' + mid).content == payload
    image = io.BytesIO()
    Image.new('RGB', (16, 16), 'red').save(image, 'JPEG')
    photo = image.getvalue()
    video = bytes.fromhex('00000018667479706d703432') + bytes(128)
    assets = {}
    for filename, mime, data in [('a.jpg', 'image/jpeg', photo), ('b.mp4', 'video/mp4', video)]:
        upload = client_a.post('/api/media', files={'file': (filename, data, mime)})
        assert upload.status_code == 200, upload.text
        assets[upload.json()['id']] = data
    album = client_a.post('/api/records', json={
        'kind': 'post', 'body': {'media': list(assets), 'album_only': True},
    })
    assert album.status_code == 200, album.text
    with db.connect() as conn:
        for aid, data in assets.items():
            row = conn.execute('SELECT * FROM media WHERE id=?', (aid,)).fetchone()
            assert row['attached'] and row['zone']
            folder = db.original_path(row).parent
            (folder / (aid + '.preview.jpg')).write_bytes(photo)
            preview = aid + ('.preview.mp4' if data == video else '.preview.jpg')
            (folder / preview).write_bytes(data)
            conn.execute("UPDATE media SET preview=?,status='ready' WHERE id=?", (preview, aid))
    pid = db.uid()
    period.insert(pid, author, {'date': '2026-01-01', 'content': '测试记录'})
    with db.connect() as conn:
        conn.execute('INSERT INTO invites VALUES (?,?,0)', ('test-360', db.now() + 3600))
        assert conn.execute('SELECT count(*) FROM sessions').fetchone()[0] >= 2

    archive = backups.create_backup()
    dest = tmp_path / 'restored'
    backups.restore_backup(archive, dest, password)
    with pytest.raises(ValueError, match='空目录'):
        backups.restore_backup(archive, dest, password)

    with monkeypatch.context() as restored:
        restored.setattr(db, 'DATA', dest)
        restored.setattr(security, 'DATA', dest)
        db.init()
        db.migrate_media_layout()
        db.migrate_media_zones()
        db.migrate_album_only_media()
        with db.connect() as conn:
            assert conn.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
            assert conn.execute('SELECT count(*) FROM users').fetchone()[0] == 2
            assert conn.execute('SELECT count(*) FROM sessions').fetchone()[0] == 0
            assert conn.execute('SELECT count(*) FROM invites').fetchone()[0] == 0
            row = conn.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
            assert db.body_decode(row)['content'] == '临时恢复演练'
            attachment = conn.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
            assert db.original_path(attachment).read_bytes() == payload
            for aid, data in assets.items():
                asset = conn.execute('SELECT * FROM media WHERE id=?', (aid,)).fetchone()
                path = db.original_path(asset)
                assert path.read_bytes() == data
                assert (path.parent / asset['preview']).read_bytes() == data
                assert (path.parent / (aid + '.preview.jpg')).read_bytes() == photo
        with sqlite3.connect(dest / 'period.db') as conn:
            conn.row_factory = sqlite3.Row
            assert conn.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
            row = conn.execute('SELECT * FROM period WHERE id=?', (pid,)).fetchone()
            assert db.body_decode(row)['content'] == '测试记录'
    assert client_a.get('/api/me').status_code == 200
