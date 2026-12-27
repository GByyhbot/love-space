import asyncio
import datetime as dt
import json
import logging
import os
import re
import shutil
import subprocess
import tempfile
import socket
import threading
import time
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import urlparse

import httpx

from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.middleware.gzip import GZipMiddleware

from . import db
from .request_context import access, proxy_rules
from .http_policy import protection
from . import trip_routes
from . import dramas
from . import asr as asr_mod
from . import watch_shared
from . import account_routes, event_routes, interaction_routes, record_routes, space_routes
from . import album_routes, backup_routes, media_routes, music_routes
from . import channel_routes, import_routes, overview_routes, peer_routes
from .channel_routes import EVENTS as EVENTS  # 保留 app.main.EVENTS 兼容入口
from .channel_routes import nudge_worker
from . import report_routes
from . import validation
from . import period
from . import music_login
from . import net_guard
from .config import APK_VERSION, BUILD_ID, WEB_VERSION, SPACE_ROUTES
from .db import connect, now
from .security import PURPOSE_POSE_AI, cipher, current_user


@asynccontextmanager
async def lifespan(app):
    proxy_rules()  # 配置出错时在启动阶段停止，避免意外放行
    db.init()
    cipher()
    try:
        moved = db.migrate_media_layout()
        if moved:
            logging.getLogger('love').info('媒体目录归位：%d 个文件迁移到分类子目录', moved)
    except Exception:
        # 迁移失败不该让整个应用起不来，但要留下原因——否则磁盘满/权限错会以
        # "附件莫名 404" 的形式出现，排查时一点线索都没有
        logging.getLogger('love').exception('媒体目录迁移失败，旧布局的附件可能不可访问')
    # 生理期独立库：建表 + 把主库里遗留的 period 行搬过去（幂等，搬完就没有可搬的了）
    try:
        period.init()
        moved = period.migrate_from_main()
        if moved:
            logging.getLogger('love').info('生理期已迁入独立库 period.db：%d 条', moved)
    except Exception:
        # 迁不动就退回到主库读取（接口两头都查），不能因为搬库失败让健康数据"消失"
        logging.getLogger('love').exception('生理期迁库失败，暂时仍从主库读取')
    # 2.4.11 媒体库隔离：存量 zone='' 的行定区搬家（必须在 worker 启动前，
    # 否则转码线程可能按旧路径找文件）。失败不阻断启动，但要留下原因。
    try:
        report = db.migrate_media_zones()
        logging.getLogger('love').info(
            '媒体 zone 迁移：%s，缺失跳过 %d 个，manifest %s（%d 条），文件数 %d→%d（对账%s）',
            {k: v for k, v in report['moved_by_zone'].items() if v},
            report['missing'], report['manifest'], report['manifest_entries'],
            report['total_before'], report['total_after'], '平' if report['balanced'] else '不平！停报')
        if not report['balanced']:
            logging.getLogger('love').error('媒体 zone 迁移前后文件总数不平——停手核对 manifest，勿回滚镜像')
    except Exception:
        logging.getLogger('love').exception('媒体 zone 迁移失败，未归类的附件仍在 inbox')
    try:
        alb_rep = db.migrate_album_only_media()
        if alb_rep['moved_rows'] or alb_rep['moved_files']:
            logging.getLogger('love').info(
                '直传相册媒体迁移：%d 条记录、%d 个文件迁入 album 目录，缺失 %d，文件数 %d→%d（对账%s）',
                alb_rep['moved_rows'], alb_rep['moved_files'], alb_rep['missing'],
                alb_rep['total_before'], alb_rep['total_after'],
                '平' if alb_rep['balanced'] else '不平！停报')
    except Exception:
        logging.getLogger('love').exception('直传相册媒体迁移失败，既有文件仍保留在 timeline')
    from .music_drop import flatten_library
    flatten_library()
    stop = threading.Event()
    from .worker import run
    worker = None
    if os.getenv('RUN_WORKER', 'true') == 'true':
        worker = threading.Thread(target=run, args=(stop,), daemon=True)
        worker.start()
    # 2.4.12 投放夹：启动时扫一次（worker 未启用时也要扫，故不挂在 worker 线程里）
    try:
        from .music_drop import scan_once
        report = scan_once()
        if report['imported']:
            logging.getLogger('love').info('启动投放夹入库 %d 首', report['imported'])
    except Exception:
        logging.getLogger('love').exception('启动投放夹扫描失败')
    yield
    stop.set()
    if worker:
        await asyncio.to_thread(worker.join, 15)


app = FastAPI(title='恋爱空间', lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)
# 2.8.8 汉化批：422 校验错误一律中文口径，且响应体不带 input 回显（密码原文不许外泄）
app.add_exception_handler(RequestValidationError, validation.validation_exception_handler)
app.include_router(music_login.router)
app.include_router(report_routes.router)  # 情侣主动报备（P0）：/api/peer/report、/ack、/report-presets


class SelectiveGZip(GZipMiddleware):
    """gzip 压缩，但放过 SSE 与已压缩的二进制流。

    GZipMiddleware 对没有 content-length 的响应是"边收边压"，这和 SSE 天然冲突：
    `data:` 帧会被攒在压缩缓冲区里（deflate 通常要几百字节到几 KB 才吐一次），
    心跳和实时提醒就全失去了意义。视频/图片本来就是压缩格式，再 gzip 只是白烧 CPU，
    而且压缩过的流不支持 Range，视频拖动进度条会直接坏掉。
    """

    PASSTHROUGH = ('/api/events', '/media/', '/api/export', '/api/music/stream',
                   '/api/watch/stream', '/api/watch/part', '/api/watch/image', '/api/drama-part')

    async def __call__(self, scope, receive, send):
        if scope['type'] == 'http' and scope['path'].startswith(self.PASSTHROUGH):
            await self.app(scope, receive, send)
            return
        await super().__call__(scope, receive, send)


# 必须加在所有其它中间件之前注册？不需要：Starlette 里最后 add 的在最外层，
# 压缩在外层才能压到内层写完的响应体。
app.add_middleware(SelectiveGZip, minimum_size=1024)

log = logging.getLogger('love.space')


app.middleware('http')(protection)


# ---- APK 分发：站内静态副本优先，GitHub Release 兜底 -------------------------
# 本仓是私有的 → Release 资产对匿名请求一律 404，免认证的加速代理
# （ghfast.top / ghproxy 系、含 GitHub 原始地址）同样取不到，实测全挂。
# 所以默认改为下发站内副本 static/lovespace.apk：它随镜像发布、本来就在
# Cloudflare 隧道后面，手机点开即下，不依赖任何第三方代理。
# ?direct=1 仍指回 GitHub 原始地址，给自己留一个走 Release 页的口子。
APK_REPO = (os.getenv('APK_GITHUB_REPO') or 'GByyhbot/love-space').strip()
APK_PROXY = (os.getenv('APK_PROXY_PREFIX') or '').strip()  # 仓库公开后填代理前缀才有意义
_APK_STATIC_FILE = Path(__file__).resolve().parent.parent / 'static' / 'lovespace.apk'
# 2.8.1：正式版 Release 的资产名。apk-release.yml 打的是 app-v<版本> 标签 +
# 分 ABI 的 arm64 包，和 Capacitor 时代的 v<版本>/app-release.apk 完全不同。
APK_ASSET_NAME = (os.getenv('APK_ASSET_NAME') or 'app-arm64-v8a-release.apk').strip()


