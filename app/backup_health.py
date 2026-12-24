"""已验证备份的保留和副本状态。网络文件 I/O 不在 SQLite 写事务内执行。"""
import datetime as dt
import hashlib
import logging
import os
import re
import stat
import shutil
from contextlib import contextmanager
import tempfile
from pathlib import Path

from . import db

log = logging.getLogger('love.backup')
HISTORY = 'backup_health_v1'
RETRY_SECONDS = 3600
KEEP = 7
EXTRA_FREE_RESERVE = 16 * 1048576
_NAME = re.compile(r'backup-[\w-]+\.zip(?:\.enc)?')
_GENERATED = re.compile(r'backup-\d{8}-\d{6}(?:-[a-f0-9]{6})?\.zip(?:\.enc)?')
_EXTRA_PARTIAL = re.compile(r'\.love-[A-Za-z0-9_]+\.partial')


def fsync_dir(folder: Path):
    """尽力把目录项变更（rename/replace）刷盘；不支持目录 fsync 的平台或网络盘安全跳过。"""
    if os.name != 'posix' or not hasattr(os, 'O_DIRECTORY'):
        return
    try:
        fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
    except OSError:
        return
    try:
        os.fsync(fd)
    except OSError:
        pass
    finally:
        os.close(fd)


@contextmanager
def workspace(folder, prefix):
    # 进程崩溃后内核会释放租约。独立 CLI 与后台线程不能仅依赖进程内 RLock。
    with tempfile.TemporaryDirectory(dir=folder, prefix=prefix) as tmp:
        with (Path(tmp) / '.love-backup-lock').open('xb') as lease:
            if os.name == 'posix':
                import fcntl
                fcntl.flock(lease, fcntl.LOCK_EX)
            yield tmp


def cleanup_extra_partials(folder: Path, *, min_age: float = 3600):
    """清理异地副本目录中因异常中断残留且无人持锁的 .love-*.partial 文件。"""
    if (not folder.is_absolute() or folder.is_symlink() or not folder.is_dir()
            or folder.resolve().is_relative_to(db.DATA.resolve())):
        return 0
    removed = 0
    for path in folder.glob('.love-*.partial'):
        try:
            if not _EXTRA_PARTIAL.fullmatch(path.name):
                continue
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode) or db.now() - info.st_mtime < min_age:
                continue
            if os.name == 'posix':
                import fcntl
                with path.open('rb') as lease:
                    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    path.unlink(missing_ok=True)
                    removed += 1
            else:
                path.unlink(missing_ok=True)
                removed += 1
        except (BlockingIOError, FileNotFoundError):
            continue
        except OSError:
            log.warning('副本目录残包清理失败，请检查权限')
    return removed


def cleanup_interrupted(*, min_age: float = 3600):
    extra = os.getenv('BACKUP_EXTRA_DIR', '').strip()
    if extra:
        try:
            cleanup_extra_partials(Path(extra), min_age=min_age)
        except OSError:
            pass
    if os.name != 'posix':
        return
    import fcntl
    for folder, prefix in ((db.DATA / 'tmp', 'verify-'), (db.DATA / 'backups', '.building-')):
        if folder.is_symlink():
            continue
        for path in folder.glob(prefix + '*'):
            try:
                if (path.is_symlink() or not path.is_dir() or db.now() - path.stat().st_mtime < min_age
                        or not re.fullmatch(re.escape(prefix) + '[a-z0-9_]{8}', path.name)):
                    continue
                marker = path / '.love-backup-lock'
                if marker.is_symlink() or not marker.is_file():
                    continue
                with marker.open('rb') as lease:
                    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    shutil.rmtree(path)
            except (BlockingIOError, FileNotFoundError):
                continue
            except OSError:
                log.warning('备份临时目录清理失败，请检查权限')


def completed(folder):
    if folder.is_symlink() or not folder.is_dir():
        return []
    rows = []
    for path in folder.iterdir():
        if not _NAME.fullmatch(path.name):
            continue
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISREG(info.st_mode):
            rows.append((path, info))
    return sorted(rows, key=lambda row: (row[1].st_mtime_ns, row[0].name), reverse=True)


