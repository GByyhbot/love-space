"""第二批可靠性与备份回归测试：
1. create_backup() 打包 data/bubbles/ 并在 restore_backup() 完整还原
2. app/manage.py decrypt 使用流式 decrypt_file() 而非全内存 decrypt_bytes()
3. worker._backup_step() 收到磁盘空间不足的 BackupRefused 时如实告警，不再误报「未设置备份密码」
"""
import zipfile
from pathlib import Path

from app import backups, db, manage, worker


def test_backup_and_restore_preserves_bubbles(client_a, monkeypatch, tmp_path, backup_space):
    monkeypatch.setenv('BACKUP_PASSWORD', 'batch2-backup-pass-123')
    bubble_file = db.DATA / 'bubbles' / 'pack_b2' / 'skin_1.png'
    bubble_file.parent.mkdir(parents=True, exist_ok=True)
    payload = b'\x89PNG\r\n\x1a\nFAKEBUBBLE'
    bubble_file.write_bytes(payload)
    try:
        enc_path = backups.create_backup(anchor='manual')
        assert enc_path.is_file()

        # 解密检查包内包含 bubbles/pack_b2/skin_1.png
        plain_zip = tmp_path / 'plain.zip'
        backups.decrypt_file(enc_path, plain_zip, 'batch2-backup-pass-123')
        with zipfile.ZipFile(plain_zip) as zf:
            assert 'bubbles/pack_b2/skin_1.png' in zf.namelist()

        # 完整恢复到新目录，确认气泡素材逐字节还原
        restore_dir = tmp_path / 'restored'
        backups.restore_backup(enc_path, restore_dir, 'batch2-backup-pass-123')
        restored_bubble = restore_dir / 'bubbles' / 'pack_b2' / 'skin_1.png'
        assert restored_bubble.is_file()
        assert restored_bubble.read_bytes() == payload
    finally:
        bubble_file.unlink(missing_ok=True)
        try:
            bubble_file.parent.rmdir()
        except OSError:
            pass


def test_manage_cli_decrypt_uses_streaming_decrypt_file(client_a, monkeypatch, tmp_path, backup_space):
    src = (Path(__file__).resolve().parents[1] / 'app' / 'manage.py').read_text(encoding='utf-8')
    assert 'decrypt_file' in src
    assert 'decrypt_bytes' not in src

    monkeypatch.setenv('BACKUP_PASSWORD', 'cli-stream-pass')
    enc_path = backups.create_backup(anchor='manual')
    out_zip = tmp_path / 'cli-out.zip'
    monkeypatch.setattr(
        'sys.argv',
        ['app.manage', 'decrypt', str(enc_path), str(out_zip), '--password', 'cli-stream-pass'],
    )
    manage.main()
    assert out_zip.is_file()
    with zipfile.ZipFile(out_zip) as zf:
        assert 'love.db' in zf.namelist()


def test_worker_backup_refused_disk_full_reports_real_reason(client_a, monkeypatch):
    disk_msg = '磁盘空间不足，已跳过备份：需要约 500MB，仅剩 100MB'
    monkeypatch.setattr(worker, 'create_backup', lambda anchor='auto': (_ for _ in ()).throw(backups.BackupRefused(disk_msg)))
    with db.connect() as c:
        c.execute("DELETE FROM notices WHERE event='backup'")
        db.set_setting(c, 'last_backup', 0)

    worker._backup_step()

    with db.connect() as c:
        rows = c.execute("SELECT title, dedupe FROM notices WHERE event='backup'").fetchall()
    assert rows, 'Expected a backup notice when disk is full'
    titles = [r['title'] for r in rows]
    assert any('磁盘空间不足' in t for t in titles)
    assert not any('未设置备份密码' in t for t in titles)