def _apk_github_url(ver=None):
    ver = ver or APK_VERSION
    # 2.8.1 治本：站内副本删除后 /apk/download 全靠这条直链，标签与资产名
    # 必须与 apk-release.yml 一致，否则 302 出去就是 404。
    return f'https://github.com/{APK_REPO}/releases/download/app-v{ver}/{APK_ASSET_NAME}'


def _apk_local_url():
    """站内副本地址。带 ?v= 版本号，规避 WebView / 浏览器对同名文件的旧缓存。"""
    return f'/static/lovespace.apk?v={APK_VERSION}'


_APK_NOTES_FILE = Path(__file__).resolve().parent.parent / 'static' / 'apk-notes.txt'


def _apk_notes():
    """本次更新的说明文字（维护在 static/apk-notes.txt，随发版手改即可）。"""
    try:
        return _APK_NOTES_FILE.read_text(encoding='utf-8').strip()[:800]
    except Exception:
        return ''


@app.get('/apk/download')
def apk_download(direct: int = 0):
    # 同源 302：WebView/Capacitor 只看到 /apk/download，不会拦外链导航
    if not direct and _APK_STATIC_FILE.exists():
        return RedirectResponse(_apk_local_url(), status_code=302)
    url = _apk_github_url()
    if not direct and APK_PROXY:
        url = APK_PROXY.rstrip('/') + '/' + url
    return RedirectResponse(url, status_code=302)


def _iso_or_null(ts):
    if not isinstance(ts, (int, float)) or ts <= 0:
        return None
    return dt.datetime.fromtimestamp(float(ts), dt.timezone.utc).isoformat()


def _backup_status(c):
    """2.8.2 P3：把备份门控摊开给人看。

    没有这几个字段时，判断「自动备份还活着吗」只能去 ls 备份目录猜相位
    ——2026-11-24 就是这么误判成「两天都漏跑」的。
    """
    auto = db.setting(c, 'last_backup')
    manual = db.setting(c, 'last_backup_manual')
    stamps = [float(v) for v in (auto, manual) if isinstance(v, (int, float)) and v > 0]
    newest = max(stamps) if stamps else None
    retry = db.setting(c, 'backup_retry_at') or 0
    due = float(auto) + 86400 if isinstance(auto, (int, float)) and auto > 0 else 0
    return {
        'last_backup': _iso_or_null(auto),            # 最近一次自动备份成功时间
        'last_backup_manual': _iso_or_null(manual),   # 最近一次手动备份
        'next_due': _iso_or_null(max(due, retry)) if due or retry else None,
        'backup_retry_at': _iso_or_null(retry) if retry else None,
        'backup_age_hours': round((time.time() - newest) / 3600, 1) if newest else None,
    }


@app.get('/api/status')
def status():
    with connect() as c:
        count = c.execute('SELECT count(*) FROM users').fetchone()[0]
        backup = _backup_status(c)
        # 审计 P2-3：维护活性与转码积压。11-23 那次「维护停摆 36h 无人知」
        # 就是因为这两类信息在 status 上完全不可见。
        from . import worker as _worker  # 延迟导入：main↔worker 避免模块级循环
        maint = _worker.maintenance_state()
        pending_media = c.execute(
            "SELECT COUNT(*) FROM media WHERE status='pending'").fetchone()[0]
    return {'initialized': count > 0, 'paired': count == 2, 'setup_token_required': bool(os.getenv('SETUP_TOKEN')),
            'version': WEB_VERSION, 'build': BUILD_ID,
            'apk_version': APK_VERSION,
            'apk_url': '/apk/download',
            # 2.8.1：没有站内副本时给空串——客户端 `apkMirror || '/apk/download'`
            # 会自然回落到 /apk/download（再 302 到 Release），不会复制出死链
            'apk_mirror': _apk_local_url() if _APK_STATIC_FILE.exists() else '',
            'apk_has_local': _APK_STATIC_FILE.exists(),
            'apk_url_direct': _apk_github_url(),
            'apk_proxy': APK_PROXY,
            'apk_notes': _apk_notes(),
            **backup,
            # 维护活性（进程内状态，重启归零；started_at 非空 + last_maintenance_at
            # 为空 = 刚起来没跑过；两者都非空但 last 很旧 = 停摆）
            **maint,
            'pending_media': pending_media}


@app.get('/health')
def health():
    with connect() as c:
        c.execute('SELECT 1')
    return {'status': 'ok'}


@app.get('/api/admin/proxy-status')
def proxy_status(request: Request, user=Depends(current_user)):
    """只展示本次请求的最终判定，不回显请求头、凭据或其他线路配置。"""
    ctx = access(request)
    if not user['admin'] or not ctx.https:
        raise HTTPException(403, '仅允许管理员通过 HTTPS 查看')
    return {'mode': ctx.mode, 'scheme': 'https', 'host': ctx.authority[1],
            'port': ctx.authority[2], 'peer': ctx.peer, 'client_source': ctx.client_source}


@app.get('/api/routes')
def routes():
    """可选线路清单（前端「链路检测」用它渲染，不再自己硬编码一份）。

    不涉密：这些域名本来就是公开入口，谁访问都能看到首页。
    """
    return {'routes': [{'name': name, 'url': url} for name, url in SPACE_ROUTES]}


# ---- AI 合成台同源转发（/pose-gallery 里「AI 合成台」的出图通道） --------------
# 内置图库前端默认 useProxy=true：它把出图请求 POST 到**同源** /api/proxy，真实目标
# 地址放在 x-target-url 头里。本服务没有这个端点时，前端拿到的是
# {"detail":"Not Found"}（HTTP 404），界面上就表现为「配好豆包/千问却生成失败」。
# 这里补上转发：API Key 仍由浏览器随请求带来（只存在各自浏览器里），但由服务端
# 代为出网——既绕开浏览器 CORS，也不必为了各家 API 放开 CSP 的 connect-src。
# 出网代理用 AI_PROXY（可选，例：http://192.168.31.95:7890）；不设则直连，
# 豆包/千问等国内端点直连即可，gemini/openai 需要境外出口时才配。
_AI_PROXY_MAX_BODY = 24 * 1024 * 1024
_AI_PROXY_PASS_HEADERS = ('content-type', 'authorization', 'x-goog-api-key', 'accept')


