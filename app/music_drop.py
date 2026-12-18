"""音乐库顶层原地索引，兼容旧 music-drop 投放目录。"""
import hashlib
import json
import logging
import re
import subprocess
import threading
from pathlib import Path

from . import db
from .db import connect, dumps, now

log = logging.getLogger('love.music-drop')

DROP_DIR = db.DATA / 'music-drop'
IMPORTED = db.DATA / 'music-drop-imported.json'
FRESH_SECONDS = 120          # 2 分钟内修改的视为半成品
AUDIO_EXT = {'.flac': 'audio/flac', '.mp3': 'audio/mpeg', '.m4a': 'audio/mp4', '.aac': 'audio/aac',
             '.ogg': 'audio/ogg', '.opus': 'audio/ogg', '.wav': 'audio/wav',
             '.webm': 'audio/webm'}
_SNIFF = {
    'audio/flac': lambda b: b[:4] == b'fLaC',
    'audio/mpeg': lambda b: b[:3] == b'ID3' or (len(b) > 1 and b[0] == 0xFF and (b[1] & 0xE0) == 0xE0),
    'audio/mp4': lambda b: b[4:8] == b'ftyp',
    'audio/aac': lambda b: len(b) > 1 and b[0] == 0xFF and (b[1] & 0xF0) == 0xF0,
    'audio/ogg': lambda b: b[:4] == b'OggS',
    'audio/wav': lambda b: b[:4] == b'RIFF' and b[8:12] == b'WAVE',
    'audio/webm': lambda b: b[:4] == b'\x1a\x45\xdf\xa3',
}


