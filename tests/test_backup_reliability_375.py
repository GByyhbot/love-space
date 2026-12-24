"""3.7.5 数据可靠性与备份专项回归测试：恢复演练、异常中断、磁盘不足、异地副本。"""
import errno
import json
import os
import shutil
import sqlite3
import stat
import time
import zipfile
from collections import namedtuple

import pytest

from app import backup_health as health, backups, db, period

DiskUsage = namedtuple('DiskUsage', ('total', 'used', 'free'))


@pytest.fixture(autouse=True)
def isolated_backup_env(backup_space, monkeypatch):
    monkeypatch.setenv('BACKUP_PASSWORD', 'test-only-375')
    monkeypatch.delenv('BACKUP_EXTRA_DIR', raising=False)
    monkeypatch.delenv('BACKUP_EXTRA_MARKER', raising=False)
    with db.connect() as c:
        c.execute(
            "DELETE FROM settings WHERE key IN (?, 'last_backup', 'last_backup_manual', 'backup_retry_at')",
            (health.HISTORY,),
        )


def _setting(key):
    with db.connect() as c:
        return db.setting(c, key)


def test_verify_backup_decrypts_private_and_period_records(client_a, client_b):
    author = client_a.get('/api/me').json()['user']['id']
    diary = client_a.post('/api/records', json={
        'kind': 'diary',
        'body': {'title': '秘密日记', 'content': '375 演练密文校验'},
    })
    assert diary.status_code == 200, diary.text
    period.insert(db.uid(), author, {'start': '2026-12-01', 'length': 5, 'content': '周期演练'})

    archive = backups.create_backup()
    result = backups.verify_backup(archive, 'test-only-375')
    assert result['verified'] is True
    assert result['period'] is True
    assert result['users'] == 2
    assert result['period_records'] >= 1
    assert result['encrypted_checked'] >= 2


def test_verify_backup_fails_when_key_cannot_decrypt_private_record(client_a, tmp_path):
    diary = client_a.post('/api/records', json={
        'kind': 'diary',
        'body': {'title': '密文损坏测试', 'content': '不应通过恢复演练'},
    })
    assert diary.status_code == 200
    rid = diary.json()['id']

    archive = backups.create_backup()
    plain = tmp_path / 'plain.zip'
    backups.decrypt_file(archive, plain, 'test-only-375')

    unpacked = tmp_path / 'unpacked'
    with zipfile.ZipFile(plain) as zf:
        zf.extractall(unpacked)
    conn = sqlite3.connect(unpacked / 'love.db')
    try:
        raw_body = conn.execute('SELECT body FROM records WHERE id=?', (rid,)).fetchone()[0]
        obj = json.loads(raw_body)
        obj['_private_record']['ciphertext'] = 'AAAA'
        conn.execute('UPDATE records SET body=? WHERE id=?', (json.dumps(obj), rid))
        conn.commit()
    finally:
        conn.close()

    tampered_zip = tmp_path / 'tampered.zip'
    with zipfile.ZipFile(tampered_zip, 'w', zipfile.ZIP_DEFLATED) as zf:
        for path in sorted(unpacked.rglob('*')):
            if path.is_file():
                zf.write(path, path.relative_to(unpacked).as_posix())
    tampered_enc = backups.encrypt_file(tampered_zip, 'test-only-375')

    with pytest.raises(ValueError, match='私密记录密文无法验证'):
        backups.verify_backup(tampered_enc, 'test-only-375')


def test_extract_backup_rejects_symlink_entry(tmp_path):
    bad_zip = tmp_path / 'symlink.zip'
    with zipfile.ZipFile(bad_zip, 'w') as zf:
        zf.writestr('manifest.json', json.dumps({'version': 1}))
        zf.writestr('love.db', b'')
        zf.writestr('secret.key', b'k')
        info = zipfile.ZipInfo('media/evil.jpg')
        info.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(info, '/etc/passwd')

    with pytest.raises(ValueError, match='链接条目'):
        backups.restore_backup(bad_zip, tmp_path / 'out')


def test_cleanup_extra_partials_removes_stale_and_keeps_fresh(tmp_path, monkeypatch):
    extra = tmp_path / 'offsite'
    extra.mkdir()
    stale = extra / '.love-old_1234.partial'
    fresh = extra / '.love-new_5678.partial'
    other = extra / 'keep.partial'
    for f in (stale, fresh, other):
        f.write_bytes(b'x')
    os.utime(stale, (1, 1))
    monkeypatch.setenv('BACKUP_EXTRA_DIR', str(extra))

    health.cleanup_interrupted()
    assert not stale.exists()
    assert fresh.exists()
    assert other.exists()


def test_create_backup_reclaims_interrupted_workspace_before_refusing(monkeypatch):
    calls = []
    real_disk_usage = shutil.disk_usage
    reclaimed = {'done': False}

    def fake_cleanup(*, min_age=3600):
        calls.append(min_age)
        reclaimed['done'] = True

    def fake_disk_usage(path):
        if not reclaimed['done']:
            return DiskUsage(1024 ** 3, 1024 ** 3 - 1024, 1024)
        return real_disk_usage(path)

    monkeypatch.setattr(health, 'cleanup_interrupted', fake_cleanup)
    monkeypatch.setattr(shutil, 'disk_usage', fake_disk_usage)

    archive = backups.create_backup()
    assert archive.is_file()
    assert calls == [60]


