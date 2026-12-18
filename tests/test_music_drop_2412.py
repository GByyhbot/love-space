"""2.4.12 投放文件夹自动入库 + 顶层 dur 白名单。

锁死：
1. 合法音频（带标签/无标签）入库：music 记录 + 文件落 music/<月>/<id><ext> + attached=1；
2. 对方账号可见可播（非私密 music 记录 + body.media 引用）；
3. 非音频跳过且文件保留；新鲜文件（<2min）跳过；
4. 重复哈希：清单命中且媒体+记录仍在 → 删投放副本；
5. 歌单删歌后清单失效 → 重投可再入库；
6. 失败文件留投放夹、不热重试；
7. 顶层 dur 白名单：非负落库、非法丢弃。
"""
import json
import shutil
import time
from pathlib import Path

import pytest

from app import db, music_drop
from app.db import connect, now


@pytest.fixture
def drop_env(tmp_path, monkeypatch):
    """把投放夹/清单隔离到 tmp_path，owner 用现有第一个用户。"""
    monkeypatch.setattr(db, 'media_dir', lambda *args: tmp_path / 'music')
    drop = tmp_path / 'music-drop'
    drop.mkdir()
    imported = tmp_path / 'music-drop-imported.json'
    monkeypatch.setattr(music_drop, 'DROP_DIR', drop)
    monkeypatch.setattr(music_drop, 'IMPORTED', imported)
    monkeypatch.setattr(music_drop, '_probe', lambda p: (125, '测试歌曲', '测试歌手'))
    with connect() as c:
        row = c.execute('SELECT id FROM users WHERE admin=1 ORDER BY created LIMIT 1').fetchone()
        if not row:
            row = c.execute('SELECT id FROM users ORDER BY created LIMIT 1').fetchone()
        owner = row['id'] if row else None
        before = {r['id'] for r in c.execute("SELECT id FROM records WHERE kind='music'")}
        media_before = {r['id'] for r in c.execute('SELECT id FROM media')}
    yield drop, imported, owner
    # 清理本测试产生的 music 记录/媒体，避免污染共享库的年鉴 bigram 统计
    with connect() as c:
        created = [r['id'] for r in c.execute("SELECT id FROM records WHERE kind='music'") if r['id'] not in before]
        for rid in created:
            c.execute('DELETE FROM records WHERE id=?', (rid,))
        mids = [r['id'] for r in c.execute('SELECT id FROM media') if r['id'] not in media_before]
        for mid in mids:
            c.execute('DELETE FROM media WHERE id=?', (mid,))


@pytest.fixture(scope='module', autouse=True)
def _cleanup_2412():
    '''本文件全部用例跑完后清掉带 2412 标记的测试记录，避免污染年鉴 bigram 统计。'''
    yield
    with connect() as c:
        for r in c.execute("SELECT id FROM records WHERE client_id LIKE '%2412-cleanup%'").fetchall():
            c.execute('DELETE FROM records WHERE id=?', (r['id'],))


def _mp3(drop, name='song.mp3', age=3600):
    p = drop / name
    p.write_bytes(b'ID3' + b'\x00' * 100)   # 魔数过 audio/mpeg
    old = time.time() - age
    import os
    os.utime(p, (old, old))
    return p


def test_import_tagged_and_visible_to_partner(drop_env, client_a, client_b):
    drop, imported, owner = drop_env
    assert owner, '需要空间用户'
    src = _mp3(drop)
    stats = music_drop.scan_once()
    assert stats['imported'] == 1, stats
    assert not src.exists(), '投放副本必须搬走不是复制'
    with connect() as c:
        rec = c.execute("SELECT * FROM records WHERE kind='music' ORDER BY created DESC LIMIT 1").fetchone()
        body = json.loads(rec['body'])
        assert body['title'] == '测试歌曲'
        assert body['content'] == '测试歌手'
        assert body['dur'] == 125
        mid = body['media'][0]
        media = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        assert media['zone'] == 'music' and media['attached'] == 1
        assert media['owner'] == owner
    folder = db.media_dir('music', 'audio/mpeg', media['created'])
    assert (folder / 'song.mp3').is_file() and media['music_file'] == 'song.mp3'
    # 对方可见可播（music 非私密 + body.media 引用）
    resp = client_b.get('/media/' + mid)
    assert resp.status_code == 200, resp.text
    # 清单落 sha256
    entries = json.loads(imported.read_text(encoding='utf-8'))
    assert any(v.get('mid') == mid for v in entries.values())


