import datetime as dt
import html
import json
import os
import shutil
import stat
import sqlite3
import tempfile
import threading
import zipfile
from pathlib import Path

from . import db, backup_health
from .db import connect, dumps, now
from . import period
from .serializers import serialize  # 不再走 main，避免 main ↔ backups 循环导入

storage_lock = threading.RLock()

_ENC_MAGIC = b'LOVEENC1\n'
# v1：包内是裸 secret.key；v2：secret.key 也用备份口令加密成 secret.key.enc
MANIFEST_VERSION = 2
LEGACY_MANIFEST_VERSIONS = (1,)


class BackupRefused(RuntimeError):
    """没有备份口令，拒绝生成任何备份包。

    fail-closed：以前 password 为空会原样落一个**明文** zip，而包里还带着
    secret.key —— 一份备份被拷走 = 全部私密历史不可逆外泄。宁可这次不备份。
    """


def backup_password():
    return os.getenv('BACKUP_PASSWORD', '')


def _aesgcm_key(password: str, salt: bytes):
    from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC
    from cryptography.hazmat.primitives import hashes
    return PBKDF2HMAC(algorithm=hashes.SHA256(), length=32, salt=salt,
                      iterations=480000).derive(password.encode())


def encrypt_bytes(data: bytes, password: str) -> bytes:
    """AES-GCM：magic + salt(16) + nonce(12) + ciphertext（salt 兼作 AAD）。"""
    import base64
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    salt, nonce = os.urandom(16), os.urandom(12)
    encrypted = AESGCM(_aesgcm_key(password, salt)).encrypt(nonce, data, salt + _ENC_MAGIC)
    return _ENC_MAGIC + base64.b64encode(salt) + b'\n' + base64.b64encode(nonce) + b'\n' + encrypted


def decrypt_blob(raw: bytes, password: str) -> bytes:
    import base64
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    if not raw.startswith(_ENC_MAGIC):
        raise ValueError('不是加密的恋爱空间备份')
    try:
        _, salt_b64, nonce_b64, ciphertext = raw.split(b'\n', 3)
        salt, nonce = base64.b64decode(salt_b64), base64.b64decode(nonce_b64)
    except ValueError:
        raise ValueError('加密备份文件已损坏')
    try:
        return AESGCM(_aesgcm_key(password, salt)).decrypt(nonce, ciphertext, salt + _ENC_MAGIC)
    except Exception:
        raise ValueError('解密失败：备份密码不正确')


def decrypt_file(source: Path, target: Path, password: str) -> Path:
    """把 .zip.enc 流式解密到 target，避免恢复时把整个包读进内存（同 encrypt_file 的坑）。

    格式：magic + b64(salt) + \\n + b64(nonce) + \\n + ciphertext + tag(16)。"""
    import base64
    with open(source, 'rb') as f:
        if f.read(len(_ENC_MAGIC)) != _ENC_MAGIC:
            raise ValueError('不是加密的恋爱空间备份')
        try:
            salt = base64.b64decode(f.readline().strip())
            nonce = base64.b64decode(f.readline().strip())
        except Exception:
            raise ValueError('加密备份文件已损坏')
        aad = salt + _ENC_MAGIC
        key = _aesgcm_key(password, salt)
        # tag 在文件末尾 16 字节，先把正文长度算出来
        f.seek(0, os.SEEK_END)
        total = f.tell()
        f.seek(0)
        f.read(len(_ENC_MAGIC))
        f.readline()
        f.readline()
        body_start = f.tell()
        body_len = total - body_start - 16
        if body_len < 0:
            raise ValueError('加密备份文件已损坏')
        f.seek(total - 16)
        tag = f.read(16)
        f.seek(body_start)
        _cipher, dec = _gcm_decryptor(key, nonce, tag, aad)
        chunk = 4 * 1024 * 1024
        remaining = body_len
        from cryptography.exceptions import InvalidTag
        try:
            with open(target, 'wb') as out:
                while remaining > 0:
                    block = f.read(min(chunk, remaining))
                    if not block:
                        break
                    remaining -= len(block)
                    out.write(dec.update(block))
                out.write(dec.finalize())   # GCM 校验失败会在这里抛 InvalidTag
        except InvalidTag:
            target.unlink(missing_ok=True)
            raise ValueError('解密失败：备份密码不正确')
        except OSError:
            target.unlink(missing_ok=True)
            raise
        except Exception:
            target.unlink(missing_ok=True)
            raise ValueError('解密失败：备份密码不正确')
    return target


