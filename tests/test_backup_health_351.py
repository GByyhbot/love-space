"""用隔离数据库和临时目标卷演练创建、恢复、复制失败与补传。"""
import os
import sys
import time
import zipfile

import pytest

from app import backup_health as health, backups, db, manage, worker


@pytest.fixture(autouse=True)
def isolated(backup_space, monkeypatch):
    monkeypatch.setenv('BACKUP_PASSWORD', 'test-only-351')
    monkeypatch.delenv('BACKUP_EXTRA_DIR', raising=False)
    monkeypatch.delenv('BACKUP_EXTRA_MARKER', raising=False)
    with db.connect() as c:
        c.execute("DELETE FROM settings WHERE key IN (?, 'last_backup', 'last_backup_manual', 'backup_retry_at')",
                  (health.HISTORY,))


def setting(key):
    with db.connect() as c:
        return db.setting(c, key)


def test_verified_restore_and_corruption(client_a, client_b, monkeypatch, capsys):
    path = backups.create_backup()
    item, = client_a.get('/api/backups').json()
    assert item['verified_at'] and item['replica'] == 'disabled'
    assert 'sha256' not in item and item['name'] == path.name
    assert client_b.get('/api/backups').status_code == 403
    monkeypatch.setattr(sys, 'argv', ['manage', 'verify-backup', str(path)])
    manage.main()
    assert '"verified": true' in capsys.readouterr().out
    with path.open('r+b') as out:
        out.truncate(path.stat().st_size - 4)
    with pytest.raises(SystemExit) as err:
        manage.main()
    assert err.value.code == 1 and 'test-only' not in capsys.readouterr().err
    assert not list((db.DATA / 'tmp').glob('verify-*'))
    assert not health.listing()[0]['verified_at']
    assert client_a.get('/api/me').status_code == 200


def test_failed_verification_preserves_previous_and_notifies_once(monkeypatch):
    previous = backups.create_backup()
    stamp = setting('last_backup_manual')

    def fail(*a, **kw):
        raise ValueError('sensitive-file-path')

    monkeypatch.setattr(backups, 'verify_backup', fail)
    for _ in range(2):
        with pytest.raises(backups.BackupRefused, match='隔离恢复验证失败'):
            backups.create_backup()
    assert list(previous.parent.iterdir()) == [previous]
    assert setting('last_backup_manual') == stamp
    with db.connect() as c:
        rows = c.execute("SELECT title FROM notices WHERE dedupe LIKE 'backup-manual:%'").fetchall()
        assert len(rows) == c.execute('SELECT count(*) FROM users').fetchone()[0]
        assert all('sensitive' not in r['title'] for r in rows)


def test_mount_outage_independent_retry(tmp_path, monkeypatch):
    volume = tmp_path / 'offsite'
    monkeypatch.setenv('BACKUP_EXTRA_DIR', str(volume))
    monkeypatch.setenv('BACKUP_EXTRA_MARKER', 'volume-A')
    source = backups.create_backup(anchor='auto')
    stamp = setting('last_backup')
    assert stamp and not setting('backup_retry_at') and not volume.exists()
    assert health.listing()[0]['replica'] == 'pending'
    volume.mkdir()
    marker = volume / '.love-backup-target'
    marker.write_text('wrong')
    worker._backup_step()
    assert not (volume / source.name).exists()

    def due():
        history = setting(health.HISTORY)
        history[source.name]['retry_at'] = time.time() - 1
        with db.connect() as c:
            db.set_setting(c, health.HISTORY, history)
        worker._backup_step()

    due()
    assert not (volume / source.name).exists()
    marker.write_text('volume-A')
    due()
    assert (volume / source.name).read_bytes() == source.read_bytes()
    assert setting('last_backup') == stamp and not setting('last_backup_manual')
    assert health.listing()[0]['replica'] == 'verified'
    with db.connect() as c:
        for key in ('replica', 'replica-recovered'):
            assert c.execute('SELECT count(*) FROM notices WHERE dedupe LIKE ?', ('backup-' + key + ':%',)).fetchone()[0] > 0


def test_copy_mismatch_never_publishes(tmp_path, monkeypatch):
    dest = tmp_path / 'replica'
    dest.mkdir()
    monkeypatch.setenv('BACKUP_EXTRA_DIR', str(dest))
    digest = health.digest
    monkeypatch.setattr(health, 'digest', lambda p: 'broken' if p.suffix == '.partial' else digest(p))
    source = backups.create_backup()
    assert source.is_file() and not list(dest.iterdir())
    assert health.listing()[0]['replica'] == 'pending'


def test_retention_keeps_seven_and_ignores_unmanaged_files(client_a):
    folder = db.DATA / 'backups'
    for i in range(8):
        path = folder / f'backup-20261221-00000{i}-abcdef.zip.enc'
        path.write_bytes(b'enc')
        os.utime(path, (i, i))
    part = folder / 'backup-new.partial'
    part.touch()
    link = folder / 'backup-bad.zip.enc'
    link.symlink_to(db.DATA / 'secret.key')
    health.prune(folder, path)
    assert len(client_a.get('/api/backups').json()) == 7
    assert part.exists() and link.is_symlink()
    assert client_a.get('/api/backups/' + link.name).status_code == 404
    assert not (folder / 'backup-20261221-000000-abcdef.zip.enc').exists()


def test_declared_period_db_required(tmp_path):
    invalid = tmp_path / 'missing.zip'
    with zipfile.ZipFile(invalid, 'w') as z:
        z.writestr('manifest.json', '{"version":2,"has_period":true}')
    with pytest.raises(ValueError, match='生理期'):
        backups.restore_backup(invalid, tmp_path / 'restore', 'test-only-351')


@pytest.mark.skipif(os.name != 'posix', reason='NAS file locks')
def test_cleanup_after_crash_respects_cli_lease():
    folder = db.DATA / 'tmp'
    orphan = folder / 'verify-12345678'
    orphan.mkdir()
    (orphan / '.love-backup-lock').touch()
    (orphan / 'decrypted.zip').touch()
    other = folder / 'verify-abcdefgh'
    other.mkdir()
    with health.workspace(folder, 'verify-') as active:
        for entry in (orphan, active, other):
            os.utime(entry, (1, 1))
        health.cleanup_interrupted()
        assert not orphan.exists() and other.exists() and os.path.isdir(active)