def test_no_tag_uses_filename(drop_env, monkeypatch):
    drop, _, _ = drop_env
    monkeypatch.setattr(music_drop, '_probe', lambda p: (0, '', ''))
    _mp3(drop, '我的无名曲.mp3')
    assert music_drop.scan_once()['imported'] == 1
    with connect() as c:
        rec = c.execute("SELECT body FROM records WHERE kind='music' ORDER BY created DESC LIMIT 1").fetchone()
        body = json.loads(rec['body'])
    assert body['title'] == '我的无名曲'
    assert body['dur'] == 0


def test_non_audio_and_fresh_skipped(drop_env):
    drop, _, _ = drop_env
    other = drop / 'notes.txt'
    other.write_text('x')
    fresh = _mp3(drop, 'fresh.mp3', age=10)
    stats = music_drop.scan_once()
    assert stats['imported'] == 0
    assert other.exists() and fresh.exists(), '跳过文件不删'
    assert stats['skipped'] >= 2


def test_duplicate_hash_removes_copy(drop_env):
    drop, _, _ = drop_env
    src = _mp3(drop)
    music_drop.scan_once()
    src2 = _mp3(drop, 'same.mp3')   # 同内容同哈希
    stats = music_drop.scan_once()
    assert stats['imported'] == 0 and stats['skipped'] >= 1
    assert not src2.exists(), '已入库副本删掉不留双份'


def test_deleted_song_allows_reimport(drop_env):
    drop, _, _ = drop_env
    _mp3(drop)
    music_drop.scan_once()
    with connect() as c:
        rec = c.execute("SELECT id FROM records WHERE kind='music' ORDER BY created DESC LIMIT 1").fetchone()
        c.execute('DELETE FROM records WHERE id=?', (rec['id'],))
    _mp3(drop, 'again.mp3')
    assert music_drop.scan_once()['imported'] == 1, '歌删了清单失效，重投可再入库'


def test_bad_magic_stays_no_hot_retry(drop_env, monkeypatch):
    drop, imported, _ = drop_env
    bad = drop / 'fake.mp3'
    bad.write_bytes(b'not audio at all')
    old = time.time() - 3600
    import os
    os.utime(bad, (old, old))
    calls = []
    monkeypatch.setattr(music_drop, '_probe', lambda p: calls.append(p) or (0, '', ''))
    first = music_drop.scan_once()
    assert first['failed'] == 1 and bad.exists()
    second = music_drop.scan_once()
    assert second['failed'] == 1 and bad.exists()
    assert not calls, '校验不过不读标签、不反复重试'
    entries = json.loads(imported.read_text(encoding='utf-8'))
    assert any(v.get('reason') for v in entries.values())


def test_top_level_dur_whitelist(client_a):
    """裁定1：顶层 dur 非负落库、非法丢弃（不 4xx 毁整条记录）。"""
    r = client_a.post('/api/records', headers={'X-Love-Space': '1'},
                      json={'kind': 'music', 'body': {'title': '韵律甲', 'dur': 321},
                            'client_id': 'dur-ok-2412-cleanup'})
    assert r.status_code == 200, r.text
    rid = r.json()['id']
    with connect() as c:
        row = c.execute('SELECT body FROM records WHERE id=?', (rid,)).fetchone()
        assert json.loads(row['body']).get('dur') == 321
    for i, bad in enumerate((-1, 'abc', None)):
        r = client_a.post('/api/records', headers={'X-Love-Space': '1'},
                          json={'kind': 'music', 'body': {'title': '韵律乙', 'dur': bad},
                                'client_id': 'dur-bad-2412-cleanup-%d' % i})
        assert r.status_code == 200, r.text
        with connect() as c:
            row = c.execute('SELECT body FROM records WHERE id=?', (r.json()['id'],)).fetchone()
            assert 'dur' not in json.loads(row['body']), bad


def test_library_in_place_and_restore(client_b, backup_space, drop_env, tmp_path, monkeypatch):
    from app.backups import create_backup, restore_backup
    folder = db.media_dir('music', '', now())
    folder.mkdir()
    original = _mp3(folder, '小沈阳 & 沈春阳 - 你懂得.MP3')
    data = original.read_bytes()
    _mp3(folder, '拷贝中.mp3', age=0)
    _mp3(folder, db.uid() + '.preview.m4a')
    assert music_drop.scan_once()['imported'] == 1
    assert music_drop.scan_once()['imported'] == 0
    with connect() as c:
        row = c.execute('SELECT * FROM media WHERE music_file=?', (original.name,)).fetchone()
        assert row['status'] == 'original' and not row['preview']
        assert db.original_path(row) == original
    assert client_b.get('/media/' + row['id'] + '?preview=true').content == data
    monkeypatch.setenv('BACKUP_PASSWORD', 'test-secret-123')
    restored = tmp_path / 'restored'
    restore_backup(create_backup(), restored, password='test-secret-123')
    assert (restored / 'media' / 'music' / original.name).read_bytes() == data
    with connect() as c:
        db.purge_media_files(c, row['id'])
    assert not original.exists()