def encrypt_file(source: Path, password: str) -> Path:
    """把 source 加密成 source.zip.enc，**分块流式**读写，不把整个包读进内存。

    🔴 2026-11-07 事故根因就在这里：旧实现是
        target.write_bytes(encrypt_bytes(source.read_bytes(), password))
    三步同时占内存 —— read_bytes 读入 975MB、AESGCM.encrypt 内部再生成一份密文、
    encrypt_bytes 里 `_ENC_MAGIC + b64 + ... + encrypted` 拼接又复制一份，
    峰值接近 3× 包体。容器 Memory 上限 2GiB，进程在 2.08GB 时被内核 OOM kill，
    表现是「备份永远失败、日志里什么都没有」（还没 print 就被杀了）。

    AES-GCM 本身是流式算法（Cipher + encryptor.update 可增量喂数据），
    所以完全可以边读边写：内存里只留一个 chunk。
    格式保持与 encrypt_bytes 完全一致，老包照旧能解。
    """
    import base64
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    salt, nonce = os.urandom(16), os.urandom(12)
    key = _aesgcm_key(password, salt)
    aad = salt + _ENC_MAGIC
    target = source.with_suffix('.zip.enc')
    part = target.with_name(target.name + '.tmp')
    chunk = 4 * 1024 * 1024      # 4MB：够大不拖慢，够小不占内存
    try:
        with open(part, 'wb') as out:
            # 头部与 encrypt_bytes 逐字节一致：magic + b64(salt) + \n + b64(nonce) + \n
            out.write(_ENC_MAGIC + base64.b64encode(salt) + b'\n' + base64.b64encode(nonce) + b'\n')
            # AESGCM 未暴露 encryptor 句柄，但这层封装按 nonce 一次性认证整段数据；
            # 为了流式，改用底层 Cipher —— 语义与 AESGCM.encrypt 相同（GCM 模式 + aad）。
            cipher, enc = _gcm_encryptor(key, nonce, aad)
            with open(source, 'rb') as src:
                while True:
                    block = src.read(chunk)
                    if not block:
                        break
                    out.write(enc.update(block))
            out.write(enc.finalize())
            out.write(enc.tag)          # GCM 认证标签在 encryptor 上，不在 cipher 上
            out.flush()
            os.fsync(out.fileno())
        part.replace(target)
        backup_health.fsync_dir(target.parent)
        return target
    finally:
        part.unlink(missing_ok=True)


def _gcm_encryptor(key: bytes, nonce: bytes, aad: bytes):
    """返回 (cipher, encryptor)，AES-GCM 模式，与 AESGCM.encrypt 输出格式一致。

    AESGCM.encrypt 的产物是 ciphertext||tag(16)，所以这里 finalize 后再补 tag。"""
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    cipher = Cipher(algorithms.AES(key), modes.GCM(nonce))
    enc = cipher.encryptor()
    enc.authenticate_additional_data(aad)
    return cipher, enc


def _gcm_decryptor(key: bytes, nonce: bytes, tag: bytes, aad: bytes):
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    cipher = Cipher(algorithms.AES(key), modes.GCM(nonce, tag))
    d = cipher.decryptor()
    d.authenticate_additional_data(aad)
    return cipher, d


def decrypt_bytes(source: Path, password: str) -> bytes:
    return decrypt_blob(source.read_bytes(), password)


def is_encrypted(path: Path) -> bool:
    try:
        with open(path, 'rb') as f:
            return f.read(len(_ENC_MAGIC)) == _ENC_MAGIC
    except OSError:
        return False


