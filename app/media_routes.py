"""附件上传、断点续传与文件读取。"""
import hashlib
import logging
import os
import re
from pathlib import Path

from fastapi import APIRouter, Depends, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from PIL import Image
from starlette.staticfiles import NotModifiedResponse

from . import db, exif_meta, upload_parts
from .db import connect, now, uid
from .security import current_user, rate_limit

router = APIRouter()


MIME_EXT = {'image/jpeg': '.jpg', 'image/png': '.png', 'image/webp': '.webp', 'image/gif': '.gif',
            'image/heic': '.heic', 'image/heif': '.heif', 'video/mp4': '.mp4', 'video/quicktime': '.mov',
            'video/webm': '.webm', 'audio/webm': '.webm', 'audio/ogg': '.ogg', 'audio/mp4': '.m4a',
            'audio/flac': '.flac', 'audio/mpeg': '.mp3', 'audio/wav': '.wav', 'audio/x-wav': '.wav', 'audio/aac': '.aac'}

# 音视频魔数嗅探：MP4/MOV 是 `....ftyp`，WebM/Matroska 是 EBML，MP3 常带 ID3（也可能裸帧），
# WAV 是 RIFF....WAVE，OGG 是 OggS，AAC 通常是 ADTS（12 位同步字 0xFFF）
_MEDIA_SNIFF = {
    'video/mp4': lambda b: b[4:8] == b'ftyp',
    'video/quicktime': lambda b: b[4:8] == b'ftyp' or b[4:8] == b'moov' or b[4:8] == b'wide',
    'video/webm': lambda b: b[:4] == b'\x1a\x45\xdf\xa3',
    'audio/webm': lambda b: b[:4] == b'\x1a\x45\xdf\xa3',
    'audio/ogg': lambda b: b[:4] == b'OggS',
    'audio/wav': lambda b: b[:4] == b'RIFF' and b[8:12] == b'WAVE',
    'audio/x-wav': lambda b: b[:4] == b'RIFF' and b[8:12] == b'WAVE',
    'audio/flac': lambda b: b[:4] == b'fLaC',
    'audio/mpeg': lambda b: b[:3] == b'ID3' or (len(b) > 1 and b[0] == 0xFF and (b[1] & 0xE0) == 0xE0),
    'audio/aac': lambda b: len(b) > 1 and b[0] == 0xFF and (b[1] & 0xF0) == 0xF0,
    'audio/mp4': lambda b: b[4:8] == b'ftyp',
}


def sniff_media(path, mime):
    """校验文件真实类型。没有嗅探规则的类型（如 images 已由 PIL 校验）一律放过。

    只对已知魔数的格式做判断——宁可对陌生容器宽松，也不要因为容器变体把正常文件拒掉。
    """
    check = _MEDIA_SNIFF.get(mime)
    if not check:
        return True
    try:
        with path.open('rb') as f:
            return check(f.read(32))
    except OSError:
        return False


def _chunk_paths(user, digest, total, mime, filename, gps_lat, gps_lng):
    key = hashlib.sha256(db.dumps([user['id'], digest, total, mime, filename,
                                    gps_lat, gps_lng]).encode()).hexdigest()
    partial = db.DATA / 'tmp' / ('resume-' + key + '.part')
    receipt = partial.with_suffix('.done')
    return key, partial, receipt


def _completed_id(receipt, user):
    try:
        with receipt.open('rb') as stream:
            raw = stream.read(33)
    except FileNotFoundError:
        return None
    if not re.fullmatch(rb'[0-9a-f]{32}', raw):
        return None
    mid = raw.decode('ascii')
    with connect() as c:
        row = c.execute('SELECT * FROM media WHERE id=? AND owner=? AND attached=0',
                        (mid, user['id'])).fetchone()
    if row and db.original_path(row).is_file():
        return mid
    return None


def _discard(path):
    try:
        path.unlink(missing_ok=True)
    except OSError:
        # 清理失败不改变已提交的响应，也不掩盖原始异常。后台会回收过期分片。
        logging.getLogger('love.space').warning('上传文件清理失败', exc_info=True)


@router.post('/api/media/chunk/status')
def chunk_status(body: dict, user=Depends(current_user)):
    digest, total = body.get('digest'), body.get('total')
    mime, name = body.get('mime'), body.get('filename')
    if (not isinstance(digest, str) or not re.fullmatch('[a-f0-9]{64}', digest)
            or type(total) is not int or not 0 < total <= int(os.getenv('MAX_UPLOAD_MB', '250')) * 1024**2
            or not isinstance(mime, str) or mime not in MIME_EXT or not isinstance(name, str)):
        raise HTTPException(422, '续传参数错误')
    key, partial, receipt = _chunk_paths(user, digest, total, mime, name,
                                         body.get('gps_lat'), body.get('gps_lng'))
    with upload_parts.lock_for(key):
        mid = _completed_id(receipt, user)
        if mid:
            return {'offset': total, 'id': mid}
        try:
            pos = partial.stat().st_size
        except FileNotFoundError:
            pos = 0
        # 完整分片尚无回执时仍须由上传接口做最终校验。
        return {'offset': pos if pos < total else 0}