def alert(code, message):
    day = dt.datetime.now(dt.timezone.utc).date().isoformat()
    try:
        with db.connect() as c:
            db.notice(c, 'backup', message, dedupe=f'backup-{code}:{day}')
    except Exception:
        log.error('备份提醒入队失败 [%s]', code)


def prune(folder, published):
    # 只有生成器自己的文件参与轮换。时间戳相同或时钟回拨也不能删除刚验证的本地包。
    candidates = [p for p, _ in completed(folder) if _GENERATED.fullmatch(p.name)]
    if published not in candidates:
        raise OSError('未找到刚写入的备份')
    candidates.remove(published)
    for path in candidates[KEEP - 1:]:
        path.unlink(missing_ok=True)


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def _copy(source, folder, expected):
    if (not folder.is_absolute() or folder.is_symlink() or not folder.is_dir()
            or folder.samefile(source.parent) or folder.resolve().is_relative_to(db.DATA.resolve())):
        raise OSError('请预先挂载独立副本目录')
    marker = os.getenv('BACKUP_EXTRA_MARKER', '').strip()
    if marker:
        ident = folder / '.love-backup-target'
        if ident.is_symlink() or not ident.is_file() or ident.stat().st_size > 256 or ident.read_text().strip() != marker:
            raise OSError('副本目录标识不匹配')
    final = folder / source.name
    if final.is_symlink():
        raise OSError('副本目标无效')
    if final.exists():
        if not final.is_file() or final.samefile(source) or digest(final) != expected:
            raise OSError('已有不同内容的同名文件')
        return final
    need = source.stat().st_size + EXTRA_FREE_RESERVE
    if shutil.disk_usage(folder).free < need:
        cleanup_extra_partials(folder, min_age=60)
        if shutil.disk_usage(folder).free < need:
            raise OSError('副本目录磁盘空间不足')
    # 临时文件在目标卷，只有从目标重新读取的摘要与已验证本地包一致才发布。
    with tempfile.NamedTemporaryFile(dir=folder, prefix='.love-', suffix='.partial', delete=False) as out:
        part = Path(out.name)
    try:
        with source.open('rb') as src, part.open('wb') as dst:
            if os.name == 'posix':
                import fcntl
                fcntl.flock(dst, fcntl.LOCK_EX)
            while block := src.read(1024 * 1024):
                dst.write(block)
            dst.flush()
            os.fsync(dst.fileno())
        if digest(part) != expected:
            raise OSError('副本校验失败')
        part.chmod(0o600)
        stamp = source.stat().st_mtime_ns
        os.utime(part, ns=(stamp, stamp))
        part.replace(final)
        fsync_dir(folder)
        return final
    finally:
        part.unlink(missing_ok=True)


def _state(info, row):
    if row and row.get('size') == info.st_size and row.get('mtime') == info.st_mtime_ns:
        return row
    return {}


def listing():
    with db.connect() as c:
        history = db.setting(c, HISTORY, {})
    items = []
    for path, info in completed(db.DATA / 'backups'):
        row = _state(info, history.get(path.name))
        items.append(dict(name=path.name, size=info.st_size, created=info.st_mtime,
                          encrypted=path.suffix == '.enc', verified_at=row.get('verified_at'),
                          replica=row.get('replica', 'unknown'), copied_at=row.get('copied_at')))
    return items