def _ai_proxy_target(raw: str) -> str:
    """校验并返回可转发的目标 URL。只放行 http/https 严格公网地址（挡 SSRF 与 100.64/100.100 元数据段）。"""
    raw = (raw or '').strip()
    if not raw:
        raise HTTPException(400, '缺少 x-target-url')
    try:
        parts = urlparse(raw)
        port = parts.port
        if net_guard.origin(raw)[1] != parts.hostname or parts.username is not None:
            raise ValueError
    except (ValueError, httpx.InvalidURL):
        raise HTTPException(400, '目标地址无效')
    if parts.scheme not in ('http', 'https') or not parts.hostname:
        raise HTTPException(400, '目标地址无效')
    allow = [h.strip().lower() for h in os.getenv('AI_PROXY_ALLOW_HOSTS', '').split(',') if h.strip()]
    if allow and parts.hostname.lower() not in allow:
        raise HTTPException(403, '目标地址不在允许列表内')
    try:
        infos = socket.getaddrinfo(parts.hostname, port or (443 if parts.scheme == 'https' else 80),
                                   proto=socket.IPPROTO_TCP)
    except OSError:
        raise HTTPException(400, '目标地址无法解析')
    if not infos:
        raise HTTPException(400, '目标地址无法解析')
    for info in infos:
        if not net_guard.is_public_ip(info[4][0]):
            raise HTTPException(403, '目标地址指向内网，已拒绝')
    return raw


@app.post('/api/proxy')
async def ai_proxy(request: Request, user=Depends(current_user)):
    target = await asyncio.to_thread(_ai_proxy_target, request.headers.get('x-target-url', ''))
    body = await request.body()
    if len(body) > _AI_PROXY_MAX_BODY:
        raise HTTPException(413, '参考图过大，请减少张数或压缩后再试')
    headers = {k: request.headers[k] for k in _AI_PROXY_PASS_HEADERS if request.headers.get(k)}
    proxy = os.getenv('AI_PROXY', '').strip() or None
    started = time.monotonic()
    try:
        async with httpx.AsyncClient(
                timeout=httpx.Timeout(300.0, connect=15.0), follow_redirects=False,
                trust_env=False, transport=net_guard.PublicTransport(proxy=proxy)) as client:
            upstream = await client.post(target, content=body, headers=headers)
    except httpx.HTTPError as exc:
        logging.getLogger('love.space').warning('ai proxy failed: %s %s', urlparse(target).hostname, exc.__class__.__name__)
        return JSONResponse(
            {'error': {'message': f'上游不可达（{exc.__class__.__name__}），请检查网络或 AI_PROXY 设置'}},
            status_code=502)
    # 出图是长请求，503/504 到底是「账号没开通」还是「中间层超时」只能靠这条日志区分：
    # 成功与失败都用 warning 级别打，是因为 uvicorn 只把 WARNING 以上送到容器 stdout。
    elapsed = time.monotonic() - started
    host = urlparse(target).hostname or ''
    log = logging.getLogger('love.space')
    if upstream.status_code >= 400:
        log.warning('ai proxy 失败 %s %s %.1fs', upstream.status_code, host, elapsed)
    else:
        log.warning('ai proxy 成功 %s %s %.1fs %dB', upstream.status_code, host, elapsed, len(upstream.content))
    media = (upstream.headers.get('content-type') or 'application/json').split(';')[0].strip()
    return Response(content=upstream.content, status_code=upstream.status_code, media_type=media)


# ---- AI 合成台配置落库（图库前端只在 localStorage 存一份，换设备就得重填 Key）----
# 上游把整份 provider 配置（含各家 API Key）放在 localStorage 的
# pose_atlas_api_config_v3 里，清缓存/换手机就没了。这里存一份到 settings 表，
# 按用途单独加密；图库外壳页会注入脚本做双向同步（见 _POSE_AI_BOOT）。
# Key 明文只出现在「浏览器 ↔ 本服务」这一段，落盘是密文，不进日志。
_POSE_AI_KEY = 'pose_ai_config'
_POSE_AI_MAX = 16 * 1024


class PoseAiConfig(BaseModel):
    config: dict


@app.get('/api/pose-ai/config')
def pose_ai_config_get(user=Depends(current_user)):
    with connect() as c:
        row = c.execute('SELECT value FROM settings WHERE key=?', (_POSE_AI_KEY,)).fetchone()
    if not row:
        return {'config': None, 'saved': 0}
    try:
        stored = json.loads(cipher(PURPOSE_POSE_AI).decrypt(row['value'].encode()).decode())
    except Exception:
        logging.getLogger('love.space').warning('pose-ai 配置解不开，按空处理')
        return {'config': None, 'saved': 0}
    return {'config': stored.get('config'), 'saved': stored.get('saved', 0)}


@app.put('/api/pose-ai/config')
def pose_ai_config_put(body: PoseAiConfig, user=Depends(current_user)):
    payload = json.dumps(body.config, ensure_ascii=False)
    if len(payload.encode()) > _POSE_AI_MAX:
        raise HTTPException(413, '配置过大，请检查是否选错了字段')
    with connect() as c:
        row = c.execute('SELECT value FROM settings WHERE key=?', (_POSE_AI_KEY,)).fetchone()
        if row:
            # 内容没变就别写库：图库每次打开都会回写一次，若无条件更新 saved 时间戳，
            # 下次加载又会被判成「NAS 上有更新的版本」→ 覆盖本地 → 再回写，无限抖动。
            try:
                old = json.loads(cipher(PURPOSE_POSE_AI).decrypt(row['value'].encode()).decode())
                if old.get('config') == body.config:
                    return {'ok': True, 'saved': old.get('saved', 0), 'unchanged': True}
            except Exception:
                pass
        stored = {'config': body.config, 'saved': int(now() * 1000)}
        sealed = cipher(PURPOSE_POSE_AI).encrypt(json.dumps(stored, ensure_ascii=False).encode()).decode()
        c.execute('INSERT INTO settings(key,value) VALUES(?,?) '
                  'ON CONFLICT(key) DO UPDATE SET value=excluded.value', (_POSE_AI_KEY, sealed))
    return {'ok': True, 'saved': stored['saved']}


# ---- AI 合成台的「生成记录」落库 ----
# 上游把记录写进 IndexedDB，而记录里的 imageUrl 常常是 data:image/png;base64 的一整张图
# （1–4MB/张，Gemini、通义、OpenAI 的 b64 分支都是），30 条就是上百 MB —— IndexedDB 一旦
# 写不进配额，下次打开就只剩个空列表，表现就是「生成的记录不能保留」。
# 所以这里只收「瘦记录」：图由注入脚本先转存到本站 /media 换成短 URL；data: 一律丢弃
# （截断的 base64 渲染出来是坏图，不如不给）。
_POSE_AI_HIS_KEY = 'pose_ai_history'
_POSE_AI_MEDIA_KEY = 'pose_ai_media'
_POSE_AI_HIS_MAX = 256 * 1024
_POSE_AI_HIS_ITEMS = 30
_HIS_FIELDS = ('id', 'createdAt', 'provider', 'model', 'prompt', 'recipeSummary')


def _clean_history(raw) -> list:
    out = []
    for it in raw if isinstance(raw, list) else []:
        if not isinstance(it, dict):
            continue
        row = {}
        for key in _HIS_FIELDS:
            val = it.get(key)
            if isinstance(val, str) and key != 'createdAt':
                row[key] = val[:2000] if key != 'prompt' else val[:4000]
            elif isinstance(val, (int, float)) and not isinstance(val, bool):
                row[key] = val
        if not (row.get('id') or row.get('createdAt')):
            continue
        img = it.get('imageUrl')
        if isinstance(img, str) and img and not img.startswith('data:'):
            row['imageUrl'] = img[:1000]
        out.append(row)
        if len(out) >= _POSE_AI_HIS_ITEMS:
            break
    return out