def test_music_flatten_preserves_original_m4a_and_collisions(drop_env, client_b):
    _, _, owner = drop_env
    folder = db.media_dir('music', '', now())
    ts = now()
    old = folder / db.media_month(ts)
    old.mkdir(parents=True)
    (folder / '合唱.m4a').write_bytes(b'existing')
    mid = db.uid()
    preview = mid + '.preview.m4a'
    (old / preview).write_bytes(b'preview')
    (old / (mid + '.m4a')).write_bytes(b'original')
    with connect() as c:
        c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone,preview)"
                  " VALUES (?,?,?, 'audio/mp4',8,'.m4a',?,1,'music',?)",
                  (mid, owner, '合唱.m4a', ts, preview))
        c.execute("INSERT INTO records(id,kind,author,body,created,updated) VALUES (?,'music',?,?,?,?)",
                  (db.uid(), owner, db.dumps({'title': '合唱', 'media': [mid]}), ts, ts))
    music_drop.flatten_library()
    music_drop.flatten_library()
    assert (folder / '合唱.m4a').read_bytes() == b'existing'
    assert (folder / '合唱 (2).m4a').read_bytes() == b'original'
    assert not old.exists()
    assert (db.DATA / 'music-old-previews' / preview).read_bytes() == b'preview'
    assert client_b.get('/media/' + mid + '?preview=1').content == b'original'


def test_music_attach_keeps_name_and_skips_transcoding(drop_env, monkeypatch):
    from app import worker
    _, _, owner = drop_env
    mid, ts = db.uid(), now()
    inbox = db.DATA / 'media' / 'inbox' / db.media_month(ts)
    inbox.mkdir(parents=True, exist_ok=True)
    (inbox / (mid + '.mp3')).write_bytes(b'ID3abc')
    with connect() as c:
        c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created)"
                  " VALUES (?,?,?, 'audio/mpeg',6,'.mp3',?)", (mid, owner, '我们的歌.mp3', ts))
        db.mark_attached(c, [mid], zone='music')
        row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        assert db.original_path(row).name == '我们的歌.mp3'
        c.execute("UPDATE media SET status='processing' WHERE id=?", (mid,))
    monkeypatch.setattr(worker, 'claim_pending_media', lambda c: row)
    monkeypatch.setattr(worker, 'probe_duration', lambda path: 177)
    worker.process_media()
    with connect() as c:
        row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        assert row['status'] == 'original' and not row['preview'] and row['duration'] == 177
        assert db.original_path(row).read_bytes() == b'ID3abc'


def test_reimport_after_file_replacement(client_a, drop_env):
    drop, manifest, _ = drop_env
    _mp3(drop)
    assert music_drop.scan_once()['imported'] == 1
    entry = next(iter(json.loads(manifest.read_text(encoding='utf-8')).values()))
    original = db.media_dir() / entry['name']
    original.write_bytes(b'ID3replacement')
    _mp3(drop)
    assert music_drop.scan_once()['imported'] == 1
    assert original.read_bytes() == b'ID3replacement'


def test_failed_registration_keeps_only_source(client_a, drop_env, monkeypatch):
    src = _mp3(drop_env[0])
    def fail(c):
        raise RuntimeError('rollback')
    with monkeypatch.context() as patch:
        patch.setattr(db, 'bump_shared', fail)
        assert music_drop.scan_once()['failed'] == 1
    assert src.is_file()
    assert not list(db.media_dir().iterdir())
    assert music_drop.scan_once()['imported'] == 1


def test_cleanup_retry_does_not_duplicate(client_a, drop_env, monkeypatch):
    src = _mp3(drop_env[0])
    unlink = Path.unlink
    def locked(path, *args, **kwargs):
        if path == src:
            raise PermissionError()
        return unlink(path, *args, **kwargs)
    with monkeypatch.context() as patch:
        patch.setattr(Path, 'unlink', locked)
        stats = music_drop.scan_once()
    assert stats['imported'] == 1 and stats['failed'] == 0
    assert src.exists()
    assert music_drop.scan_once()['imported'] == 0
    assert not src.exists()


