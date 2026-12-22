"""通过真实上传接口验证分片、入库与回执的一致性。"""
import hashlib
import os
from pathlib import Path

from app import db, upload_parts


def meta(blob):
    return dict(filename='retry.mp3', mime='audio/mpeg', total=len(blob),
                digest=hashlib.sha256(blob).hexdigest())


def send(client, blob, offset=0, end=None):
    return client.post('/api/media/chunk', data={**meta(blob), 'offset': offset},
                       files={'file': ('retry.mp3', blob[offset:end], 'audio/mpeg')})


def test_receipt_failure_rolls_back_and_reuses_complete_part(client_a, backup_space, monkeypatch):
    boundary = 2 * 1024 * 1024
    blob = b'ID3' + b'a' * boundary
    assert send(client_a, blob, end=boundary).json() == {'offset': boundary}
    assert client_a.post('/api/media/chunk/status', json=meta(blob)).json() == {'offset': boundary}
    part, = (db.DATA / 'tmp').glob('resume-*.part')
    receipt = part.with_suffix('.done')
    original = Path.write_text

    def fail(path, data, *args, **kwargs):
        if path == receipt:
            path.write_bytes(b'partial')
            raise OSError('disk full')
        return original(path, data, *args, **kwargs)

    with monkeypatch.context() as patch:
        patch.setattr(Path, 'write_text', fail)
        assert send(client_a, blob, boundary).status_code == 503
    assert part.read_bytes() == blob and not receipt.exists()
    assert not list((db.DATA / 'media').rglob('*.mp3'))
    with db.connect() as c:
        assert c.execute('SELECT COUNT(*) FROM media').fetchone()[0] == 0

    result = send(client_a, blob, boundary).json()
    assert result['offset'] == len(blob)
    assert receipt.read_text() == result['id'] and not part.exists()
    assert send(client_a, blob, boundary).json()['id'] == result['id']
    with db.connect() as c:
        assert c.execute('SELECT COUNT(*) FROM media').fetchone()[0] == 1
    assert client_a.get('/media/' + result['id']).content == blob


def test_corrupt_receipt_does_not_break_status_or_resume(client_a, backup_space):
    blob = b'ID3retry'
    assert send(client_a, blob, end=3).json() == {'offset': 3}
    part, = (db.DATA / 'tmp').glob('resume-*.part')
    receipt = part.with_suffix('.done')
    receipt.write_bytes(b'\xff')
    assert client_a.post('/api/media/chunk/status', json=meta(blob)).json() == {'offset': 3}
    assert send(client_a, blob, 3).json()['id'] == receipt.read_text()


def test_invalid_final_content_clears_part(client_a, backup_space):
    assert send(client_a, b'invalid audio').status_code == 422
    assert not list((db.DATA / 'tmp').glob('resume-*'))
    assert not list((db.DATA / 'media').rglob('*.mp3'))


def test_expiry_skips_busy_files_and_unrelated_names(backup_space):
    key = 'a' * 64

    def old(name):
        path = db.DATA / 'tmp' / name
        path.write_bytes(b'old')
        os.utime(path, (1, 1))
        return path

    part = old(f'resume-{key}.part')
    receipt = old(f'resume-{key}.done')
    unrelated = old('resume-other.part')
    with upload_parts.lock_for(key):
        upload_parts.expire()
        assert part.exists() and receipt.exists()
    upload_parts.expire()
    assert not part.exists() and not receipt.exists()
    assert unrelated.exists()


def test_cleanup_failure_does_not_lose_confirmation(client_a, backup_space, monkeypatch):
    blob = b'ID3cleanup'
    original = Path.unlink

    def fail(path, *args, **kwargs):
        if path.suffix == '.part':
            raise OSError('busy')
        return original(path, *args, **kwargs)

    with monkeypatch.context() as patch:
        patch.setattr(Path, 'unlink', fail)
        first = send(client_a, blob).json()['id']
    assert send(client_a, blob).json()['id'] == first
    with db.connect() as c:
        assert c.execute('SELECT COUNT(*) FROM media').fetchone()[0] == 1