def _estimate_backup_bytes(backups_dir: Path) -> int:
    """估算一次备份要占多少空间，用于写之前预检。

    构成：媒体文件总大小（zip 里基本压不动，图片/视频已是压缩格式）
    按三份媒体、四份库文件和 60 MiB 余量估算。
    媒体目录扫不出来（权限/不存在）时给个保守的 2GB，宁可拒绝也不写爆磁盘。"""
    media_total = 0
    try:
        for sub in ('media', 'bubbles'):
            folder = db.DATA / sub
            if not folder.is_dir():
                continue
            for path in folder.rglob('*'):
                try:
                    if path.is_file():
                        media_total += path.stat().st_size
                except OSError:
                    continue
    except OSError:
        return 2 * 1024 ** 3
    databases = sum(p.stat().st_size for p in db.DATA.glob('*.db*') if p.is_file())
    # 验证峰值同时存在密文、解密 ZIP、隔离恢复目录和 SQLite 快照。
    return 3 * media_total + 4 * databases + 60 * 1048576


def create_backup(anchor='manual'):
    try:
        return _create_backup(anchor)
    except Exception:
        if anchor != 'auto':
            backup_health.alert('manual', '手动备份或恢复验证失败，请检查备份口令、磁盘及媒体原件')
        raise


def _create_backup(anchor):
    """生成一份全量加密备份。

    [anchor] 决定这份备份推进哪个门控锚点（2.8.2 锚点分离）：
    · `'auto'`   —— 只有后台自动备份这么传，写 `last_backup`；
    · `'manual'` —— 默认值。管理端「立即备份」/CLI/部署脚本都算手动，
                   写 `last_backup_manual`，**不推自动锚**。

    旧实现只有一个锚点、任何来源都推，结果部署备份把自动备份的到期时间一路
    后推（2026-11-24/25 实证：5 次部署备份让自动备份整整延后两天）。默认给
    `'manual'` 是刻意的：新增调用方忘了传参也不会污染自动门控。
    """
    with storage_lock:
        password = backup_password()
        if not password:
            # 明文备份包里还带着 secret.key，等于把整部私密历史的钥匙一起打包。
            # 没有口令就不备份——静悄悄生成明文包比不备份危险得多。
            raise BackupRefused('未设置 BACKUP_PASSWORD，已跳过本次备份')
        target = db.DATA / 'backups' / ('backup-' + dt.datetime.now(dt.timezone.utc).strftime('%Y%m%d-%H%M%S-') + db.uid()[:6] + '.zip')
        target = target.with_name(target.name + '.enc')
        # 空间预检：备份包约等于「数据库 + 全部媒体」的体积，压缩后通常略小。
        # 曾在磁盘写满时留下 33 个 ~1GB 的 .partial 把 31G 吃干（2026-11-07），
        # 所以宁可提前拒绝，也不要写到一半失败。
        need = _estimate_backup_bytes(target.parent)
        tmp_dir = db.DATA / 'tmp'
        tmp_dir.mkdir(parents=True, exist_ok=True)
        avail = min(shutil.disk_usage(target.parent).free, shutil.disk_usage(tmp_dir).free)
        if avail < need:
            # 先尝试回收已释放租约的中断工作区（如上次 OOM/断电留下的残骸），再复测一次。
            backup_health.cleanup_interrupted(min_age=60)
            avail = min(shutil.disk_usage(target.parent).free, shutil.disk_usage(tmp_dir).free)
        if avail < need:
            raise BackupRefused(
                f'磁盘空间不足，已跳过备份：需要约 {need // 1048576}MB，'
                f'仅剩 {avail // 1048576}MB')
        with backup_health.workspace(target.parent, '.building-') as tmp:
            temp_target = Path(tmp) / 'snapshot.partial'
            snapshot = Path(tmp) / 'love.db'
            with connect() as source:
                destination = sqlite3.connect(snapshot)
                try:
                    source.backup(destination)
                finally:
                    destination.close()
            # 生理期在独立的 period.db：备份必须把它一起带走，否则"恢复出来的世界"
            # 会凭空少掉一个人的全部周期记录。老版本留下的包没有这个文件，照常恢复。
            period_snapshot = Path(tmp) / 'period.db'
            has_period = period.db_path().is_file()
            if has_period:
                period.copy_file(period_snapshot)
            try:
                # 2.6.0 性能段 P9：包级默认 DEFLATED（db/manifest/secret.key.enc
                # 文本与 SQLite 需要压缩）；媒体条目逐条 ZIP_STORED——JPEG/MP4
                # 已是压缩格式，deflate 只能再榨 0-2% 却把 GB 级媒体在 NAS CPU
                # 上过一遍 zlib。恢复侧按条目自带压缩类型解压，无兼容问题。
                with zipfile.ZipFile(temp_target, 'w', zipfile.ZIP_DEFLATED, allowZip64=True) as archive:
                    archive.write(snapshot, 'love.db')
                    if has_period:
                        archive.write(period_snapshot, 'period.db')
                    # 主密钥单独再加密一遍：外层整包加密防止"备份被拷走即可读"，
                    # 这一层保证即使有人只拿到包内文件，也解不开私密记录
                    archive.writestr('secret.key.enc',
                                     encrypt_bytes((db.DATA / 'secret.key').read_bytes(), password))
                    archive.writestr('manifest.json', dumps({'version': MANIFEST_VERSION, 'created': now(), 'has_period': has_period}))
                    reader = sqlite3.connect(snapshot)
                    reader.row_factory = sqlite3.Row   # 下面按列名取 zone/mime
                    try:
                        media_rows = reader.execute('SELECT id,ext,preview,mime,created,zone,music_file,attached,size FROM media').fetchall()
                    finally:
                        reader.close()
                    seen_entries = set()
                    for m in media_rows:
                        music = m['zone'] == 'music' and m['music_file']
                        folder = db.media_dir(m['zone'], m['mime'], m['created'])
                        src = db.original_path(m)
                        if src.is_file() and not src.is_symlink():
                            name = 'media/music/' + src.name if music else 'media/' + src.name
                            if name in seen_entries:
                                raise BackupRefused('备份媒体条目重名冲突，已停止备份：' + m['id'])
                            seen_entries.add(name)
                            archive.write(src, name, compress_type=zipfile.ZIP_STORED)
                            if m['attached'] and archive.getinfo(name).file_size != m['size']:
                                raise BackupRefused('媒体原件大小不符，已停止备份：' + m['id'])
                        elif m['attached']:
                            raise BackupRefused('媒体原件缺失，已停止备份：' + m['id'])
                        if not music:
                            extras = {m['preview']} if m['preview'] else set()
                            if m['mime'].startswith('video/'):
                                extras.add(m['id'] + '.preview.jpg')
                            for name in sorted(extras):
                                if Path(name).name != name or '\\' in name:
                                    raise BackupRefused('无效预览文件名')
                                preview = folder / name
                                entry = 'media/' + name
                                if preview.is_file() and not preview.is_symlink() and entry not in seen_entries:
                                    seen_entries.add(entry)
                                    archive.write(preview, entry, compress_type=zipfile.ZIP_STORED)
                    bubbles_root = db.DATA / 'bubbles'
                    if bubbles_root.is_dir():
                        for bpath in sorted(bubbles_root.rglob('*')):
                            if bpath.is_file() and not bpath.is_symlink():
                                rel = bpath.relative_to(bubbles_root).as_posix()
                                archive.write(bpath, 'bubbles/' + rel,
                                              compress_type=zipfile.ZIP_STORED)
                # 口令已在入口校验过，这里必然走加密分支：产物永远是 .zip.enc
                encrypted = encrypt_file(temp_target, password)
                temp_target.unlink(missing_ok=True)
                encrypted.chmod(0o600)
                try:
                    verify_backup(encrypted, password, expected_key=(db.DATA / 'secret.key').read_bytes())
                except Exception as exc:
                    raise BackupRefused('隔离恢复验证失败，本次未发布，请检查备份、密钥及可用空间') from exc
                sha = backup_health.digest(encrypted)
                encrypted.replace(target)
                backup_health.fsync_dir(target.parent)
                backup_health.publish(target, sha, anchor)
                return target
            finally:
                temp_target.unlink(missing_ok=True)