def publish(path, sha, anchor):
    info = path.stat()
    stamp = db.now()
    enabled = bool(os.getenv('BACKUP_EXTRA_DIR', '').strip())
    row = dict(size=info.st_size, mtime=info.st_mtime_ns, sha256=sha, verified_at=stamp,
               replica='pending' if enabled else 'disabled', retry_at=0)
    with db.connect() as c:
        c.execute('BEGIN IMMEDIATE')
        history = db.setting(c, HISTORY, {})
        history[path.name] = row
        db.set_setting(c, HISTORY, history)
        if anchor == 'auto':
            db.set_setting(c, 'backup_retry_at', 0)
        db.set_setting(c, 'last_backup' if anchor == 'auto' else 'last_backup_manual', stamp)
    try:
        prune(path.parent, path)
        names = {p.name for p, _ in completed(path.parent)}
        with db.connect() as c:
            c.execute('BEGIN IMMEDIATE')
            history = db.setting(c, HISTORY, {})
            lost = any(k not in names and v.get('replica') == 'pending' for k, v in history.items())
            db.set_setting(c, HISTORY, {k: v for k, v in history.items() if k in names})
        if lost:
            alert('replica-expired', '未完成复制的旧备份已超出保留范围，请尽快检查副本目录')
    except OSError:
        alert('retention', '本地备份已验证，清理旧备份失败，请检查目录权限和容量')
    if enabled:
        replicate(path, row)


def replicate(path, row):
    folder = Path(os.getenv('BACKUP_EXTRA_DIR', '').strip())
    try:
        if path.is_symlink() or not _state(path.stat(), row):
            log.warning('本地备份已丢失或变化，停止副本重试 [%s]', path.name)
            row.update(replica='missing', retry_at=0)
            alert('replica-source', '本地备份文件已缺失或变化，已停止对应副本重试，请检查本地备份目录')
            with db.connect() as c:
                c.execute('BEGIN IMMEDIATE')
                history = db.setting(c, HISTORY, {})
                if history.get(path.name, {}).get('sha256') == row.get('sha256'):
                    history[path.name] = row
                    db.set_setting(c, HISTORY, history)
            return
    except FileNotFoundError:
        log.warning('本地备份已不存在，停止副本重试 [%s]', path.name)
        row.update(replica='missing', retry_at=0)
        alert('replica-source', '本地备份文件已缺失或变化，已停止对应副本重试，请检查本地备份目录')
        with db.connect() as c:
            c.execute('BEGIN IMMEDIATE')
            history = db.setting(c, HISTORY, {})
            if history.get(path.name, {}).get('sha256') == row.get('sha256'):
                history[path.name] = row
                db.set_setting(c, HISTORY, history)
        return
    try:
        final = _copy(path, folder, row['sha256'])
    except Exception as exc:
        log.warning('备份副本写入或校验失败，稍后重试 [%s: %s]', path.name, type(exc).__name__)
        row.update(replica='pending', retry_at=db.now() + RETRY_SECONDS)
        alert('replica', '本地备份已验证，副本写入或校验失败，请检查挂载、容量和权限，约一小时后重试')
    else:
        recovered = bool(row.get('retry_at'))
        row.update(replica='verified', copied_at=db.now(), retry_at=0)
        try:
            prune(folder, final)
        except OSError:
            alert('replica-retention', '副本校验通过，清理旧副本失败，请检查目标目录')
        if recovered:
            alert('replica-recovered', '有待重试的备份副本已补传并通过校验，请在备份列表核对其余副本')
    with db.connect() as c:
        c.execute('BEGIN IMMEDIATE')
        history = db.setting(c, HISTORY, {})
        if history.get(path.name, {}).get('sha256') == row.get('sha256'):
            history[path.name] = row
            db.set_setting(c, HISTORY, history)


def retry_one():
    """每轮最多补传一份（优先最新到期备份），使用已有密文，不重新打包，不改变自动备份时钟。"""
    if not os.getenv('BACKUP_EXTRA_DIR', '').strip():
        return
    with db.connect() as c:
        history = db.setting(c, HISTORY, {})
    now_ts = db.now()
    due = [
        (name, row) for name, row in history.items()
        if isinstance(row, dict)
        and _GENERATED.fullmatch(name)
        and row.get('replica') == 'pending'
        and row.get('retry_at', 0) <= now_ts
    ]
    if not due:
        return
    # 异地卷恢复后优先保住最新的一份已验证备份。
    due.sort(key=lambda item: (-item[1].get('mtime', 0), item[1].get('retry_at', 0), item[0]))
    name, row = due[0]
    replicate(db.DATA / 'backups' / name, row)
