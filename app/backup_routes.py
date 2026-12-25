"""导出、备份、存储统计和音乐投放扫描。"""
import datetime as dt
import logging
import re
import shutil
from urllib.parse import quote
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from fastapi.responses import FileResponse

from . import db, period, upload_parts
from .db import connect
from .security import current_user, rate_limit
from .serializers import serialize_many

log = logging.getLogger('love.space')

router = APIRouter()


@router.get('/api/export')
def export(request: Request, user=Depends(current_user)):
    # 导出要打包全部可见记录与附件，比普通请求重得多，别让它被当成廉价接口反复打
    rate_limit(request, 'export', 10, 300)
    from .backups import user_export
    path = user_export(user['id'])
    from starlette.background import BackgroundTask
    return FileResponse(path, filename='我们的回忆.zip', media_type='application/zip', background=BackgroundTask(path.unlink, missing_ok=True))


@router.get('/api/export/markdown')
def export_markdown(request: Request, user=Depends(current_user)):
    """导出 Markdown 知识库（"恋爱第二大脑"）。与 JSON 导出共用限流档位。"""
    rate_limit(request, 'export', 10, 300)
    from .markdown_export import build_markdown_archive
    path = build_markdown_archive(user['id'])
    from starlette.background import BackgroundTask
    with connect() as c:
        tz = db.space_timezone(db.setting(c, 'space'))
    stamp = __import__('datetime').datetime.now(tz).strftime('%Y%m%d')
    return FileResponse(path, filename=f'恋爱空间-第二大脑-{stamp}.zip',
                        media_type='application/zip', background=BackgroundTask(path.unlink, missing_ok=True))