def user_export(user_id):
    # Build export from the same visibility checks used by the application, never a raw DB dump.
    path = db.DATA / 'tmp' / (db.uid() + '.zip')
    with storage_lock, connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        records = [serialize(c, r, user_id) for r in c.execute('SELECT * FROM records ORDER BY created')
                   if db.visible_record(c, r, user_id, hidden_albums)]
        # 生理期在独立的 period.db：导出「我们的回忆」时不能少掉这一块
        records.extend(period.rows_for(user_id))
        records.sort(key=lambda item: item['created'])
        mids = {mid for r in records for mid in r['body'].get('media', [])}
        users = [{k: u[k] for k in ('id', 'name')} for u in c.execute('SELECT * FROM users')]
        try:
            with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED, allowZip64=True) as archive:
                archive.writestr('records.json', dumps({'version': 1, 'space': db.setting(c, 'space'), 'users': users, 'records': records}))
                sections = []
                for record in records:
                    body = record['body']
                    content = html.escape(body.get('content', '')).replace('\n', '<br>')
                    title = body.get('title', '')
                    date = body.get('date', '')
                    if record['kind'] == 'period' and body.get('start'):
                        title = title or f"经期 {body['start']}"
                        date = date or body['start']
                    attachments = []
                    for mid in body.get('media', []):
                        media = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
                        # 附件可能已被孤儿清理回收（记录里的引用还在）：导出整包不能因此 500
                        if media:
                            attachments.append(f'<a href="media/{mid}{media["ext"]}">{html.escape(media["name"])}</a>')
                    sections.append(f'<article><small>{html.escape(record["kind"])} · {html.escape(date)}</small><h2>{html.escape(title)}</h2><p>{content}</p>{" · ".join(attachments)}</article>')
                archive.writestr('回忆.html', '<!doctype html><meta charset="utf-8"><title>我们的回忆</title><style>body{max-width:800px;margin:40px auto;font:16px/1.8 sans-serif;padding:20px}article{border-bottom:1px solid #ddd;padding:20px 0}small{color:#888}</style><h1>我们的回忆</h1>' + ''.join(sections))
                for mid in mids:
                    media = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
                    if not media:
                        continue
                    source = db.original_path(media)
                    if source.is_file():
                        archive.write(source, 'media/' + mid + media['ext'])
        except Exception:
            path.unlink(missing_ok=True)
            raise
    return path