@router.post('/api/storage/clear-partials')
def clear_partials(user=Depends(current_user)):
    if not user['admin']:
        raise HTTPException(403, '需要管理员账号')
    return upload_parts.usage(clean=True)


@router.post('/api/media/chunk')
def media_chunk(request: Request, digest: str = Form(...), total: int = Form(...),
                offset: int = Form(...), file: UploadFile = File(...),
                gps_lat: str | None = Form(None), gps_lng: str | None = Form(None),
                user=Depends(current_user)):
    from starlette.datastructures import Headers
    if not re.fullmatch('[a-f0-9]{64}', digest) or offset < 0 or offset >= total:
        raise HTTPException(422, '分片参数错误')
    if total > int(os.getenv('MAX_UPLOAD_MB', '250')) * 1024 * 1024:
        raise HTTPException(413, '文件超过允许大小')
    mime = (file.content_type or '').split(';')[0].lower()
    if mime not in MIME_EXT:
        raise HTTPException(422, '不支持的媒体类型')
    buf = file.file.read(2 * 1024 * 1024 + 1)
    if not buf or len(buf) > 2 * 1024 * 1024 or offset + len(buf) > total:
        raise HTTPException(422, '分片长度错误')
    key, partial, receipt = _chunk_paths(user, digest, total, mime, file.filename, gps_lat, gps_lng)
    with upload_parts.lock_for(key):
        mid = _completed_id(receipt, user)
        if mid:
            return {'offset': total, 'id': mid}
        receipt.unlink(missing_ok=True)
        pos = partial.stat().st_size if partial.exists() else 0
        if pos > total:
            partial.unlink()
            pos = 0
        if pos != offset and pos != total:
            return {'offset': pos}
        if not pos:
            rate_limit(request, 'upload-start', 30, 300)
        if pos < total:
            try:
                with partial.open('ab') as out:
                    out.write(buf)
                    out.flush()
                    pos = out.tell()
            except OSError as exc:
                # 半片写入失败（如磁盘满/IO 抖动）时截断回原断点，避免损坏后续续传。
                try:
                    if partial.is_file() and partial.stat().st_size != pos:
                        with partial.open('r+b') as fix:
                            fix.truncate(pos)
                except OSError:
                    pass
                raise HTTPException(503, '分片写入失败，请检查存储空间后重试') from exc
        if pos < total:
            return {'offset': pos}
        try:
            with partial.open('rb') as stream:
                actual = hashlib.sha256()
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    actual.update(block)
                if actual.hexdigest() != digest:
                    raise HTTPException(422, '文件已变更，请重新上传')
                stream.seek(0)
                complete = UploadFile(stream, filename=file.filename, headers=Headers({'content-type': mime}))
                result = _save_upload(request, complete, gps_lat, gps_lng, user, receipt)
        except HTTPException as exc:
            # 无效内容重试仍会失败，关闭文件再清理。限流和暂时的写入错误保留断点。
            if exc.status_code in (413, 422):
                _discard(partial)
            raise
        _discard(partial)
        return {**result, 'offset': total}


@router.post('/api/media')
def upload(
    request: Request,
    file: UploadFile = File(...),
    gps_lat: str | None = Form(default=None),
    gps_lng: str | None = Form(default=None),
    user=Depends(current_user),
):
    return _save_upload(request, file, gps_lat, gps_lng, user)


