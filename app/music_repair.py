"""试听与提交分开。替换原曲时沿用原媒体编号，保留共享引用。"""
import logging
import os

from fastapi import HTTPException
from pydantic import BaseModel, Field

from . import db, music_online
from .music_drop import _sha256


class Replacement(BaseModel):
    mid: str = Field(min_length=1, max_length=64)
    updated: float
    provider: str = Field(default='', max_length=32)
    song_id: str = Field(default='', max_length=64)
    src: str = Field(default='', max_length=700)
    art: str = Field(default='', max_length=700)


def load(c, rid, user):
    row = c.execute("SELECT * FROM records WHERE id=? AND kind='music' AND deleted IS NULL", (rid,)).fetchone()
    if not row or not db.visible(row, user['id']):
        raise HTTPException(404, '歌曲不存在')
    body = db.body_decode(row)
    song = body.get('song') or {}
    media = None
    for mid in [*(body.get('media') or []), song.get('mid')]:
        media = c.execute("SELECT * FROM media WHERE id=? AND mime LIKE 'audio/%'", (mid,)).fetchone()
        if media:
            if not db.media_visible(c, mid, user['id']):
                raise HTTPException(403, '无法访问原曲')
            break
    return row, body, song, media


def info(rid, user):
    with db.connect() as c:
        row, body, song, media = load(c, rid, user)
        return {'updated': row['updated'], 'name': (media['music_file'] or media['name']) if media else '',
                'size': media['size'] if media else 0, 'mime': media['mime'] if media else '',
                'duration': (media and media['duration']) or body.get('dur') or song.get('dur') or 0,
                'provider': song.get('provider') or ('本地文件' if media else '在线链接'),
                'exists': bool(media and db.original_path(media).is_file())}


def candidate(c, mid, user):
    row = c.execute("SELECT * FROM media WHERE id=? AND owner=? AND attached=0 AND zone='' "
                    "AND mime LIKE 'audio/%' AND created>?", (mid, user['id'], db.now()-86400)).fetchone()
    if not row:
        raise HTTPException(409, '试听文件已过期或不可用，请重新选择')
    path = db.original_path(row)
    if path.is_symlink() or not path.is_file() or not row['size'] or path.stat().st_size != row['size']:
        raise HTTPException(422, '试听文件不完整')
    return row, path


def replace(rid, data, user):
    with db.connect() as c:
        staged, source = candidate(c, data.mid, user)
    seconds = staged['duration'] or music_online._probe_music(source)[0]
    digest = _sha256(source)
    dst = backup = original = None
    try:
        with db.connect() as c:
            c.execute('BEGIN IMMEDIATE')
            row, body, song, old = load(c, rid, user)
            if old and old['zone'] != 'music':
                raise HTTPException(403, '只能替换音乐库中的原曲')
            if row['updated'] != data.updated:
                raise HTTPException(409, '歌曲已修改，请刷新后重新试听')
            candidate(c, data.mid, user)
            mid = old['id'] if old else data.mid
            if old:
                original = db.original_path(old)
                if original.is_symlink():
                    raise HTTPException(409, '原曲路径异常')
                if original.is_file():
                    if db.same_music(original, source):
                        raise HTTPException(409, '与原文件相同，请换一个音源')
                    archive = db.DATA / 'music-replaced'
                    archive.mkdir(exist_ok=True)
                    saved = archive / (db.uid() + old['ext'])
                    os.replace(original, saved)
                    backup = saved
                c.execute('UPDATE media SET music_file=NULL WHERE id=?', (mid,))
            old_preview = (db.media_dir(old['zone'], old['mime'], old['created']) / old['preview']
                           if old and old['preview'] else None)
            dst = db.publish_music(c, source, staged['name'], staged['ext'])
            needs_preview = (staged['size'] > 6 * 1024 * 1024
                             or (staged['ext'] or '').lower() in {'.flac', '.wav', '.alac', '.ape'})
            next_status = 'pending' if needs_preview else 'original'
            c.execute("UPDATE media SET name=?,music_file=?,mime=?,ext=?,size=?,duration=?,"
                      "zone='music',attached=1,status=?,preview='',error=NULL,transcript=NULL WHERE id=?",
                      (staged['name'], dst.name, staged['mime'], staged['ext'], staged['size'], seconds, next_status, mid))
            if old:
                c.execute('DELETE FROM media WHERE id=?', (data.mid,))
            title = str(body.get('title') or song.get('title') or '未命名')
            artist = song.get('artist') or body.get('content') or ''
            provider, sid = data.provider.strip(), data.song_id.strip()
            body['song'] = {'mid': mid, 'title': title, 'artist': artist,
                            'art': music_online.music_url(data.art) or song.get('art', ''),
                            'src': music_online.music_url(data.src), 'dur': seconds,
                            'provider': provider, 'song_id': sid, 'sha256': digest,
                            'source_key': music_online.song_source_key(provider, sid, title, artist)}
            body['media'] = [mid] + [m for m in body.get('media', []) if m != mid]
            body['dur'] = seconds
            c.execute('UPDATE records SET body=?,updated=? WHERE id=?', (db.dumps(body), db.now(), rid))
            db.bump_shared(c)
    except Exception:
        if dst and db.same_music(source, dst):
            dst.unlink(missing_ok=True)
        if backup and not original.exists():
            os.replace(backup, original)
        raise
    if old_preview and old_preview.is_file() and not old_preview.is_symlink():
        try:
            old_preview.unlink(missing_ok=True)
        except OSError:
            pass
    try:
        source.unlink(missing_ok=True)
    except OSError:
        logging.getLogger('love.music').warning('未能清理临时文件 %s', data.mid)
    return {'mid': mid, 'duration': seconds}