def _prepare_restored_media(conn, destination):
    """旧包和新包都平铺普通媒体。已定区的记录不会再由启动迁移搬家。"""
    columns = {row[1] for row in conn.execute('PRAGMA table_info(media)')}
    if not {'id', 'ext', 'size'} <= columns:
        return
    has_layout = {'zone', 'mime', 'created'} <= columns
    root = destination / 'media'
    rows = conn.cursor()
    rows.row_factory = sqlite3.Row
    for row in rows.execute('SELECT * FROM media'):
        mid = row['id']
        zone = row['zone'] if has_layout else ''
        music = row['music_file'] if zone == 'music' and 'music_file' in columns else None
        original = music or (mid + row['ext'])
        names = {original}
        if 'preview' in columns and row['preview']:
            names.add(row['preview'])
        if has_layout and row['mime'].startswith('video/'):
            names.add(mid + '.preview.jpg')
        for name in names:
            if not name or Path(name).name != name or name in ('.', '..') or '\\' in name:
                raise ValueError('备份媒体文件名无效')
        # 无分区的旧记录留给启动迁移按引用关系分类。命名原曲已在 music 目录。
        folder = root
        if zone:
            folder = db.media_dir_at(destination, zone, row['mime'], row['created'])
            for name in names:
                if music and name == original:
                    continue
                src, dst = root / name, folder / name
                if src.is_file():
                    if dst.exists():
                        raise ValueError('恢复媒体路径冲突：' + mid)
                    folder.mkdir(parents=True, exist_ok=True)
                    src.rename(dst)
        path = folder / original
        if ('attached' not in columns or row['attached']) and (
                not path.is_file() or path.stat().st_size != row['size']):
            raise ValueError('备份媒体原件缺失或大小不符：' + mid)


