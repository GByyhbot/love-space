import time
import zipfile

import pytest

from app import backups, db, main, worker


def test_seek_after_a_thousand_songs_at_same_timestamp(client_a, backup_space):
    uid = client_a.get('/api/me').json()['user']['id']
    ts = time.time()
    rows = [('m' + str(i), 'music', {'title': str(i)}) for i in range(1000, 2000)]
    rows += [('b', 'ledger', {'scope': 'shared', 'amount': 99}),
             ('a', 'anniversary', {'title': '纪念日', 'date': '2026-12-18'})]
    with db.connect() as c:
        c.executemany('INSERT INTO records(id,kind,author,body,created,updated) VALUES(?,?,?,?,?,?)',
                      [(rid, kind, uid, db.body_encode(kind, rid, body), ts, ts)
                       for rid, kind, body in rows])
    params = {'kind': 'music,ledger,anniversary', 'limit': 1000}
    first = client_a.get('/api/records', params=params).json()
    assert len(first) == 1000 and first[-1]['id'] == 'm1000'
    params.update(before=first[-1]['created'], before_id=first[-1]['id'])
    second = client_a.get('/api/records', params=params).json()
    assert [r['id'] for r in second] == ['b', 'a']
    assert second[0]['body']['amount'] == 99


def test_two_editors_merge_or_conflict(client_a, client_b, backup_space):
    path = '/api/records'
    body = dict(content='晚餐', amount=99, scope='shared', date='2026-12-18')
    rid = client_a.post(path, json=dict(kind='ledger', body=body)).json()['id']
    path += '/' + rid
    base = client_b.get(path).json()['body']

    def edit(client, **changes):
        return client.put(path, json=dict(kind='ledger', base_body=base, body={**base, **changes}))

    assert edit(client_a, amount=129).status_code == 200
    assert edit(client_b, content='晚饭').status_code == 200
    assert edit(client_b, amount=100).status_code == 409
    saved = client_a.get(path).json()['body']
    assert (saved['amount'], saved['content']) == (129, '晚饭')


@pytest.mark.parametrize('failure', [OSError(), backups.BackupRefused('test')])
def test_retry_does_not_fake_success(client_a, monkeypatch, failure, backup_space):
    calls = []

    def fail(anchor):
        calls.append(anchor)
        raise failure

    monkeypatch.setattr(worker, 'create_backup', fail)
    with db.connect() as c:
        db.set_setting(c, 'last_backup_manual', 0)
        db.set_setting(c, 'backup_retry_at', 0)
        db.set_setting(c, 'last_backup', time.time() - 96 * 3600)
    worker._backup_step()
    worker._backup_step()
    with db.connect() as c:
        status = main._backup_status(c)
        assert status['backup_age_hours'] == 96
        assert status['next_due'] == status['backup_retry_at']
        assert 3590 < db.setting(c, 'backup_retry_at') - time.time() <= 3601
        db.set_setting(c, 'backup_retry_at', time.time() - 1)
    assert calls == ['auto']
    worker._backup_step()
    assert calls == ['auto', 'auto']


def test_first_failure_then_success(backup_space, monkeypatch):
    monkeypatch.delenv('BACKUP_PASSWORD', raising=False)
    with db.connect() as c:
        c.execute("DELETE FROM settings WHERE key IN ('last_backup','last_backup_manual','backup_retry_at')")
    worker._backup_step()
    with db.connect() as c:
        status = main._backup_status(c)
        assert status['backup_age_hours'] is None and status['last_backup'] is None
        assert status['backup_retry_at']
        db.set_setting(c, 'backup_retry_at', 0)
    monkeypatch.setenv('BACKUP_PASSWORD', 'test-only-password-123')
    worker._backup_step()
    with db.connect() as c:
        status = main._backup_status(c)
        assert status['backup_age_hours'] == 0 and status['backup_retry_at'] is None


def test_missing_original_blocks_backup_and_restore(client_a, tmp_path, monkeypatch, backup_space):
    monkeypatch.setenv('BACKUP_PASSWORD', 'test-only-password-123')
    mid = db.uid()
    with db.connect() as c:
        c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,attached) "
                  "SELECT ?,id,'lost','image/jpeg',3,'.jpg',?,1 FROM users LIMIT 1", (mid, time.time()))
        stamp = db.setting(c, 'last_backup_manual')
    try:
        with pytest.raises(backups.BackupRefused, match='原件'):
            backups.create_backup()
        with db.connect() as c:
            assert db.setting(c, 'last_backup_manual') == stamp
            row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
            original = db.original_path(row)
            original.parent.mkdir(parents=True, exist_ok=True)
            original.write_bytes(b'x')
            c.execute('VACUUM INTO ?', (str(tmp_path / 'love.db'),))
        with pytest.raises(backups.BackupRefused, match='大小'):
            backups.create_backup()
        source = tmp_path / 'old.zip'
        with zipfile.ZipFile(source, 'w') as z:
            z.write(tmp_path / 'love.db', 'love.db')
            z.writestr('manifest.json', '{"version":1}')
            z.writestr('secret.key', b'x'*32)
        with pytest.raises(ValueError, match='原件'):
            backups.restore_backup(source, tmp_path / 'restore')
        assert not list((tmp_path / 'restore').iterdir())
        with zipfile.ZipFile(source, 'a') as z:
            z.writestr('media/' + mid + '.jpg', b'abc')
        backups.restore_backup(source, tmp_path / 'restore')
        assert (tmp_path / 'restore' / 'media' / (mid + '.jpg')).read_bytes() == b'abc'
    finally:
        with db.connect() as c:
            c.execute('DELETE FROM media WHERE id=?', (mid,))