def _save_upload(request, file, gps_lat, gps_lng, user, receipt=None):
    # 上传是最容易误触循环、也最容易撑爆磁盘的操作，单独一个宽松的桶（不防人，防手滑）
    rate_limit(request, 'upload', 30, 300)
    mime = (file.content_type or '').split(';')[0].lower()
    if mime not in MIME_EXT:
        raise HTTPException(422, '暂不支持这种文件，请使用照片、音频或视频')
    mid = uid()
    ext = MIME_EXT[mime]
    folder = db.media_dir('', mime, now())   # 未归类上传落 inbox
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / (mid + ext)
    size = 0
    try:
        with path.open('wb') as f:
            while chunk := file.file.read(1024 * 1024):
                size += len(chunk)
                if size > int(os.getenv('MAX_UPLOAD_MB', '250')) * 1024 * 1024:
                    raise HTTPException(413, '文件超过允许大小')
                f.write(chunk)
        if size == 0:
            raise HTTPException(422, '文件为空')
        if mime.startswith('image/'):
            try:
                with Image.open(path) as im:
                    im.verify()
            except Exception:
                # HEIC 在无 pillow-heif 时 verify 失败，但仍保留原文件交由 worker 处理
                if mime not in {'image/heic', 'image/heif'}:
                    raise HTTPException(422, '图片文件损坏，请重新选择')
        else:
            # 音视频以前完全信任客户端声明的 Content-Type：任意字节只要声明成
            # video/mp4 就能入库回显。按图片 verify 的先例，嗅探魔数。
            if not sniff_media(path, mime):
                raise HTTPException(422, '文件内容与声明的类型不符，请重新选择')
        # 2.9.2/2.9.4 图片地图：EXIF 优先，无 EXIF GPS 时按 parse_client_gps 采信端侧 MediaStore 坐标；
        # 只读文件头；坐标非法或提取失败一律降级 None 且不阻断上传。
        taken_at = final_lat = final_lng = gps_source = None
        scanned = 0
        if mime.startswith('image/'):
            meta = exif_meta.extract_image_exif(path)
            taken_at = meta.get('taken_at')
            exif_lat = meta.get('gps_lat')
            exif_lng = meta.get('gps_lng')
            if exif_lat is not None and exif_lng is not None:
                final_lat, final_lng, gps_source = exif_lat, exif_lng, 'exif'
            else:
                c_lat, c_lng = exif_meta.parse_client_gps(gps_lat, gps_lng)
                if c_lat is not None and c_lng is not None:
                    final_lat, final_lng, gps_source = c_lat, c_lng, 'mediastore'
            scanned = 1 if (taken_at is not None or final_lat is not None) else 2
        with connect() as c:
            c.execute('INSERT INTO media(id,owner,name,mime,size,ext,created,'
                      'taken_at,gps_lat,gps_lng,gps_source,exif_scanned) '
                      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                      (mid, user['id'], Path(file.filename or '记录').name[:200], mime, size, ext,
                       now(), taken_at, final_lat, final_lng, gps_source, scanned))
            # 同一分片锁内先写回执，再提交数据库。写入失败由 connect 回滚，
            # 保留完整分片以便重试。进程中断留下的回执仍须校验数据库和原件。
            if receipt is not None:
                try:
                    receipt.write_text(mid, encoding='ascii')
                except OSError as exc:
                    raise HTTPException(503, '续传回执保存失败，请稍后重试') from exc
    except Exception as e:
        if receipt is not None:
            _discard(receipt)
        _discard(path)
        if isinstance(e, HTTPException):
            raise
        if isinstance(e, OSError):
            raise HTTPException(503, '存储写入失败，请检查空间后重试') from e
        if receipt is not None:
            raise HTTPException(503, '分片保存失败，请稍后重试') from e
        raise HTTPException(422, '文件无法读取，请重新选择')
    return {'id': mid, 'mime': mime, 'name': file.filename, 'status': 'pending'}


@router.get('/media/{mid}')
def media(mid: str, request: Request, preview: bool = False, poster: bool = False, download: bool = False, user=Depends(current_user)):
    with connect() as c:
        if not db.media_visible(c, mid, user['id']):
            raise HTTPException(404, '附件不存在')
        row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
    if poster:
        # 视频封面：转码时抽出的首帧图；旧视频可能没有，404 由前端黑底兜底
        filename = mid + '.preview.jpg'
    else:
        filename = row['preview'] if preview and row['preview'] else mid + row['ext']
    path = db.media_dir(row['zone'], row['mime'], row['created']) / filename
    if filename == mid + row['ext']:
        path = db.original_path(row)
    if path.is_symlink() or not path.is_file():
        raise HTTPException(404, '附件文件不存在，请检查存储')
    if filename.endswith('.preview.jpg'):
        mime_type = 'image/jpeg'
    elif filename.endswith('.preview.mp4'):
        mime_type = 'video/mp4'
    elif filename.endswith('.preview.m4a'):
        mime_type = 'audio/mp4'
    else:
        mime_type = row['mime']
    response = FileResponse(path, media_type=mime_type,
                            filename=row['name'] if download else None,
                            content_disposition_type='attachment' if download else 'inline')
    return _conditional(response, request, path)


def _conditional(response: FileResponse, request: Request, path: Path):
    """给 FileResponse 补上条件请求（If-None-Match / If-Modified-Since）→ 304。

    Starlette 把「要不要回 304」的逻辑写在 StaticFiles 里，FileResponse 自己不做：
    浏览器老老实实带着 If-None-Match 回来，服务端还是把整张图重发一遍。
    附件动辄几 MB，而中间件给 /media/ 的策略是 must-revalidate（每次都要校验），
    不补这一步就等于每刷一次聊天都把整屏图片重下一遍，缓存头写得再好也白搭。
    这里复用 Starlette 自己的判断函数（它的方法体只用参数、不碰 self），
    免得手写 ETag 比较逻辑，将来跟上游语义分叉。
    """
    response.set_stat_headers(path.stat())
    if StaticFiles.is_not_modified(None, response.headers, request.headers):
        # 304 只带 etag/last-modified/cache-control 这些缓存相关头，不带响应体
        return NotModifiedResponse(response.headers)
    return response