def _verify_restored_payload(restored: Path, raw_key: bytes) -> dict:
    """用恢复目录里的 secret.key 真实校验核心表可读性与加密记录/渠道配置可解密性。"""
    from .security import (
        PURPOSE_CHANNEL_CONFIG,
        decrypt_with_key_fallback,
        private_record_decrypt_with_key,
    )
    encrypted_checked = 0
    channels_checked = 0
    conn = sqlite3.connect(restored / 'love.db')
    conn.row_factory = sqlite3.Row
    try:
        tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if not {'users', 'records', 'media', 'settings'} <= tables:
            raise ValueError('恢复数据库缺少核心表')
        users = conn.execute('SELECT count(*) FROM users').fetchone()[0]
        records = conn.execute('SELECT count(*) FROM records').fetchone()[0]
        media = conn.execute('SELECT count(*) FROM media').fetchone()[0]
        placeholders = ','.join('?' * len(db.ENCRYPTED))
        for row in conn.execute(
            f'SELECT id,kind,body FROM records WHERE kind IN ({placeholders})',
            tuple(db.ENCRYPTED),
        ):
            payload = json.loads(row['body'])
            if isinstance(payload, dict) and '_private_record' in payload:
                json.loads(private_record_decrypt_with_key(
                    raw_key, row['id'], row['kind'], payload['_private_record']))
                encrypted_checked += 1
        if 'channels' in tables:
            for row in conn.execute('SELECT config FROM channels'):
                if row['config']:
                    json.loads(decrypt_with_key_fallback(
                        raw_key, PURPOSE_CHANNEL_CONFIG, str(row['config']).encode()))
                    channels_checked += 1
    finally:
        conn.close()
    period_records = 0
    extra_db = restored / 'period.db'
    has_period = extra_db.is_file()
    if has_period:
        pconn = sqlite3.connect(extra_db)
        pconn.row_factory = sqlite3.Row
        try:
            for row in pconn.execute('SELECT id,kind,body FROM period'):
                period_records += 1
                payload = json.loads(row['body'])
                if isinstance(payload, dict) and '_private_record' in payload:
                    json.loads(private_record_decrypt_with_key(
                        raw_key, row['id'], row['kind'], payload['_private_record']))
                    encrypted_checked += 1
        finally:
            pconn.close()
    return {
        'verified': True,
        'period': has_period,
        'users': users,
        'records': records,
        'media': media,
        'period_records': period_records,
        'encrypted_checked': encrypted_checked,
        'channels_checked': channels_checked,
    }


def verify_backup(source, password, *, expected_key=None):
    """在数据卷的私有临时目录中执行真实恢复，退出时清除解密文件。"""
    source = Path(source)
    if source.is_symlink() or not source.is_file() or not is_encrypted(source):
        raise ValueError('校验需要完整加密备份')
    with storage_lock, backup_health.workspace(db.DATA / 'tmp', 'verify-') as tmp:
        restored = Path(tmp) / 'restored'
        restore_backup(source, restored, password)
        key = (restored / 'secret.key').read_bytes()
        from cryptography.fernet import Fernet
        Fernet(key)
        if expected_key is not None and key != expected_key:
            raise ValueError('恢复密钥不一致')
        return _verify_restored_payload(restored, key)


def restore_backup(source, destination, password=''):
    destination = Path(destination).resolve()
    if destination.exists() and any(destination.iterdir()):
        raise ValueError('恢复目标必须是新的空目录；停止旧服务后再切换 DATA_DIR')
    destination.mkdir(parents=True, exist_ok=True)
    # 校验通过前不把数据库和密钥放进可启动位置，失败后原目录可直接重试。
    with tempfile.TemporaryDirectory(dir=destination) as tmp:
        staging = Path(tmp)
        _restore_into(Path(source), staging, password)
        for entry in sorted(staging.iterdir(), key=lambda p: p.name == "love.db"):
            entry.rename(destination / entry.name)


