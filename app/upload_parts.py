"""断点续传临时文件。上传、管理员清理和后台过期回收使用同一组进程内锁。"""
import re
import threading

from . import db
from .db import now

_locks = [threading.Lock() for _ in range(32)]


def lock_for(key):
    return _locks[int(key[:2], 16) % len(_locks)]


def expire():
    for path in (db.DATA / 'tmp').glob('resume-*'):
        match = re.fullmatch(r'resume-([0-9a-f]{64})[.](part|done)', path.name)
        if not match:
            continue
        lock = lock_for(match[1])
        if not lock.acquire(blocking=False):
            continue  # 正在续传或做最终校验，留待下一轮。
        try:
            if not path.is_symlink() and path.is_file() and now() - path.stat().st_mtime > 86400:
                path.unlink(missing_ok=True)
        except FileNotFoundError:
            pass
        finally:
            lock.release()


def usage(clean=False):
    count = size = reclaimable = removed = 0
    for path in (db.DATA / 'tmp').glob('resume-*.part'):
        match = re.fullmatch(r'resume-([0-9a-f]{64})[.]part', path.name)
        if not match:
            continue
        with lock_for(match[1]):
            try:
                if path.is_symlink() or not path.is_file():
                    continue
                st = path.stat()
                if now() - st.st_mtime > 3600:
                    if clean:
                        path.unlink()
                        removed += st.st_size
                        receipt = path.with_suffix('.done')
                        if not receipt.is_symlink() and receipt.is_file():
                            try:
                                if now() - receipt.stat().st_mtime > 3600:
                                    receipt.unlink(missing_ok=True)
                            except OSError:
                                pass
                        continue
                    reclaimable += st.st_size
                size += st.st_size
                count += 1
            except FileNotFoundError:
                continue
    return {'count': count, 'bytes': size, 'reclaimable': reclaimable, 'removed': removed}