def test_user_export_removes_partial_zip_on_write_error(client_a, monkeypatch):
    uid = client_a.get('/api/me').json()['user']['id']
    before = set((db.DATA / 'tmp').glob('*.zip'))

    def boom(*args, **kwargs):
        raise OSError(errno.ENOSPC, 'No space left on device')

    monkeypatch.setattr(zipfile.ZipFile, 'writestr', boom)
    with pytest.raises(OSError) as err:
        backups.user_export(uid)
    assert err.value.errno == errno.ENOSPC
    assert set((db.DATA / 'tmp').glob('*.zip')) == before


def test_decrypt_file_preserves_enospc_instead_of_wrong_password(tmp_path, monkeypatch):
    archive = backups.create_backup()
    target = tmp_path / 'out.zip'
    real_open = open

    class FullWriter:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def write(self, data):
            raise OSError(errno.ENOSPC, 'No space left on device')

    def fake_open(path, mode='r', *args, **kwargs):
        if str(path) == str(target) and 'w' in mode:
            target.write_bytes(b'partial')
            return FullWriter()
        return real_open(path, mode, *args, **kwargs)

    monkeypatch.setattr('builtins.open', fake_open)
    with pytest.raises(OSError) as err:
        backups.decrypt_file(archive, target, 'test-only-375')
    assert err.value.errno == errno.ENOSPC
    assert not target.exists()


def test_restore_into_checks_disk_space_before_decrypting(tmp_path, monkeypatch):
    archive = backups.create_backup()
    dest = tmp_path / 'restored'
    called = []

    def fail_if_called(*args, **kwargs):
        called.append(True)
        raise AssertionError('空间不足时不应开始解密写盘')

    monkeypatch.setattr(backups, 'decrypt_file', fail_if_called)
    monkeypatch.setattr(shutil, 'disk_usage', lambda p: DiskUsage(1024, 1024, 0))

    with pytest.raises(ValueError, match='恢复空间不足'):
        backups.restore_backup(archive, dest, 'test-only-375')
    assert not called


def test_create_backup_checks_tmp_volume_space(monkeypatch):
    real_disk_usage = shutil.disk_usage
    tmp_dir = (db.DATA / 'tmp').resolve()

    def fake_disk_usage(path):
        if str(path).startswith(str(tmp_dir)):
            return DiskUsage(1024 ** 3, 1024 ** 3 - 1024, 1024)
        return real_disk_usage(path)

    monkeypatch.setattr(shutil, 'disk_usage', fake_disk_usage)
    with pytest.raises(backups.BackupRefused, match='磁盘空间不足'):
        backups.create_backup()


def test_extra_copy_checks_disk_space_without_creating_partial(tmp_path, monkeypatch):
    extra = tmp_path / 'offsite'
    extra.mkdir()
    monkeypatch.setenv('BACKUP_EXTRA_DIR', str(extra))
    real_disk_usage = shutil.disk_usage

    def fake_disk_usage(path):
        if str(path) == str(extra):
            return DiskUsage(1024 ** 3, 1024 ** 3 - 1024, 1024)
        return real_disk_usage(path)

    monkeypatch.setattr(shutil, 'disk_usage', fake_disk_usage)
    archive = backups.create_backup()
    assert archive.is_file()
    assert list(extra.iterdir()) == []
    assert health.listing()[0]['replica'] == 'pending'


def test_missing_or_changed_local_source_stops_infinite_retry(tmp_path, monkeypatch):
    extra = tmp_path / 'offsite'
    monkeypatch.setenv('BACKUP_EXTRA_DIR', str(extra))
    source = backups.create_backup()
    assert health.listing()[0]['replica'] == 'pending'

    # 本地源文件被误删后，进入重试不应无限保持 pending
    source.unlink()
    history = _setting(health.HISTORY)
    history[source.name]['retry_at'] = time.time() - 1
    with db.connect() as c:
        db.set_setting(c, health.HISTORY, history)

    extra.mkdir()
    health.retry_one()
    updated = _setting(health.HISTORY)[source.name]
    assert updated['replica'] == 'missing'
    assert updated['retry_at'] == 0


def test_retry_one_prioritizes_newest_pending_backup(tmp_path, monkeypatch):
    extra = tmp_path / 'offsite'
    monkeypatch.setenv('BACKUP_EXTRA_DIR', str(extra))

    older = backups.create_backup()
    time.sleep(0.02)
    newer = backups.create_backup()
    assert older.name != newer.name

    extra.mkdir()
    history = _setting(health.HISTORY)
    # 故意让旧备份 retry_at 更早，且移除新备份的 retry_at 字段测试防御性读取
    history[older.name]['retry_at'] = time.time() - 120
    history[newer.name].pop('retry_at', None)
    with db.connect() as c:
        db.set_setting(c, health.HISTORY, history)

    health.retry_one()
    assert (extra / newer.name).is_file()
    assert not (extra / older.name).exists()
    state = _setting(health.HISTORY)
    assert state[newer.name]['replica'] == 'verified'
    assert state[older.name]['replica'] == 'pending'
