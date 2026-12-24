"""3.7.6 媒体资源治理专项回归测试：孤立文件清理、分片回执回收与上传失败恢复。"""
import errno
import hashlib
import io
import os
from pathlib import Path

from PIL import Image

from app import db, worker


def _jpeg_bytes():
    buf = io.BytesIO()
    Image.new('RGB', (8, 8), 'blue').save(buf, 'JPEG')
    return buf.getvalue()


def test_purge_media_files_removes_music_preview_m4a(client_a):
    uid = client_a.get('/api/me').json()['user']['id']
    mid = db.uid()
    folder = db.media_dir('music', 'audio/flac', db.now())
    folder.mkdir(parents=True, exist_ok=True)
    orig = folder / 'demo-track.flac'
    preview = folder / f'{mid}.preview.m4a'
    orig.write_bytes(b'fLaC' + b'0' * 64)
    preview.write_bytes(b'ftyp' + b'1' * 32)
    with db.connect() as c:
        c.execute(
            "INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,attached,zone,music_file)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            (mid, uid, 'demo-track.flac', 'audio/flac', orig.stat().st_size, '.flac',
             'ready', preview.name, db.now(), 1, 'music', orig.name),
        )
        db.purge_media_files(c, mid)
        assert c.execute('SELECT 1 FROM media WHERE id=?', (mid,)).fetchone() is None
    assert not orig.exists()
    assert not preview.exists()


def test_cleanup_preserves_global_chat_bg_media(client_a):
    upload = client_a.post('/api/media', files={'file': ('bg.jpg', _jpeg_bytes(), 'image/jpeg')})
    assert upload.status_code == 200
    mid = upload.json()['id']
    with db.connect() as c:
        row_before = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        orig_path = db.original_path(row_before)
        old_ts = db.now() - 40 * 86400
        c.execute('UPDATE media SET created=?, attached=1 WHERE id=?', (old_ts, mid))
        space = db.setting(c, 'space', {})
        space['chat_bg_media'] = mid
        db.set_setting(c, 'space', space)

    worker.cleanup()
    with db.connect() as c:
        row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
    assert row is not None
    assert orig_path.is_file()


def test_cleanup_removes_stale_untracked_inbox_files_only(client_a):
    inbox_month = db.DATA / 'media' / 'inbox' / '2026-01'
    inbox_month.mkdir(parents=True, exist_ok=True)
    stale_orphan = inbox_month / (db.uid() + '.jpg')
    fresh_orphan = inbox_month / (db.uid() + '.jpg')
    unrelated = inbox_month / 'keep-manual.txt'
    for p in (stale_orphan, fresh_orphan, unrelated):
        p.write_bytes(b'data')
    os.utime(stale_orphan, (1, 1))
    os.utime(unrelated, (1, 1))

    worker.cleanup()
    assert not stale_orphan.exists()
    assert fresh_orphan.exists()
    assert unrelated.exists()


def test_clear_partials_also_removes_stale_receipt(client_a):
    key = 'b' * 64
    part = db.DATA / 'tmp' / f'resume-{key}.part'
    receipt = db.DATA / 'tmp' / f'resume-{key}.done'
    part.write_bytes(b'12345')
    receipt.write_text('0' * 32, encoding='ascii')
    os.utime(part, (1, 1))
    os.utime(receipt, (1, 1))

    res = client_a.post('/api/storage/clear-partials')
    assert res.status_code == 200
    assert res.json()['removed'] == 5
    assert not part.exists()
    assert not receipt.exists()


def test_media_chunk_write_oserror_returns_503_and_truncates_partial(client_a, monkeypatch):
    blob = b'ID3' + b'x' * 2048
    digest = hashlib.sha256(blob).hexdigest()
    first = client_a.post(
        '/api/media/chunk',
        data={'digest': digest, 'total': len(blob), 'offset': 0},
        files={'file': ('track.mp3', blob[:1024], 'audio/mpeg')},
    )
    assert first.status_code == 200
    assert first.json() == {'offset': 1024}
    part, = (db.DATA / 'tmp').glob('resume-*.part')
    assert part.stat().st_size == 1024

    real_open = Path.open

    class HalfFailWriter:
        def __init__(self, inner):
            self._inner = inner

        def __enter__(self):
            self._inner.__enter__()
            return self

        def __exit__(self, *args):
            return self._inner.__exit__(*args)

        def write(self, data):
            self._inner.write(data[:100])
            self._inner.flush()
            raise OSError(errno.ENOSPC, 'No space left on device')

    def fake_open(self, mode='r', *args, **kwargs):
        if self == part and mode == 'ab':
            return HalfFailWriter(real_open(self, mode, *args, **kwargs))
        return real_open(self, mode, *args, **kwargs)

    with monkeypatch.context() as mp:
        mp.setattr(Path, 'open', fake_open)
        failed = client_a.post(
            '/api/media/chunk',
            data={'digest': digest, 'total': len(blob), 'offset': 1024},
            files={'file': ('track.mp3', blob[1024:], 'audio/mpeg')},
        )
    assert failed.status_code == 503
    assert part.stat().st_size == 1024

    resumed = client_a.post(
        '/api/media/chunk',
        data={'digest': digest, 'total': len(blob), 'offset': 1024},
        files={'file': ('track.mp3', blob[1024:], 'audio/mpeg')},
    )
    assert resumed.status_code == 200
    assert resumed.json()['offset'] == len(blob)
    assert resumed.json()['id']


def test_single_upload_oserror_returns_503_not_422(client_a, monkeypatch):
    real_open = Path.open

    class FullDiskWriter:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def write(self, data):
            raise OSError(errno.ENOSPC, 'No space left on device')

    def fake_open(self, mode='r', *args, **kwargs):
        if mode == 'wb' and 'inbox' in str(self):
            return FullDiskWriter()
        return real_open(self, mode, *args, **kwargs)

    monkeypatch.setattr(Path, 'open', fake_open)
    res = client_a.post('/api/media', files={'file': ('pic.jpg', _jpeg_bytes(), 'image/jpeg')})
    assert res.status_code == 503
    assert '存储写入失败' in res.json()['detail']