@router.get('/api/export/ics')
def export_ics(user=Depends(current_user)):
    """导出日历（.ics）：纪念日按年循环、愿望与清单带上计划日。

    放进手机自带日历是这类记录最自然的下游——纪念日不再靠 App 提醒，
    提醒也能用系统自带的（比站内推送可靠）。农历纪念日没法用 RRULE 表达，
    这里只写今年这一次的那天，明年再看一次导出。
    """
    with connect() as c:
        space = db.setting(c, 'space')
        hidden_albums = db.other_personal_album_ids(c, user['id'])
        candidates = [r for r in c.execute('SELECT * FROM records ORDER BY created')
                      if db.visible_record(c, r, user['id'], hidden_albums)]
        rows = serialize_many(c, candidates, user['id'])
    tz = db.space_timezone(space)
    this_year = dt.datetime.now(tz).year

    def esc(value):
        return (str(value or '').replace('\\', '\\\\').replace(';', '\\;')
                .replace(',', '\\,').replace('\r\n', '\n').replace('\r', '\n').replace('\n', '\\n'))

    def lunar_due(day, year):
        try:
            from . import lunar_compat
            base = dt.date.fromisoformat(day)
            lunar = lunar_compat.from_solar(base)
            return lunar_compat.anniversary(lunar, year)
        except Exception:
            return None

    lines = ['BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//Love Space//CN', 'CALSCALE:GREGORIAN',
             'METHOD:PUBLISH', 'X-WR-CALNAME:我们的纪念日']
    stamp = dt.datetime.now(dt.timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    made = 0
    for r in rows:
        body, kind = r['body'], r['kind']
        day, title, yearly, note = '', '', False, ''
        if kind == 'anniversary' and body.get('date'):
            day, title, note = body['date'][:10], body.get('title') or '纪念日', body.get('content') or ''
            yearly = body.get('annual') in (True, 'lunar')
            if body.get('annual') == 'lunar':
                due = lunar_due(day, this_year) or lunar_due(day, this_year + 1)
                if not due:
                    continue
                day, yearly = due.isoformat(), False
        elif kind in {'wish', 'quest'} and body.get('date') and body.get('done') is not True:
            day, title = body['date'][:10], body.get('title') or ('想做的事' if kind == 'wish' else '清单')
            note = body.get('content') or ''
        if not day or not title:
            continue
        try:
            dt.date.fromisoformat(day)
        except ValueError:
            continue
        made += 1
        lines += ['BEGIN:VEVENT', f'UID:{r["id"]}@love-space', f'DTSTAMP:{stamp}',
                  f'DTSTART;VALUE=DATE:{day.replace("-", "")}']
        if yearly:
            lines.append('RRULE:FREQ=YEARLY')
        lines.append(f'SUMMARY:{esc(title)}')
        if note:
            lines.append(f'DESCRIPTION:{esc(note[:400])}')
        lines.append('TRANSP:TRANSPARENT')
        lines.append('END:VEVENT')
    lines.append('END:VCALENDAR')
    if not made:
        raise HTTPException(404, '还没有可导出的纪念日或计划')
    stamp_name = dt.datetime.now(tz).strftime('%Y%m%d')
    return Response('\r\n'.join(lines) + '\r\n', media_type='text/calendar; charset=utf-8',
                    headers={'Content-Disposition':
                             f"attachment; filename=love-space-{stamp_name}.ics; "
                             f"filename*=UTF-8''{quote(f'我们的纪念日-{stamp_name}.ics')}"})


@router.post('/api/backups')
def backup(request: Request, user=Depends(current_user)):
    if not user['admin']:
        raise HTTPException(403, '完整备份由服务器管理员操作；个人记录可在导出中下载')
    rate_limit(request, 'backup', 5, 300)
    from .backups import BackupRefused, create_backup
    try:
        path = create_backup(anchor='manual')
    except BackupRefused as exc:
        if 'BACKUP_PASSWORD' not in str(exc):
            raise HTTPException(503, str(exc))
        raise HTTPException(503, '服务器未配置备份密码，已拒绝生成明文备份；请联系管理员设置 BACKUP_PASSWORD')
    except Exception as exc:
        # 真实原因可能是磁盘满、目录权限、密钥损坏……只进日志，用户只看到一句人话
        log.exception('手动备份失败')
        raise HTTPException(500, '备份失败（%s），请检查存储空间和备份目录权限' % type(exc).__name__)
    return {'name': path.name}


@router.post('/api/music-drop/scan')
def music_drop_scan(user=Depends(current_user)):
    """手动扫投放夹（2.4.12 条目四）：登录态任一方可调。"""
    from .music_drop import scan_once
    try:
        return scan_once()
    except Exception:
        logging.getLogger('love').exception('手动投放夹扫描失败')
        raise HTTPException(500, '扫描失败，请检查投放文件夹权限')


@router.get('/api/storage')
def storage_usage(user=Depends(current_user)):
    """存储占用：媒体按类型/月份分桶，数据库与备份总大小，磁盘剩余。"""
    if not user['admin']:
        raise HTTPException(403, '需要管理员账号')
    usage = shutil.disk_usage(db.DATA)
    # 2.4.11 裁定4：by_kind 口径不变（仍按 media 行的 MIME 分 image/video/audio），
    # 文件大小改走新解析（zone 感知）；另加 by_zone（zone 名为键，空 zone 计 inbox）。
    # 加法不破坏消费方：老 App 只读 media_by_kind/media_by_month，字段仍在。
    by_kind = {'image': 0, 'video': 0, 'audio': 0}
    by_zone = {z: 0 for z in db.ZONES}
    by_month = {}
    with connect() as c:
        for row in c.execute('SELECT mime,size,created,zone FROM media'):
            size = row['size']
            mime = row['mime']
            kind = 'image' if mime.startswith('image/') else ('video' if mime.startswith('video/') else 'audio')
            by_kind[kind] += size
            by_zone[row['zone'] if row['zone'] in db.ZONES else 'inbox'] += size
            month = db.media_month(row['created'])
            by_month[month] = by_month.get(month, 0) + size
    db_size = (db.DATA / 'love.db').stat().st_size if (db.DATA / 'love.db').is_file() else 0
    wal_size = (db.DATA / 'love.db-wal').stat().st_size if (db.DATA / 'love.db-wal').is_file() else 0
    # 生理期是独立文件，磁盘占用和记录条数都要算进来，否则看板上的数字对不上
    pdb_size = period.db_path().stat().st_size if period.db_path().is_file() else 0
    pwal_size = period.db_path().with_name('period.db-wal').stat().st_size if period.db_path().with_name('period.db-wal').is_file() else 0
    from .backups import backup_bytes
    backups_size = backup_bytes(db.DATA / 'backups')
    with connect() as c:
        record_count = c.execute('SELECT count(*) FROM records WHERE deleted IS NULL').fetchone()[0] + period.count_active()
        media_count = c.execute('SELECT count(*) FROM media').fetchone()[0]
    return {'total': sum(by_kind.values()) + db_size + wal_size + pdb_size + pwal_size + backups_size,
            'media_by_kind': by_kind, 'media_by_zone': by_zone,
            'partial_uploads': upload_parts.usage(),
            'media_by_month': dict(sorted(by_month.items())[-12:]),
            'db': db_size + wal_size + pdb_size + pwal_size, 'backups': backups_size,
            'disk_free': usage.free, 'disk_total': usage.total,
            'record_count': record_count, 'media_count': media_count}


@router.get('/api/backups')
def backups(user=Depends(current_user)):
    if not user['admin']:
        raise HTTPException(403, '需要管理员账号')
    from .backup_health import listing
    return listing()


@router.get('/api/backups/{name}')
def download_backup(name: str, user=Depends(current_user)):
    if not user['admin'] or not re.fullmatch(r'backup-[\w-]+\.zip(\.enc)?', name):
        raise HTTPException(403, '无权访问')
    path = db.DATA / 'backups' / name
    if path.is_symlink() or not path.is_file():
        raise HTTPException(404, '备份不存在')
    return FileResponse(path, filename=name, media_type='application/zip')