class PoseAiHistory(BaseModel):
    items: list


@app.get('/api/pose-ai/history')
def pose_ai_history_get(user=Depends(current_user)):
    with connect() as c:
        row = c.execute('SELECT value FROM settings WHERE key=?', (_POSE_AI_HIS_KEY,)).fetchone()
    if not row:
        return {'items': [], 'saved': 0}
    try:
        stored = json.loads(cipher(PURPOSE_POSE_AI).decrypt(row['value'].encode()).decode())
    except Exception:
        logging.getLogger('love.space').warning('pose-ai 历史解不开，按空处理')
        return {'items': [], 'saved': 0}
    return {'items': _clean_history(stored.get('items')), 'saved': stored.get('saved', 0)}


@app.put('/api/pose-ai/history')
def pose_ai_history_put(body: PoseAiHistory, user=Depends(current_user)):
    items = _clean_history(body.items)
    if len(json.dumps(items, ensure_ascii=False).encode()) > _POSE_AI_HIS_MAX:
        raise HTTPException(413, '记录过大')
    # 记录里引用的图要单独登记：这些图不挂记录，另一半按常规规则判不到可见
    mids = []
    for it in items:
        url = it.get('imageUrl') or ''
        if url.startswith('/media/'):
            mid = url[len('/media/'):].split('?')[0]
            if mid:
                mids.append(mid)
    with connect() as c:
        # 权限校验：仅允许登记当前用户有权访问的图片附件，防止通过伪造 /media/<mid>
        # 将伴侣的私密日记/草稿/个人私密相册图片提权为双方共享的 pose_ai_media
        valid_mids = []
        for mid in sorted(set(mids)):
            mrow = c.execute('SELECT id,mime FROM media WHERE id=?', (mid,)).fetchone()
            if not mrow:
                continue
            if not (mrow['mime'] or '').startswith('image/') or not db.media_visible(c, mid, user['id']):
                raise HTTPException(403, '包含无权访问的图片')
            valid_mids.append(mid)
        # 裁定2：pose_ai_media 归 space（与封面/聊天背景同族），首次绑定定区 space
        if valid_mids:
            db.mark_attached(c, valid_mids, zone='space')
        c.execute('INSERT INTO settings(key,value) VALUES(?,?) '
                  'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
                  (_POSE_AI_MEDIA_KEY, json.dumps(valid_mids)))
        row = c.execute('SELECT value FROM settings WHERE key=?', (_POSE_AI_HIS_KEY,)).fetchone()
        if row:
            # 同配置一样：内容没变就别刷时间戳，否则每次打开都判成「NAS 更新了」→ 覆盖本地
            try:
                old = json.loads(cipher(PURPOSE_POSE_AI).decrypt(row['value'].encode()).decode())
                if _clean_history(old.get('items')) == items:
                    return {'ok': True, 'saved': old.get('saved', 0), 'unchanged': True,
                            'count': len(items)}
            except Exception:
                pass
        stored = {'items': items, 'saved': int(now() * 1000)}
        sealed = cipher(PURPOSE_POSE_AI).encrypt(json.dumps(stored, ensure_ascii=False).encode()).decode()
        c.execute('INSERT INTO settings(key,value) VALUES(?,?) '
                  'ON CONFLICT(key) DO UPDATE SET value=excluded.value', (_POSE_AI_HIS_KEY, sealed))
    return {'ok': True, 'saved': stored['saved'], 'count': len(items)}


app.include_router(account_routes.router)
app.include_router(space_routes.router)


# ── 一起看：状态同步、代理配置、HGhub HPP 1.0 插件、Happy Capy ──────────
class WatchState(BaseModel):
    source_type: str | None = Field(default=None, max_length=16)
    title: str | None = Field(default=None, max_length=200)
    cover: str | None = Field(default=None, max_length=1024)
    media: str | None = Field(default=None, max_length=64)
    plugin_id: str | None = Field(default=None, max_length=80)
    local_plugin: bool = False
    item_id: str | None = Field(default=None, max_length=256)
    playlist_id: str | None = Field(default=None, max_length=128)
    episode_id: str | None = Field(default=None, max_length=256)
    episode_label: str | None = Field(default=None, max_length=64)
    episode_index: int | None = None
    drama_src: str | None = Field(default=None, max_length=16)
    drama_provider: str | None = Field(default=None, max_length=32)
    drama_id: str | None = Field(default=None, max_length=160)
    drama_ep: int | None = None
    position: float | None = None
    duration: float | None = None
    playing: bool | None = None
    rate: float | None = None


class DramaServiceIn(BaseModel):
    name: str = Field(default='', max_length=24)
    base: str = Field(min_length=1, max_length=200)
    token: str = Field(default='', max_length=256)


class DramaEnabledIn(BaseModel):
    enabled: list[str] = Field(default_factory=list, max_length=200)


class DramaProxyIn(BaseModel):
    key: str = Field(min_length=1, max_length=64)
    proxy_mode: str = Field(min_length=1, max_length=16)


def _watch_bump(c):
    c.execute("INSERT INTO app_state(key,value) VALUES ('watch_revision',1) "
              "ON CONFLICT(key) DO UPDATE SET value=value+1")


@app.get('/api/watch')
def get_watch(user=Depends(current_user)):
    with connect() as c:
        st = dict(db.setting(c, 'watch', {}) or {})
        if st.get('drama_id') and not st.get('drama_src'):
            st['drama_src'], st['drama_provider'] = dramas.first_enabled(c)
    if st.get('playing'):
        elapsed = max(0.0, now() - float(st.get('updated') or 0))
        dur = float(st.get('duration') or 0)
        rate = float(st.get('rate') or 1)
        st['position'] = min(float(st.get('position') or 0) + elapsed * rate, dur if dur > 0 else 1e9)
    return st


