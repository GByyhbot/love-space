"""3.8.0 阶段性稳定版验收与技术债收口回归测试。"""
import json
import sqlite3
import zipfile

import pytest

from app import backups, db, security


def test_peer_routes_reject_invalid_calendar_date_and_tolerate_bad_timezone(client_a, client_b):
    with db.connect() as c:
        orig_space = dict(db.setting(c, 'space', {}) or {})

    try:
        for path in ('/api/peer/state-daily', '/api/peer/events'):
            assert client_a.get(path, params={'date': '2026-99-99'}).status_code == 422
            assert client_a.get(path, params={'date': '2026-02-30'}).status_code == 422

        with db.connect() as c:
            bad = dict(orig_space)
            bad['timezone'] = 'Invalid/Zone'
            db.set_setting(c, 'space', bad)

        for path in ('/api/peer/state-daily', '/api/peer/events'):
            res = client_a.get(path)
            assert res.status_code == 200, f'{path}: {res.text}'
    finally:
        with db.connect() as c:
            db.set_setting(c, 'space', orig_space)


def test_verify_backup_validates_encrypted_channel_configs(client_a, backup_space, tmp_path, monkeypatch):
    password = 'release-380-test-only'
    monkeypatch.setenv('BACKUP_PASSWORD', password)
    monkeypatch.delenv('BACKUP_EXTRA_DIR', raising=False)
    uid = client_a.get('/api/me').json()['user']['id']

    cfg_derived = security.cipher(security.PURPOSE_CHANNEL_CONFIG).encrypt(
        json.dumps({'url': 'https://example.invalid/hook'}).encode()
    ).decode()
    cfg_legacy = security.cipher().encrypt(
        json.dumps({'url': 'https://example.invalid/legacy'}).encode()
    ).decode()

    with db.connect() as c:
        c.execute(
            'INSERT INTO channels(id,owner,kind,name,config,events,enabled,quiet_start,quiet_end,interval)'
            ' VALUES (?,?,?,?,?,?,?,?,?,?)',
            (db.uid(), uid, 'webhook', 'derived', cfg_derived, '["chat"]', 1, 0, 0, 0),
        )
        c.execute(
            'INSERT INTO channels(id,owner,kind,name,config,events,enabled,quiet_start,quiet_end,interval)'
            ' VALUES (?,?,?,?,?,?,?,?,?,?)',
            (db.uid(), uid, 'webhook', 'legacy', cfg_legacy, '["chat"]', 1, 0, 0, 0),
        )

    archive = backups.create_backup()
    rep = backups.verify_backup(archive, password)
    assert rep['verified'] is True
    assert rep['channels_checked'] >= 2

    # 篡改渠道密文，验证恢复演练拒绝通过
    plain = tmp_path / 'plain.zip'
    backups.decrypt_file(archive, plain, password)
    unpacked = tmp_path / 'unpacked'
    with zipfile.ZipFile(plain) as zf:
        zf.extractall(unpacked)
    conn = sqlite3.connect(unpacked / 'love.db')
    try:
        conn.execute("UPDATE channels SET config='corrupted-token'")
        conn.commit()
    finally:
        conn.close()
    bad_zip = tmp_path / 'bad.zip'
    with zipfile.ZipFile(bad_zip, 'w', zipfile.ZIP_DEFLATED) as zf:
        for p in sorted(unpacked.rglob('*')):
            if p.is_file():
                zf.write(p, p.relative_to(unpacked).as_posix())
    bad_enc = backups.encrypt_file(bad_zip, password)
    with pytest.raises(Exception):
        backups.verify_backup(bad_enc, password)