@pytest.mark.parametrize('cache', [None, '{invalid json', '{}'])
def test_database_deduplicates_after_cache_loss(client_a, drop_env, cache):
    drop, manifest, _ = drop_env
    _mp3(drop)
    assert music_drop.scan_once()['imported'] == 1
    if cache is None:
        manifest.unlink()
    else:
        manifest.write_text(cache, encoding='utf-8')
    duplicate = _mp3(drop, 'renamed.mp3')
    assert music_drop.scan_once()['imported'] == 0
    assert not duplicate.exists()
    assert len(list(db.media_dir().iterdir())) == 1


def test_online_cache_rechecks_actual_audio(client_a, drop_env):
    from app import music_online
    drop, manifest, _ = drop_env
    _mp3(drop)
    music_drop.scan_once()
    digest, entry = next(iter(json.loads(manifest.read_text(encoding='utf8')).items()))
    original = db.media_dir() / entry['name']
    key = music_online.song_source_key('', '', '测试歌曲', '测试歌手')
    with connect() as c:
        assert music_online.find_existing_library_song(c, source_key=key)['mid'] == entry['mid']
        original.write_bytes(b'ID3' + bytes([1]) * 100)
        assert not music_online.find_existing_library_song(c, source_key=key)
        assert not music_online.find_existing_library_song(c, source_key='', sha256=digest)
        original.unlink()
        assert not music_online.find_existing_library_song(c, source_key=key)


def test_concurrent_downloads_publish_only_once(client_a, drop_env, monkeypatch):
    import asyncio
    import httpx
    from unittest.mock import AsyncMock
    from app import music_online

    class Stream:
        status_code = 200
        headers = {'content-type': 'audio/mpeg'}

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            pass

        async def aiter_bytes(self, chunk_size):
            yield b'ID3' + bytes(1024 * 1024)

    monkeypatch.setattr(httpx.AsyncClient, 'stream', lambda *a, **kw: Stream())
    monkeypatch.setattr(music_online, 'resolve_audio_candidates',
                        AsyncMock(return_value=['https://music.163.com/a.mp3']))
    import threading
    barrier = threading.Barrier(2, timeout=10)

    def probe(path):
        barrier.wait()
        return 177, '', ''

    monkeypatch.setattr(music_online, '_probe_music', probe)

    async def pair():
        return await asyncio.gather(*(music_online.import_song_to_library(
            owner_id=drop_env[2], title='并发测试', provider='netease', song_id='336999',
            dur=177) for _ in range(2)))

    a, b = asyncio.run(pair())
    assert a['mid'] == b['mid'] and a['record_id'] == b['record_id']
    assert a['deduplicated'] != b['deduplicated']
    assert len(list(db.media_dir().iterdir())) == 1


def test_manifest_write_failure_is_recoverable(client_a, drop_env, monkeypatch):
    def fail(entries):
        raise OSError('read-only cache')

    monkeypatch.setattr(music_drop, '_save_imported', fail)
    _mp3(drop_env[0])
    assert music_drop.scan_once()['imported'] == 1
    _mp3(drop_env[0], 'retry.mp3')
    assert music_drop.scan_once()['imported'] == 0
    assert len(list(db.media_dir().iterdir())) == 1


def test_unverified_short_file_never_inherits_full_duration(client_a, drop_env, monkeypatch):
    import asyncio
    import httpx
    from unittest.mock import AsyncMock
    from app import music_online

    class Stream:
        status_code = 200
        headers = {'content-type': 'audio/mpeg'}

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            pass

        async def aiter_bytes(self, chunk_size):
            yield b'ID3' + bytes(500000)

    monkeypatch.setattr(httpx.AsyncClient, 'stream', lambda *a, **kw: Stream())
    monkeypatch.setattr(music_online, 'resolve_audio_candidates',
                        AsyncMock(return_value=['https://music.163.com/short.mp3']))
    monkeypatch.setattr(music_online, '_resolve_unblock_candidates', AsyncMock(return_value=[]))
    monkeypatch.setattr(music_online, '_probe_music', lambda path: (0, '', ''))
    with pytest.raises(RuntimeError, match='试听片段'):
        asyncio.run(music_online.import_song_to_library(
            owner_id=drop_env[2], title='短片段测试', provider='netease', song_id='337999', dur=177))
    assert not list(db.media_dir().iterdir())