@app.put('/api/watch')
def put_watch(body: WatchState, user=Depends(current_user)):
    data = body.model_dump(exclude_none=True)
    if data.get('media'):
        with connect() as c:
            if not db.media_visible(c, data['media'], user['id']):
                raise HTTPException(404, '这个视频不能一起看')
    local_plugin = data.pop('local_plugin', False)
    if local_plugin:
        # Only sync the selection. This does not install or execute server-side code.
        pid = data.get('plugin_id') or ''
        if (data.get('source_type') != 'hpp' or not data.get('item_id') or '..' in pid
                or not re.fullmatch(r'[A-Za-z0-9._-]{1,80}', pid)):
            raise HTTPException(400, '本地插件选片信息不完整')
    elif data.get('plugin_id'):
        from . import hpp_host
        if not hpp_host.PLUGIN_ID_RE.match(data['plugin_id']):
            raise HTTPException(400, '插件编号不对')
        with connect() as c:
            hpp_cfg = hpp_host.load_hpp_config(c)
            if data['plugin_id'] not in (hpp_cfg.get('plugins') or {}):
                raise HTTPException(404, '找不到这个片源插件')
    if data.get('drama_id'):
        sid, pid = data.get('drama_src') or '', data.get('drama_provider') or ''
        with connect() as c:
            if not sid or not pid:
                sid, pid = dramas.first_enabled(c)
            try:
                dramas.resolve(c, sid, pid or None)
            except dramas.DramaError as exc:
                raise HTTPException(exc.status, str(exc))
        data['drama_src'], data['drama_provider'] = sid, pid
        if '..' in data['drama_id'] or not dramas.ITEM_RE.match(data['drama_id']):
            raise HTTPException(400, '这个内容的编号不对')
        ep = int(data.get('drama_ep') or 1)
        if not 1 <= ep <= dramas.EPISODE_MAX:
            raise HTTPException(400, '集数超出范围')

    with connect() as c:
        old = dict(db.setting(c, 'watch', {}) or {})
        st = dict(old)
        st.update(data)
        src_type = data.get('source_type')
        if src_type == 'hpp' or (data.get('plugin_id') and data.get('item_id')):
            st['source_type'] = 'hpp'
            st['media'] = ''
            for k in ('drama_src', 'drama_provider', 'drama_id'):
                st[k] = ''
            st['drama_ep'] = 0
        elif src_type == 'capy' or data.get('drama_id'):
            st['source_type'] = 'capy'
            st['media'] = ''
            for k in ('plugin_id', 'item_id', 'playlist_id', 'episode_id', 'episode_label'):
                st[k] = ''
            st['episode_index'] = 0
        elif src_type == 'media' or data.get('media'):
            st['source_type'] = 'media'
            for k in ('plugin_id', 'item_id', 'playlist_id', 'episode_id', 'episode_label',
                      'drama_src', 'drama_provider', 'drama_id'):
                st[k] = ''
            st['episode_index'] = 0
            st['drama_ep'] = 0
        st['by'] = user['id']
        st['updated'] = now()
        db.set_setting(c, 'watch', st)
        _watch_bump(c)

        was_playing = bool(old.get('playing'))
        now_playing = bool(st.get('playing'))
        src_key = st.get('media') or (f"{st.get('plugin_id')}:{st.get('item_id')}" if st.get('plugin_id') and st.get('item_id') else '') or (f"{st.get('drama_provider')}:{st.get('drama_id')}" if st.get('drama_id') else '')
        if not was_playing and now_playing and src_key:
            bucket = int(now() // (6 * 3600))
            title_txt = (st.get('title') or '一段视频').strip()
            db.notice(
                c, 'activity',
                f'{user["name"]} 开始一起看《{title_txt}》',
                None, user['id'],
                dedupe=f'watch:{src_key}:{bucket}',
            )
            nudge_worker()
    return st


# Optional server-side HPP support (disabled by default; Android runs plugins locally).
# Capy covers and room sync stay available independently.
if os.getenv('WATCH_SERVER_HPP', '0').strip().lower() not in ('0', 'false', 'off', 'no'):
    from .watch_server import router as watch_server_router
    app.include_router(watch_server_router)


@app.get('/api/watch/image')
async def watch_image_proxy(t: str = '', user=Depends(current_user)):
    from . import hpp_host
    with connect() as c:
        try:
            data, mime = await hpp_host.fetch_image(c, t)
        except hpp_host.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    return Response(data, media_type=mime, headers={'Cache-Control': 'private, max-age=3600'})


# ── Happy Capy（/api/drama*）─────────────────────────────────────────────
def _drama_svc(c, sid: str, provider: str | None = None):
    try:
        return dramas.resolve(c, sid, provider)
    except dramas.DramaError as exc:
        raise HTTPException(exc.status, str(exc))


@app.get('/api/drama-sources')
async def drama_sources(refresh: bool = False, user=Depends(current_user)):
    with connect() as c:
        return await dramas.catalog(c, refresh)


@app.post('/api/drama-sources')
def add_drama_source(body: DramaServiceIn, user=Depends(current_user)):
    with connect() as c:
        try:
            dramas.add_service(c, body.name, body.base, token=body.token)
        except dramas.DramaError as exc:
            raise HTTPException(exc.status, str(exc))
    return {'ok': True}


@app.put('/api/drama-sources/enabled')
def set_drama_enabled(body: DramaEnabledIn, user=Depends(current_user)):
    with connect() as c:
        dramas.set_enabled(c, body.enabled)
    return {'ok': True}


@app.put('/api/drama-sources/proxy')
def set_drama_proxy(body: DramaProxyIn, user=Depends(current_user)):
    with connect() as c:
        try:
            watch_shared.save_proxy_config(c, {'plugin_proxy': {body.key: body.proxy_mode}})
        except watch_shared.HppError as exc:
            raise HTTPException(exc.status, str(exc))
    return {'ok': True}


@app.get('/api/drama-sources/diagnostics')
async def drama_diagnostics(probe: bool = False, user=Depends(current_user)):
    with connect() as c:
        cfg = dramas.load_config(c)
    report = []
    for svc in cfg['services']:
        rows = []
        tok = svc.get('token') or ''
        try:
            items = await asyncio.wait_for(
                dramas.providers(svc['base'], refresh=probe, token=tok), dramas.PROBE_TIMEOUT * 3)
            online, error = True, ''
        except Exception as exc:
            items, online, error = [], False, str(exc) or '这台服务连不上'
        nets = await dramas.diagnostics(svc['base'], token=tok) if online else {}
        reports = await dramas.diagnose_many(svc['base'], items) if (probe and online) else []
        for item, extra in zip(items, reports or [{} for _ in items]):
            row = {'id': item['id'], 'title': item['title'], 'version': item['version'],
                   'caps': item['caps'], 'categories': len(item['categories']),
                   'health': dramas.health_of(svc['base'], item['id']),
                   'net': nets.get(item['id']) or {}}
            row.update(extra)
            rows.append(row)
        report.append({'id': svc['id'], 'name': svc['name'], 'base': svc['base'],
                       'online': online, 'error': error, 'providers': rows})
    return {'services': report}


@app.delete('/api/drama-sources/{sid}')
def drop_drama_source(sid: str, user=Depends(current_user)):
    with connect() as c:
        try:
            dramas.remove_service(c, sid)
        except dramas.DramaError as exc:
            raise HTTPException(exc.status, str(exc))
    return {'ok': True}


@app.get('/api/dramas/{sid}/{provider}')
async def drama_list(sid: str, provider: str, category: str = '', page: int = 1,
                     q: str = '', rank: str = '', user=Depends(current_user)):
    with connect() as c:
        svc = _drama_svc(c, sid, provider)
        proxy_cfg = watch_shared.load_proxy_config(c)
        key = f'{sid}:{provider}'
        _, use_p, _ = watch_shared.effective_proxy_decision(proxy_cfg, key, provider_id=provider)
    try:
        return await dramas.list_items(
            svc['base'], provider, category, page, q, rank,
            token=svc.get('token') or '', use_proxy=use_p, plugin_key=key,
        )
    except dramas.DramaError as exc:
        raise HTTPException(exc.status, str(exc))


@app.get('/api/dramas/{sid}/{provider}/{item_id}')
async def drama_detail(sid: str, provider: str, item_id: str, fresh: bool = False, user=Depends(current_user)):
    with connect() as c:
        svc = _drama_svc(c, sid, provider)
        proxy_cfg = watch_shared.load_proxy_config(c)
        key = f'{sid}:{provider}'
        _, use_p, _ = watch_shared.effective_proxy_decision(proxy_cfg, key, provider_id=provider)
    try:
        return await dramas.detail(
            svc['base'], provider, item_id, fresh=fresh,
            token=svc.get('token') or '', use_proxy=use_p, plugin_key=key,
        )
    except dramas.DramaError as exc:
        raise HTTPException(exc.status, str(exc))


@app.get('/api/drama-cover')
async def drama_cover(t: str, user=Depends(current_user)):
    try:
        info = watch_shared.verify_token(b'capy-cover-v1', t)
        sid, provider = info['k'].split(':', 1)
        with connect() as c:
            svc = _drama_svc(c, sid, provider)
        if not watch_shared.same_origin(info['u'], svc['base']):
            raise HTTPException(403, '封面来源已变更')
        resp, client = await dramas._open_media(info['u'], base=svc['base'], headers=info['h'])
        try:
            mime = resp.headers.get('content-type', '').split(';')[0].lower()
            if not resp.is_success or mime not in ('image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif'):
                raise HTTPException(502, '封面不可用')
            data = await dramas._read_limited(resp.aiter_bytes(), 8 * 1024 * 1024)
            return Response(data, media_type=mime, headers={'Cache-Control': 'private, max-age=3600'})
        finally:
            await resp.aclose()
            await client.aclose()
    except watch_shared.HppError as exc:
        raise HTTPException(exc.status, str(exc))
    except (dramas.DramaError, httpx.HTTPError, ValueError):
        raise HTTPException(502, '封面不可用')


def _capy_route(sid, provider):
    with connect() as c:
        svc = _drama_svc(c, sid, provider)
        cfg = watch_shared.load_proxy_config(c)
        proxy, _, _ = watch_shared.effective_proxy_decision(cfg, f'{sid}:{provider}', provider_id=provider)
        return svc['base'], svc.get('token') or '', proxy


@app.get('/api/drama-check/{sid}/{provider}')
async def drama_check(sid: str, provider: str, user=Depends(current_user)):
    base, token, proxy = _capy_route(sid, provider)
    report = {'线路': '代理' if proxy else '直连'}
    try:
        await asyncio.wait_for(dramas.check_source(base, provider, token, proxy, report), 25)
    except asyncio.TimeoutError:
        report['诊断'] = '超时'
    return {'stages': report}


@app.get('/api/dramas/{sid}/{provider}/{item_id}/playback/{episode}')
async def drama_playback(sid: str, provider: str, item_id: str, episode: int,
                         fresh: bool = False, user=Depends(current_user)):
    base, token, proxy = _capy_route(sid, provider)
    try:
        _, hls = await dramas.select_stream(base, provider, item_id, episode, token, proxy, fresh)
        return JSONResponse({'format': 'hls' if hls else 'progressive'}, headers={'Cache-Control': 'no-store'})
    except dramas.DramaError as exc:
        raise HTTPException(exc.status, str(exc))


@app.get('/api/dramas/{sid}/{provider}/{item_id}/stream/{episode}')
async def drama_stream(sid: str, provider: str, item_id: str, episode: int,
                       request: Request, user=Depends(current_user)):
    base, tok, proxy_url = _capy_route(sid, provider)
    try:
        upstream, client = await dramas.open_playback(
            base, provider, item_id, episode, request.headers.get('range', ''), tok, proxy_url)
        if client is None:
            return Response(upstream, media_type='application/vnd.apple.mpegurl',
                            headers={'Cache-Control': 'private, max-age=0, must-revalidate',
                                     'X-Love-Stream': 'hls'})
    except dramas.DramaError as exc:
        raise HTTPException(exc.status, str(exc))

    headers = {'Cache-Control': 'private, max-age=0, must-revalidate'}
    for name in ('content-range', 'accept-ranges', 'content-length'):
        value = upstream.headers.get(name)
        if value:
            headers[name] = value
    media_type = upstream.headers.get('content-type') or 'video/mp4'

    async def relay():
        try:
            async for chunk in upstream.aiter_bytes(64 * 1024):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    return StreamingResponse(relay(), status_code=upstream.status_code,
                             media_type=media_type, headers=headers)


@app.get('/api/drama-part')
async def drama_part(request: Request, t: str = '', user=Depends(current_user)):
    with connect() as c:
        proxy_url = watch_shared.load_proxy_config(c).get('effective_proxy_url') or None
        services = dramas.load_config(c)['services']
    try:
        upstream, client = await dramas.part_proxy(t, request.headers.get('range', ''), proxy_url=proxy_url, services=services)
    except dramas.DramaError as exc:
        raise HTTPException(exc.status, str(exc))

    headers = {'Cache-Control': 'private, max-age=3600'}
    for name in ('content-range', 'accept-ranges', 'content-length'):
        value = upstream.headers.get(name)
        if value:
            headers[name] = value
    media_type = upstream.headers.get('content-type') or 'application/octet-stream'

    async def relay():
        try:
            async for chunk in upstream.extensions.get('capy_chunks', upstream.aiter_bytes(64 * 1024)):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    return StreamingResponse(relay(), status_code=upstream.status_code,
                             media_type=media_type, headers=headers)


app.include_router(trip_routes.router)
app.include_router(record_routes.router)
app.include_router(interaction_routes.router)
app.include_router(peer_routes.router)


@app.post('/api/asr')
async def api_asr(request: Request, user=Depends(current_user)):
    """语音转文字（2.7.0 第③项）。两种入参二选一（Content-Type 区分）：
    · multipart 上传 m4a/wav（录音直转）——不缓存；
    · JSON {"media_id": N}（已发送语音）——服务端取媒体文件，成功后落
      media.transcript 缓存，重复请求直接返回缓存不再重跑。
    校验：仅音频类型、≤10MB；单飞队列（同一时刻一条，其余排队）；单条 60s
    超时放弃；转写经线程池 + 子进程执行，不阻塞事件循环。
    模型缺失 503「识别模型未就绪」。
    """
    ctype = (request.headers.get('content-type') or '').split(';')[0].lower()
    media_id, up_file, up_name, up_mime = 0, None, '', ''
    if ctype == 'multipart/form-data':
        form = await request.form()
        up = form.get('file')
        if up is not None and hasattr(up, 'read'):
            up_name = up.filename or 'a.m4a'
            up_mime = (up.content_type or '').split(';')[0].lower()
            up_file = await up.read(asr_mod.MAX_BYTES + 1)
        raw_mid = form.get('media_id')
        if raw_mid:
            media_id = str(raw_mid)
    else:
        try:
            body = await request.json()
        except Exception:
            body = None
        if isinstance(body, dict) and body.get('media_id'):
            media_id = str(body['media_id'])
    if up_file is None and media_id == 0:
        raise HTTPException(422, '请上传音频文件或提供 media_id')

    if not asr_mod.is_ready():
        raise HTTPException(503, '识别模型未就绪')

    if up_file is not None:
        if not up_mime.startswith('audio/'):
            raise HTTPException(422, '仅支持音频文件')
        if len(up_file) > asr_mod.MAX_BYTES:
            raise HTTPException(422, '音频超过 10MB 上限')
        if len(up_file) == 0:
            raise HTTPException(422, '文件为空')
        suffix = Path(up_name).suffix.lower() or '.m4a'
        tmp_in = Path(tempfile.mkdtemp(prefix='asr-up-')) / ('in' + suffix)
        await asyncio.to_thread(tmp_in.write_bytes, up_file)
        src, cleanup_dir = tmp_in, tmp_in.parent
        mid = None
    else:
        with connect() as c:
            row = c.execute('SELECT * FROM media WHERE id=?', (media_id,)).fetchone()
            allowed = bool(row) and db.media_visible(c, media_id, user['id'])
        if not row or not allowed:
            raise HTTPException(404, '语音记录不存在')
        if not row['mime'].startswith('audio/'):
            raise HTTPException(422, '该媒体不是音频，无法转文字')
        if row['transcript']:
            return {'text': row['transcript'], 'cached': True}
        src = db.original_path(row)
        if not src.is_file():
            raise HTTPException(404, '语音文件已缺失')
        cleanup_dir = None
        mid = row['id']

    loop = asyncio.get_running_loop()
    try:
        text = await loop.run_in_executor(None, asr_mod.transcribe_file, src)
    except asr_mod.ModelNotReady:
        raise HTTPException(503, '识别模型未就绪')
    except subprocess.TimeoutExpired:
        raise HTTPException(504, '识别超时（60 秒），请稍后重试')
    except HTTPException:
        raise
    except Exception:
        log.exception('ASR 转写失败')
        raise HTTPException(500, '识别失败，请稍后重试')
    finally:
        if cleanup_dir is not None:
            shutil.rmtree(cleanup_dir, ignore_errors=True)
    if mid is not None and text:
        with connect() as c:
            c.execute('UPDATE media SET transcript=? WHERE id=?', (text, mid))
    return {'text': text, 'cached': False}


app.include_router(media_routes.router)
app.include_router(album_routes.router)
app.include_router(music_routes.router)
app.include_router(space_routes.bubble_router)
app.include_router(event_routes.router)
app.include_router(overview_routes.router)
app.include_router(channel_routes.router)
app.include_router(backup_routes.router)
app.include_router(import_routes.router)


app.mount('/static', StaticFiles(directory=db.ROOT / 'static'), name='static')

# 情侣摆拍参考图库：同源托管在 /srv/pose-gallery，由 NAS 以 :ro 卷挂载进容器。
# 仅在目录存在时挂载——本地/CI 没有这个目录时不应因此启动失败（线上容器始终挂载）。
_POSE_GALLERY_DIR = os.getenv('POSE_GALLERY_DIR', '/srv/pose-gallery')


# 图库外壳页注入的「AI 合成台配置同步」脚本。上游把 provider 配置（含 API Key）只存
# localStorage，换设备/清缓存就得重填；这里在页面任何 bundle 之前跑一段：本地为空就用
# NAS 上那份灌回去，本地有改动就回写，两边按「最后写入者为准」收敛。
# 用同步 XHR 是刻意的——localStorage 是同步 API，异步拿回来时上游已经按空配置渲染了。
_POSE_AI_BOOT = """<script>
(function () {
  var CFG_KEY = 'pose_atlas_api_config_v3', CFG_API = '/api/pose-ai/config', CFG_STAMP = CFG_KEY + '_nas_saved';
  var HIS_KEY = 'pose_atlas_history_v3', HIS_API = '/api/pose-ai/history', HIS_STAMP = HIS_KEY + '_nas_saved';
  var DB_NAME = 'pose_atlas_studio_db', DB_STORE = 'kv_store', LIMIT = 30;
  var HEADERS = { 'Content-Type': 'application/json', 'X-Love-Space': '1' };

  function ls(k) { try { return localStorage.getItem(k); } catch (e) { return null; } }
  function lsSet(k, v) { try { localStorage.setItem(k, v); return true; } catch (e) { return false; } }
  function stamp(k) { return Number(ls(k)) || 0; }
  function getJSON(url) {
    try {
      var xhr = new XMLHttpRequest();
      xhr.open('GET', url, false);
      xhr.send(null);
      if (xhr.status === 200) return JSON.parse(xhr.responseText || '{}');
    } catch (e) {}
    return null;
  }
  function putP(url, body) {
    try {
      return fetch(url, { method: 'PUT', headers: HEADERS, body: JSON.stringify(body) });
    } catch (e) { return Promise.reject(e); }
  }

  /* ---------- 1. 合成台 provider 配置（含 API Key） ---------- */
  var remote = getJSON(CFG_API) || {}, cfgRemote = remote.config || null;
  var cfgSaved = Number(remote.saved) || 0, cfgLocal = null;
  try { cfgLocal = JSON.parse(ls(CFG_KEY) || 'null'); } catch (e) {}
  function pushConfig(cfg) {
    var at = Date.now();
    putP(CFG_API, { config: cfg }).then(function (r) {
      if (r && r.ok) lsSet(CFG_STAMP, String(at));
    }).catch(function () {});
  }
  if (cfgRemote && (!cfgLocal || cfgSaved > stamp(CFG_STAMP))) {
    if (lsSet(CFG_KEY, JSON.stringify(cfgRemote))) lsSet(CFG_STAMP, String(cfgSaved));
  } else if (cfgLocal) {
    pushConfig(cfgLocal);
  }

  /* ---------- 2. 生成记录 ----------
     上游把记录写 IndexedDB，imageUrl 常是 data:base64 的整张图（1-4MB/张），30 条上百 MB，
     配额一崩记录就没了。这里把图转存到本站 /media 换成短 URL，再整份同步到 NAS。 */
  var ours = false, slim = {}, tried = {};

  function keyOf(it) { return String((it && (it.id || it.createdAt)) || ''); }
  function isHosted(u) { return typeof u === 'string' && u.indexOf('/media/') === 0; }
  function sameDb(store) {
    try { return !!(store.transaction && store.transaction.db && store.transaction.db.name === DB_NAME); }
    catch (e) { return false; }
  }

  function openDb(cb) {
    try {
      var req = indexedDB.open(DB_NAME, 1);
      req.onupgradeneeded = function () {
        var db = req.result;
        if (db.objectStoreNames && !db.objectStoreNames.contains(DB_STORE)) db.createObjectStore(DB_STORE);
      };
      req.onsuccess = function () { cb(req.result); };
      req.onerror = function () { cb(null); };
      req.onblocked = function () { cb(null); };
    } catch (e) { cb(null); }
  }
  function dbPut(list) {
    openDb(function (db) {
      if (!db) return;
      try {
        ours = true;
        db.transaction(DB_STORE, 'readwrite').objectStore(DB_STORE).put(list, HIS_KEY);
      } catch (e) {}
      ours = false;
    });
  }

  function uploadOne(it) {
    var k = keyOf(it), url = it && it.imageUrl;
    if (!url || isHosted(url) || tried[k]) return Promise.resolve();
    tried[k] = 1;
    return fetch(url).then(function (r) {
      if (!r.ok && r.status !== 0) throw 0;
      return r.blob();
    }).then(function (blob) {
      if (!blob || !blob.size) throw 0;
      var fd = new FormData();
      fd.append('file', blob, 'pose-' + (it.id || 'x') + '.png');
      return fetch('/api/media', { method: 'POST', headers: { 'X-Love-Space': '1' }, body: fd });
    }).then(function (r) { return r.json(); }).then(function (j) {
      if (!j || !j.id) throw 0;
      var copy = {}, key;
      for (key in it) { if (Object.prototype.hasOwnProperty.call(it, key)) copy[key] = it[key]; }
      copy.imageUrl = '/media/' + j.id + '?preview=true';
      slim[k] = copy;
    }).catch(function () {});
  }

  var pending = null, running = false;
  function pushHistory(list) {
    pending = Array.isArray(list) ? list : [];
    if (!running) flush();
  }
  function flush() {
    if (!pending) { running = false; return; }
    var list = pending;
    pending = null;
    running = true;
    var seq = Promise.resolve(), i;
    for (i = 0; i < list.length; i++) {
      (function (it) { seq = seq.then(function () { return uploadOne(it); }); })(list[i]);
    }
    seq.then(function () {
      var out = [];
      for (var j = 0; j < list.length; j++) out.push(slim[keyOf(list[j])] || list[j]);
      return putP(HIS_API, { items: out }).then(function (r) {
        if (r && r.ok) {
          lsSet(HIS_STAMP, String(Date.now()));
          /* 顺手把本地那份换成瘦记录：base64 不进 localStorage / IndexedDB */
          var text = JSON.stringify(out);
          if (text.length < 4 * 1024 * 1024) { lsSet(HIS_KEY, text); dbPut(out); }
        }
      });
    }).catch(function () {}).then(flush);
  }

  var hisRemote = getJSON(HIS_API) || {};
  var remItems = Array.isArray(hisRemote.items) ? hisRemote.items : [];
  var remSaved = Number(hisRemote.saved) || 0, locItems = [];
  try { locItems = JSON.parse(ls(HIS_KEY) || '[]'); } catch (e) {}
  if (!Array.isArray(locItems)) locItems = [];

  var merged = [], i, it, k, seen = {}, cleared = false;
  if (remSaved > stamp(HIS_STAMP) && !remItems.length) {
    /* 空 + 时间戳更新 = 另一台设备清空过，本地跟着清，否则并集会把删掉的又拉回来 */
    cleared = true;
  } else {
    var all = locItems.concat(remItems);
    for (i = 0; i < all.length; i++) {
      it = all[i];
      if (!it || typeof it !== 'object') continue;
      k = keyOf(it);
      if (!k || seen[k]) continue;
      seen[k] = 1;
      merged.push(it);
    }
    merged.sort(function (a, b) { return (b.createdAt || 0) - (a.createdAt || 0); });
    merged = merged.slice(0, LIMIT);
  }
  var newText = JSON.stringify(merged);
  if (JSON.stringify(locItems) !== newText) lsSet(HIS_KEY, newText);
  /* 两个来源都空时（多半是 localStorage 曾经写爆）不要拿空数组去覆盖 IndexedDB，
     那可能是唯一还留着记录的地方；只有明确「别处清空过」才真清。 */
  if (merged.length || cleared) dbPut(merged);
  var remKeys = {}, needPush = false;
  for (i = 0; i < remItems.length; i++) remKeys[keyOf(remItems[i])] = 1;
  for (i = 0; i < merged.length; i++) {
    if (!remKeys[keyOf(merged[i])]) needPush = true;
    if (merged[i].imageUrl && !isHosted(merged[i].imageUrl)) needPush = true;
  }
  if (needPush) pushHistory(merged);

  /* ---------- 3. 把这个 App 自己的两个键接住 ---------- */
  var rawSet = Storage.prototype.setItem;
  Storage.prototype.setItem = function (k, v) {
    var out = rawSet.apply(this, arguments);
    if (this === localStorage && k === CFG_KEY) {
      try { pushConfig(JSON.parse(v)); } catch (e) {}
    }
    return out;
  };
  var rawDel = Storage.prototype.removeItem;
  Storage.prototype.removeItem = function (k) {
    var out = rawDel.apply(this, arguments);
    if (this === localStorage && k === HIS_KEY) pushHistory([]);
    return out;
  };
  try {
    var rawPut = IDBObjectStore.prototype.put;
    IDBObjectStore.prototype.put = function (value, key) {
      var args = arguments;
      try {
        if (!ours && args.length > 1 && key === HIS_KEY && this.name === DB_STORE &&
            sameDb(this) && Array.isArray(value)) {
          pushHistory(value);
          var out = [], swapped = false;
          for (var j = 0; j < value.length; j++) {
            var c = slim[keyOf(value[j])];
            if (c) swapped = true;
            out.push(c || value[j]);
          }
          return swapped ? rawPut.call(this, out, key) : rawPut.apply(this, args);
        }
      } catch (e) {}
      return rawPut.apply(this, args);
    };
  } catch (e) {}
})();
</script>"""


def _inject_pose_ai_boot(html: str) -> str:
    if '</head>' in html:
        return html.replace('</head>', _POSE_AI_BOOT + '</head>', 1)
    return _POSE_AI_BOOT + html


class _SpaStaticFiles(StaticFiles):
    """静态站 + 前端路由兜底 + 外壳页注入。

    上游 ai-pose-gallery-zh 2.x 是 TanStack Router 的 history 模式（不是 hash），
    /pose-gallery/poses 这种深链在纯 StaticFiles 下会 404。这里把"看起来像路由、
    又没有扩展名"的 404 兜回 index.html，前端路由自己解析。
    """

    async def get_response(self, path, scope):
        try:
            response = await super().get_response(path, scope)
        except StarletteHTTPException as exc:
            leaf = path.rsplit('/', 1)[-1]
            if exc.status_code == 404 and '.' not in leaf and path != 'index.html':
                return self._shell()
            raise
        if str(getattr(response, 'path', '')).endswith('index.html'):
            return self._shell()
        return response

    def _shell(self):
        """外壳页每次都要回源（注入脚本会变，且不能让浏览器缓存旧外壳）。"""
        html = (Path(self.directory) / 'index.html').read_text('utf-8')
        return HTMLResponse(_inject_pose_ai_boot(html), headers={'Cache-Control': 'no-store'})


if os.path.isdir(_POSE_GALLERY_DIR):
    app.mount('/pose-gallery', _SpaStaticFiles(directory=_POSE_GALLERY_DIR, html=True), name='pose-gallery')
    # 上游 2.x 前端把资源写成绝对路径（fetch('/data/pose-zh.json')、src={`/${原图}`}、
    # Vite 产物在 /assets/），放在子路径下必然 404。与其改它的源码（每次升级都要重打补丁），
    # 不如把这四个根路径让给它——本应用自己只用 /static /media /api /apk，不冲突。
    for _prefix in ('assets', 'data', 'img', 'thumbs'):
        app.mount(f'/{_prefix}',
                  StaticFiles(directory=f'{_POSE_GALLERY_DIR}/{_prefix}', check_dir=False),
                  name=f'pose-{_prefix}')


@app.get('/')
def index():
    return FileResponse(db.ROOT / 'static' / 'index.html')


@app.get('/manifest.webmanifest')
def manifest():
    return FileResponse(db.ROOT / 'static' / 'manifest.webmanifest', media_type='application/manifest+json')