def _restore_into(source, destination, password):
    if is_encrypted(source):
        if not password:
            raise ValueError('该备份已加密，请通过 --password 提供备份密码')
        # 解密前预检临时目录所在卷剩余空间，避免把磁盘写满后再失败。
        if source.stat().st_size > shutil.disk_usage(destination.parent).free:
            raise ValueError('恢复空间不足')
        with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
            plain = Path(tmp) / 'decrypted.zip'
            # 流式解密：旧写法 plain.write_bytes(decrypt_bytes(source, password))
            # 会把整个包读进内存，和 encrypt_file 一样会 OOM（2026-11-07 事故同源）。
            decrypt_file(source, plain, password)
            with zipfile.ZipFile(plain) as archive:
                _extract_backup(archive, destination, password)
    else:
        with zipfile.ZipFile(source) as archive:
            _extract_backup(archive, destination, password)
    conn = sqlite3.connect(destination / 'love.db')
    try:
        if conn.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
            raise ValueError('备份数据库完整性检查失败')
        _prepare_restored_media(conn, destination)
        # 副本记录只适用于原存储卷。恢复后不能从新实例重放旧的复制任务。
        if conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='settings'").fetchone():
            conn.execute('DELETE FROM settings WHERE key=?', (backup_health.HISTORY,))
        conn.execute('DELETE FROM sessions')
        conn.execute('DELETE FROM invites')
        conn.execute("UPDATE deliveries SET status='failed',error='恢复后暂停历史通知，请按需重试' WHERE status IN ('pending','sending')")
        conn.commit()
    finally:
        conn.close()
    # 生理期分库：老备份里没有这个文件，那就留给启动时的自动迁移去搬（主库里还留着那些行）
    extra_db = destination / 'period.db'
    if extra_db.is_file():
        conn = sqlite3.connect(extra_db)
        try:
            if conn.execute('PRAGMA integrity_check').fetchone()[0] != 'ok':
                raise ValueError('生理期数据库完整性检查失败')
            conn.commit()
        finally:
            conn.close()
        extra_db.chmod(0o600)
    (destination / 'secret.key').chmod(0o600)
    for folder in ('backups', 'tmp'):
        (destination / folder).mkdir(exist_ok=True)


def _extract_backup(archive, destination, password=''):
    names = set(archive.namelist())
    if 'manifest.json' not in names:
        raise ValueError('不是完整的恋爱空间备份')
    if len(names) != len(archive.infolist()) or archive.getinfo('manifest.json').file_size > 65536:
        raise ValueError('备份条目重复或清单异常')
    manifest = json.loads(archive.read('manifest.json'))
    version = manifest.get('version')
    if manifest.get('has_period') and 'period.db' not in names:
        raise ValueError('备份缺少生理期数据库')
    # v1 的包里是裸 secret.key，v2 起改成 secret.key.enc。两种都要能恢复，
    # 否则升级后会发现自己攒的老备份全成废纸。
    if version == 1:
        required = {'love.db', 'secret.key', 'manifest.json'}
    elif version == MANIFEST_VERSION:
        required = {'love.db', 'secret.key.enc', 'manifest.json'}
    else:
        raise ValueError('不支持此备份版本')
    if not required.issubset(names):
        raise ValueError('不是完整的恋爱空间备份')
    if version == MANIFEST_VERSION and not password:
        # 必须在落盘前就问口令，别解压一半才发现解不开
        raise ValueError('这份备份的主密钥是加密的，请提供备份密码')
    for item in archive.infolist():
        name = item.filename
        if (name not in {'love.db', 'period.db', 'secret.key', 'secret.key.enc', 'manifest.json'}
                and not name.startswith('media/')
                and not name.startswith('bubbles/')):
            raise ValueError('备份包含未知文件')
        if stat.S_ISLNK((item.external_attr >> 16) & 0o170000):
            raise ValueError('备份包含不安全的链接条目')
        if not (destination / name).resolve().is_relative_to(destination) or '\\' in name:
            raise ValueError('备份路径不安全')
    if sum(i.file_size for i in archive.infolist()) > shutil.disk_usage(destination).free:
        raise ValueError('恢复空间不足')
    archive.extractall(destination)
    if version == MANIFEST_VERSION:
        enc = destination / 'secret.key.enc'
        (destination / 'secret.key').write_bytes(decrypt_blob(enc.read_bytes(), password))
        enc.unlink()
        (destination / 'secret.key').chmod(0o600)


def backup_bytes(directory: Path) -> int:
    """统计本地已完成的备份，不跟随链接，允许清理任务并发删除文件。"""
    if directory.is_symlink() or not directory.is_dir():
        return 0
    total = 0
    for path in directory.iterdir():
        if not path.name.endswith(('.zip', '.zip.enc')):
            continue
        try:
            info = path.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISREG(info.st_mode):
            total += info.st_size
    return total