def _sha256(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def _load_imported():
    if not IMPORTED.is_file():
        return {}
    try:
        data = json.loads(IMPORTED.read_text(encoding='utf-8'))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_imported(entries):
    tmp = IMPORTED.with_suffix('.json.tmp')
    tmp.write_text(dumps(entries), encoding='utf-8')
    tmp.replace(IMPORTED)


def _probe(path):
    """ffprobe 取时长 + ID3/Vorbis 标签（ Debian ffmpeg 包含 ffprobe；不新增依赖）。

    返回 (dur_sec, title, artist)。失败返回 (0, '', '')。
    """
    try:
        out = subprocess.run(
            ['ffprobe', '-v', 'error', '-show_format', '-of', 'json', str(path)],
            capture_output=True, text=True, timeout=30, check=False)
        if out.returncode != 0:
            return (0, '', '')
        fmt = json.loads(out.stdout).get('format', {})
        dur = 0
        try:
            dur = max(0, min(86400, int(float(fmt.get('duration') or 0))))
        except (TypeError, ValueError):
            pass
        tags = fmt.get('tags') or {}
        lower = {str(k).lower(): str(v).strip() for k, v in tags.items()}
        title = lower.get('title', '')
        artist = lower.get('artist') or lower.get('album_artist', '') or lower.get('performer', '')
        return (dur, title[:120], artist[:200])
    except (OSError, ValueError, subprocess.SubprocessError):
        return (0, '', '')


def _first_owner(c):
    """空间第一个用户 = /api/setup 建的 admin=1 用户。"""
    row = c.execute('SELECT id FROM users WHERE admin=1 ORDER BY created LIMIT 1').fetchone()
    if not row:
        row = c.execute('SELECT id FROM users ORDER BY created LIMIT 1').fetchone()
    return row['id'] if row else None


_scan_lock = threading.Lock()


def flatten_library():
    """原曲按库内保存的原名归位。数据库提交后才解绑旧文件，预览单独暂存。"""
    with connect() as c:
        ids = [r['id'] for r in c.execute(
            "SELECT id FROM media WHERE zone='music' AND mime LIKE 'audio/%' AND music_file IS NULL")]
    for mid in ids:
        try:
            with connect() as c:
                c.execute('BEGIN IMMEDIATE')
                row = c.execute('SELECT * FROM media WHERE id=? AND music_file IS NULL', (mid,)).fetchone()
                if not row:
                    continue
                name = mid + row['ext']
                src = next((p for p in (db.original_path(row), *db.legacy_media_paths(row, name))
                            if p.is_file() and not p.is_symlink()), None)
                if not src or src.stat().st_size != row['size']:
                    continue
                dst = db.publish_music(c, src, row['name'], row['ext'])
                c.execute("UPDATE media SET music_file=?,preview='',status='original' WHERE id=?",
                          (dst.name, mid))
            if src != dst and db.same_music(src, dst):
                src.unlink()
            if row['preview'] == mid + '.preview.m4a':
                preview = src.parent / row['preview']
                if preview.is_file() and not preview.is_symlink() and preview != dst:
                    archive = db.DATA / 'music-old-previews'
                    archive.mkdir(exist_ok=True)
                    if not (archive / preview.name).exists():
                        preview.rename(archive / preview.name)
            if src.parent != dst.parent and src.parent.parent == dst.parent:
                try:
                    src.parent.rmdir()  # 仅删除已经空掉的月份目录
                except OSError:
                    pass
        except Exception:
            log.exception('音乐整理失败，保留旧文件 %s', mid)


def scan_once():
    with _scan_lock:
        return _scan()


def _unchanged(path, before):
    after = path.lstat()
    return (not path.is_symlink() and before.st_size == after.st_size
            and before.st_mtime_ns == after.st_mtime_ns and before.st_ino == after.st_ino)


def valid_original(row, digest):
    """仅复用仍在库中、大小正确且与已知摘要一致的原件。"""
    try:
        path = db.original_path(row)
        if path.is_symlink() or not path.is_file():
            return False
        before = path.stat()
        if before.st_size != row['size'] or not before.st_size:
            return False
        return (not digest or _sha256(path) == digest) and _unchanged(path, before)
    except (FileNotFoundError, ValueError):
        return False


def _duplicate(c, digest):
    # JSON 清单不随备份恢复，且可能在数据库提交后写入失败。以有效记录的关联为准。
    rows = c.execute("""
        SELECT m.*, r.id AS rid FROM records r
        JOIN media m ON m.id=json_extract(r.body,'$.song.mid')
        WHERE r.kind='music' AND r.deleted IS NULL AND json_valid(r.body)
          AND json_extract(r.body,'$.song.sha256')=?
          AND m.zone='music' AND m.attached=1
    """, (digest,))
    return next((row for row in rows if valid_original(row, digest)), None)


def _scan():
    library = db.media_dir('music', 'audio/mpeg', now())
    library.mkdir(parents=True, exist_ok=True)
    DROP_DIR.mkdir(parents=True, exist_ok=True)
    imported = _load_imported()
    stats = {'imported': 0, 'skipped': 0, 'failed': 0}
    with connect() as c:
        owner = _first_owner(c)
        known = {r['music_file'] or r['id'] + r['ext'] for r in
                 c.execute("SELECT music_file,id,ext FROM media WHERE zone='music'")}
    if not owner:
        return stats
    for directory in (library, DROP_DIR):
        direct = directory == library
        for path in sorted(directory.iterdir()):
            target = None
            if direct and path.name in known:
                continue
            try:
                if (path.is_symlink() or not path.is_file() or path.name.startswith('.') or
                        re.fullmatch(r'[0-9a-f]{32}\.preview\.m4a', path.name) or
                        path.suffix.lower() not in AUDIO_EXT):
                    stats['skipped'] += 1
                    continue
                before = path.stat()
                if now() - before.st_mtime < FRESH_SECONDS:
                    stats['skipped'] += 1
                    continue
                suffix = path.suffix.lower()
                mime = AUDIO_EXT[suffix]
                with path.open('rb') as f:
                    head = f.read(32)
                digest = _sha256(path)
                if not _SNIFF[mime](head):
                    stats['failed'] += 1
                    imported[digest] = {'reason': '魔数校验不过', 'name': path.name, 'at': now()}
                    continue
                dur, tag_title, artist = _probe(path)
                title = tag_title or path.stem[:120]
                ts, mid, rid = now(), db.uid(), db.uid()
                with connect() as c:
                    c.execute('BEGIN IMMEDIATE')
                    if not _unchanged(path, before):
                        stats['skipped'] += 1
                        continue
                    if direct and c.execute("SELECT 1 FROM media WHERE zone='music' AND music_file=?",
                                            (path.name,)).fetchone():
                        continue
                    dup = _duplicate(c, digest)
                    if dup:
                        stats['skipped'] += 1
                        if not direct and _unchanged(path, before):
                            try:
                                path.unlink()
                            except OSError:
                                log.warning('重复投放副本待清理 %s', path.name, exc_info=True)
                        continue
                    target = path if direct else db.publish_music(c, path, path.name, suffix)
                    if not _unchanged(path, before) or target.stat().st_size != before.st_size:
                        raise OSError('音乐文件在入库期间发生变化')
                    next_status = 'pending' if (before.st_size > 6 * 1024 * 1024 or suffix in {'.flac', '.wav'}) else 'original'
                    c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone,"
                              "music_file,status,duration) VALUES (?,?,?,?,?,?,?,1,'music',?,?,?)",
                              (mid, owner, path.name, mime, before.st_size, suffix, ts, target.name, next_status, dur))
                    body = {'title': title, 'content': artist, 'media': [mid], 'dur': dur,
                            'song': {'title': title, 'artist': artist, 'mid': mid, 'dur': dur, 'sha256': digest}}
                    c.execute("INSERT INTO records(id,kind,author,body,created,updated,deleted,published)"
                              " VALUES (?,'music',?,?,?,?,NULL,?)", (rid, owner, dumps(body), ts, ts, ts))
                    db.bump_shared(c)
                imported[digest] = {'mid': mid, 'rid': rid, 'at': ts, 'name': target.name}
                stats['imported'] += 1
                if not direct:
                    try:
                        if db.same_music(path, target) and _unchanged(path, before):
                            path.unlink()
                    except OSError:
                        log.warning('入库成功，投放副本待清理 %s', path.name, exc_info=True)
            except Exception:
                log.exception('音乐导入失败 %s', path.name)
                stats['failed'] += 1
                if target is not None and not direct:
                    # 提交结果不确定时，先确认目标未被其他扫描任务登记。
                    try:
                        with connect() as c:
                            c.execute('BEGIN IMMEDIATE')
                            registered = c.execute("SELECT 1 FROM media WHERE zone='music' AND music_file=?",
                                                   (target.name,)).fetchone()
                            if not registered and db.same_music(path, target):
                                target.unlink()
                    except Exception:
                        log.exception('未能清理未登记的音乐副本 %s', target.name)
    if stats['imported'] or stats['failed']:
        try:
            _save_imported(imported)
        except OSError:
            log.warning('音乐扫描清单写入失败，已提交的曲目仍可按数据库查重', exc_info=True)
    return stats
