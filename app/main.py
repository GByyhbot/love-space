import asyncio
import base64
import contextlib
import datetime as dt
import hashlib
import hmac
import io
import ipaddress
import json
import math
import logging
import os
import re
import secrets
import shutil
import subprocess
import tempfile
import socket
import threading
import time
import zipfile
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import quote, urlparse
from zoneinfo import ZoneInfo

import httpx

from fastapi import Body, Depends, FastAPI, File, Form, HTTPException, Request, Response, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles
from PIL import Image
from pydantic import BaseModel, Field
from starlette.exceptions import HTTPException as StarletteHTTPException
from starlette.middleware.gzip import GZipMiddleware
from starlette.staticfiles import NotModifiedResponse

from . import db
from . import dramas
from . import exif_meta
from . import asr as asr_mod
from . import hpp_host, watch_shared
from . import notice_title
from . import peer
from . import peer_agg, peer_home, peer_places
from . import report_routes
from . import validation
from . import rev_cache, memories
from . import importers
from . import period
from . import music_online, music_repair, music_login, music_lx, lx_runtime
from . import net_guard
from . import auto_ledger
from .config import APK_VERSION, BUILD_ID, WEB_VERSION, SPACE_ROUTES, route_origins
from .serializers import serialize, serialize_many
from . import webpush as webpush_service
from .db import connect, dumps, now, uid
from .security import PURPOSE_CHANNEL_CONFIG, PURPOSE_POSE_AI, cipher, current_user, digest_token, login_session, open_sealed, password_hash, password_ok, personal_wish_decrypt, personal_wish_encrypt, rate_limit, seal_for_owner


@asynccontextmanager
async def lifespan(app):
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


def nudge_worker():
    """唤醒后台投递循环。唤醒失败不影响请求本身，但要把原因留在日志里。"""
    try:
        from . import worker
        worker.nudge()
    except Exception:
        log.debug('唤醒后台投递循环失败', exc_info=True)


def ntfy_enabled():
    """内置 ntfy 系统推送总开关（默认关闭）。

    背景：手机端弹窗/锁屏推送已改由第三方渠道（企业微信等）+ 浏览器 Web Push 承担，
    db.notice() 不再写 push_outbox —— 也就是说服务端根本不往 ntfy 发消息，
    前端 WebSocket 与原生前台服务都成了空转（白占常驻通知与电量）。
    关闭后 /api/me 不再下发 topic，前端自然不连 WS、原生也不启动/立即停止服务。
    恢复：.env 里设 NTFY_ENABLED=1 并重建容器即可，代码与配置都在。
    """
    return os.getenv('NTFY_ENABLED', '0').strip().lower() in {'1', 'true', 'yes', 'on'}


def ntfy_server_url():
    configured = os.getenv('NTFY_SERVER', 'https://ntfy.350921.xyz').rstrip('/')
    parsed = urlparse(configured)
    try:
        if parsed.scheme == 'https' and parsed.hostname and not parsed.username and not parsed.password and parsed.port in (None, 443):
            return configured
    except ValueError:
        pass
    return 'https://ntfy.350921.xyz'


# 已下沉到 app/config.py（webpush 要用它，而 main 又 import 了 webpush）


# 多线路（不同域名）共用同一后端时，Origin 常被中间层（节点小宝等反代）改写成内网地址；
# 以 Host / X-Forwarded-Host 命中的「已知线路域名」判定来源即可。写操作另有 X-Love-Space
# 头把关（跨站表单/请求无法携带自定义头），故这里放宽到一组可信域名是安全的。
_BUILTIN_TRUSTED_HOSTS = {
    'love.yangyuhui.xyz', 'love-space.iepose.cn', 'love.350921.xyz',
    'love-space.yangyuhui.xyz', 'fn.350921.xyz', 'yangyuhui86.top',
}


def _trusted_hosts() -> set:
    hosts = {h.lower() for h in _BUILTIN_TRUSTED_HOSTS}
    pu = os.getenv('PUBLIC_URL', '').rstrip('/')
    if pu:
        h = urlparse(pu).hostname
        if h:
            hosts.add(h.lower())
    for h in os.getenv('ALLOWED_HOSTS', '').split(','):
        h = h.strip().lower()
        if h:
            hosts.add(h)
    return hosts


def origin_allowed(origin: str, request: Request) -> bool:
    trusted = _trusted_hosts()
    forwarded = request.headers.get('x-forwarded-host') or request.headers.get('host', '')
    req_host = urlparse('//' + forwarded.split(',')[0].strip()).hostname
    host_hdr = request.headers.get('host', '')
    host_name = urlparse('//' + host_hdr.split(',')[0].strip()).hostname
    # 请求经已知线路域名进来（Host / X-Forwarded-Host 命中）→ 放行，不再死磕被改写的 Origin
    if req_host and req_host.lower() in trusted:
        return True
    if host_name and host_name.lower() in trusted:
        return True
    if not origin:
        return True
    origin_host = urlparse(origin).hostname
    if not origin_host:
        return True
    if origin_host.lower() in trusted:
        return True
    if req_host and origin_host.lower() == req_host.lower():
        return True
    if host_name and origin_host.lower() == host_name.lower():
        return True
    return False


def private_host(host: str | None) -> bool:
    """内网/本机直连判定：私有 IP、回环、链路本地、单段主机名、.local/.lan 等。

    局域网里敲 `http://192.168.31.95:1314` 或手机连同一个 WiFi 打开 nas 名字，
    属于主人明确要的用法：这类请求放行明文，既不跳公网域名，也不下发 HSTS
    （HSTS 一旦被浏览器记住，这个地址以后只能走 https，反而打不开）。
    """
    if not host:
        return False
    h = host.strip().strip('[]').lower()
    if h.startswith('::ffff:'):  # IPv4-mapped IPv6
        h = h[7:]
    if h in {'localhost', 'localhost.localdomain'} or h.endswith(('.local', '.lan', '.internal', '.home')):
        return True
    try:
        ip = ipaddress.ip_address(h)
    except ValueError:
        # 不带点的主机名（nas / fnos / love-space）当内网
        return '.' not in h
    return ip.is_private or ip.is_loopback or ip.is_link_local


@app.middleware('http')
async def protection(request, call_next):
    public_url = os.getenv('PUBLIC_URL', '').rstrip('/')
    forwarded_host = request.headers.get('x-forwarded-host') or request.headers.get('host', '')
    request_host = urlparse('//' + forwarded_host.split(',')[0].strip()).hostname
    forwarded_proto = request.headers.get('x-forwarded-proto', '').split(',')[0].strip().lower()
    is_https = forwarded_proto == 'https' or request.url.scheme == 'https'
    # 内网**明文**直连：不跳公网域名、不发 HSTS。判定看 Host，并在「Host 是域名（非 IP）
    # 且对端 IP 是内网」时也视为内网——用 DDNS/路由器域名从局域网访问时 Host 不像内网，
    # 但对端是内网，若不豁免会被 308 甩到公网穿透地址（穿透被封时直接打不开）。
    # 注意：Host 是纯 IP 时**不**走对端豁免，公网 IP 仍按原规则跳公网域名（见验收测试）。
    peer_host = request.client.host if request.client else ''
    peer_private = private_host(peer_host) if peer_host else False
    host_is_domain = bool(request_host)
    if host_is_domain:
        try:
            ipaddress.ip_address(request_host.strip().strip('[]'))
            host_is_domain = False
        except ValueError:
            pass
    local_access = (private_host(request_host) or (peer_private and host_is_domain)) and not is_https
    if public_url.startswith('https://') and request.url.path != '/health':
        public_host = urlparse(public_url).hostname
        origin = request.headers.get('origin', '')
        origin_host = urlparse(origin).hostname if origin else None
        trusted = _trusted_hosts()
        host_trusted = bool(
            (request_host and request_host.lower() in trusted)
            or (origin_host and origin_host.lower() in trusted))
        is_public_host = public_host and (
            host_trusted
            or any(host and host.lower() == public_host.lower() for host in (request_host, origin_host))
            or is_https)
        if public_host and not is_public_host and not local_access:
            if request.method in {'GET', 'HEAD'}:
                return RedirectResponse(public_url + request.url.path + (('?' + request.url.query) if request.url.query else ''), status_code=308)
            return JSONResponse({'detail': '请通过 HTTPS 域名访问恋爱空间'}, status_code=403)
    if request.method in {'POST', 'PUT', 'PATCH', 'DELETE'}:
        # /api/proxy 由内置图库的「AI 合成台」调用，那份第三方前端不认识我们自加的
        # X-Love-Space 头；该端点自身要求登录 + 公网目标校验（跨站 JSON POST 会先被
        # CORS 预检拦下，拿不到响应），所以这里不靠这个头给它做防护。
        if request.headers.get('X-Love-Space') != '1' and request.url.path != '/api/proxy':
            return JSONResponse({'detail': '请求校验失败，请刷新页面'}, status_code=403)
        origin = request.headers.get('origin')
        if origin and not origin_allowed(origin, request):
            logging.getLogger('love.space').warning(
                'origin rejected: origin=%s host=%s xfh=%s', origin,
                request.headers.get('host', ''), request.headers.get('x-forwarded-host', ''))
            return JSONResponse({'detail': '来源校验失败'}, status_code=403)
    result = await call_next(request)
    result.headers['X-Content-Type-Options'] = 'nosniff'
    result.headers['Referrer-Policy'] = 'same-origin'
    # HTML 外壳（唯一一个 index.html）必须每次回源校验：以前只有 ETag/Last-Modified，
    # 没有 Cache-Control，Android WebView 会按"启发式缓存"直接吃本地副本，可能连续几天
    # 用旧的 index.html 和旧的 ?v= 资源——正是「刚发完版 App 里还是老逻辑」的元凶。
    # 静态资源仍靠 ?v= 破缓存，离线由 Service Worker 兜底，所以这里 no-store 不会牺牲可用性。
    if request.url.path in ('/', '/index.html') or request.url.path.endswith('.html'):
        result.headers['Cache-Control'] = 'no-store'
    # /pose-gallery/ 是同源被本应用 iframe 嵌入的姿势参考站，必须允许同源框入；
    # 其余响应保持 DENY，避免被任意第三方框入（与 CSP frame-ancestors 'none' 双保险）。
    result.headers['X-Frame-Options'] = (
        'SAMEORIGIN' if request.url.path.startswith('/pose-gallery/') else 'DENY')
    if request.url.path == '/static/sw.js':
        result.headers['Service-Worker-Allowed'] = '/'
    push_origin = urlparse(ntfy_server_url())
    push_host = push_origin.hostname or 'ntfy.350921.xyz'
    if ':' in push_host and not push_host.startswith('['):
        push_host = '[' + push_host + ']'
    push_port = f':{push_origin.port}' if push_origin.port and push_origin.port != 443 else ''
    # connect-src 除了推送服务器，还要放通四条线路自身的 origin：
    # 「链路检测」页在浏览器里用 fetch 跨域打点，CSP 少一个 origin 就等于
    # 那条线路直接被判死（报错在控制台，页面上只显示「不可达」）。
    route_src = ' '.join(route_origins())
    connect_src = (
        f"connect-src 'self' https://{push_host}{push_port} wss://{push_host}{push_port}"
        + (f' {route_src}' if route_src else '')
    )
    # 姿势参考图库（/pose-gallery/）已同源托管在本地（原外链 ai-pose-gallery.anhao.app 退役）：
    # 它是我们自己静态目录里的开源静态站，允许其内联脚本/样式运行（原生 JS 画廊常含内联脚本，
    # 严格 CSP 会把它整页拦成空白）；该路径与主体接口隔离，放宽不波及其余请求。
    if request.url.path.startswith('/pose-gallery/'):
        # img-src 放开 https：AI 合成台在 response_format=url 时直接引用各家 CDN 的
        # 出图地址（*.byteimg.com / *.volces.com 等，域名不固定，无法逐个列出）。
        result.headers['Content-Security-Policy'] = (
            "default-src 'self'; img-src 'self' data: blob: https:; media-src 'self' blob: https:; "
            "style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; "
            "frame-src 'self'; connect-src 'self'; base-uri 'self'; form-action 'self'"
        )
    else:
        # frame-src 仅 'self'：figure 页的姿势参考 iframe 现为同源 /pose-gallery/
        # img-src 放通 https：短剧列表的海报在第三方图床（gimg0.baidu.com 等），
        # 经本站转发会把 40 张缩略图也算进隧道流量，直接让浏览器去取更快也更省。
        result.headers['Content-Security-Policy'] = f"default-src 'self'; img-src 'self' blob: data: https:; media-src 'self' blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; frame-src 'self'; {connect_src}; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
    if public_url.startswith('https://') and not local_access:
        result.headers['Strict-Transport-Security'] = 'max-age=31536000'
    if request.url.path.startswith('/media/'):
        # 附件统一「可以存、但每次使用都要校验」。三条约束缺一不可：
        #   ① 不能是 no-store —— 浏览器连存都不存，就永远发不出条件请求，
        #      每刷一次聊天就把整屏图片从 NAS 经隧道重下一遍（200 条消息轻松几十 MB）；
        #   ② 必须 private —— 这是两个人的照片，绝不能进 Cloudflare 之类的共享缓存；
        #   ③ max-age=0 + must-revalidate —— 存下来但立刻过期，每次靠 ETag 校验。
        # FileResponse 自带 ETag/Last-Modified 并处理 If-None-Match，所以「没变」
        # 的响应只有几百字节的 304，而不是几 MB 的原图。
        # 封面（role=cover）本来就是这个策略，这里统一到全部附件，逻辑只剩一条。
        result.headers['Cache-Control'] = 'private, max-age=0, must-revalidate'
    elif request.url.path.startswith('/api/bubbles/'):
        # 聊天气泡皮肤图：文件名即内容（发上去就不再改），一张只有几 KB，
        # 一年强缓存能让"来回挑皮肤"不再反复打网络；也是 private——
        # 这是两个人自己挑的东西，不该进共享缓存。
        # 注意带斜杠：清单接口 /api/bubbles 仍走下面的 no-store，
        # 否则新加的素材包在客户端永远看不见。
        result.headers['Cache-Control'] = 'private, max-age=31536000, immutable'
    elif request.url.path == '/static/sw.js':
        # sw.js 是版本入口：它的内容决定去拉哪一版 ?v= 资源，必须每次回源校验。
        # 带不带 ?v= 都一律 no-cache——否则浏览器可能拿旧 SW 去配新资源，
        # 出现"外壳换版了但 SW 还按上一版清单缓存"的错位。
        result.headers['Cache-Control'] = 'no-cache'
    elif request.url.path.startswith('/static/') and request.query_params.get('v'):
        # 带 ?v= 的静态资源等于内容寻址：换版必换 v，可以放心一年强缓存，
        # 二次进入不再为 app.js(400KB)/style.css(230KB) 发条件请求。
        # 只对带 v 的请求生效——裸地址（没带版本）仍然不做长期缓存，免得发版后卡在旧文件。
        # 前提由 tests/test_version_consistency.py 保证：index.html 的 ?v= 必须与
        # sw.js VERSION 同号，漏升会在 CI 里直接挂掉，不会出现"永久钉死旧文件"。
        if request.url.path.endswith('.apk'):
            # APK 例外：它的 ?v= 用的是 APK_VERSION（自身版本号），但它是 3.5MB 的
            # 下载物——万一同版本号重打包，一年 immutable 会把旧包钉死在浏览器/边缘缓存。
            # 这里只要"变了立刻失效、没变就 304"，不值得为几 MB 冒发错包的风险。
            result.headers['Cache-Control'] = 'no-cache'
        else:
            result.headers['Cache-Control'] = 'public, max-age=31536000, immutable'
    elif request.url.path.startswith('/api/'):
        # 接口响应一律不进缓存：里面有对方刚发的东西，也可能随登录账号变化。
        result.headers['Cache-Control'] = 'no-store'
    elif request.url.path.startswith('/static/stickers/'):
        # 贴纸文件内容不变，按内容寻址永久缓存，二次加载走本地缓存
        result.headers['Cache-Control'] = 'public, max-age=31536000, immutable'
    return result


class Credentials(BaseModel):
    username: str = Field(min_length=3, max_length=40, pattern=r'^[a-zA-Z0-9_.@-]+$')
    password: str = Field(min_length=10, max_length=128)
    name: str = Field(default='亲爱的', min_length=1, max_length=30)
    token: str = Field(default='', max_length=200)


def public_user(row):
    # 2.4.6 气泡各发各的：按人三键随成员载荷下发（与头像/昵称同一份）。
    # bubble_skin/bubble_fg：''=未设置；bubble_swap：NULL=未设置（老库 ALTER 后
    # 恒有列，row 取键不会 KeyError），0/1 归一成 false/true。
    out = {k: row[k] for k in ('id', 'username', 'name', 'admin', 'avatar',
                               'bubble_skin', 'bubble_fg')}
    out['bubble_swap'] = None if row['bubble_swap'] is None else bool(row['bubble_swap'])
    return out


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
        port = parts.port  # 非法端口在这里抛 ValueError
    except ValueError:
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
                trust_env=False, proxy=proxy) as client:
            upstream = await client.post(target, content=body, headers=headers)
    except httpx.HTTPError as exc:
        logging.getLogger('love.space').warning('ai proxy failed: %s %s', target, exc.__class__.__name__)
        return JSONResponse(
            {'error': {'message': f'上游不可达（{exc.__class__.__name__}），请检查网络或 AI_PROXY 设置'}},
            status_code=502)
    # 出图是长请求，503/504 到底是「账号没开通」还是「中间层超时」只能靠这条日志区分：
    # 成功与失败都用 warning 级别打，是因为 uvicorn 只把 WARNING 以上送到容器 stdout。
    elapsed = time.monotonic() - started
    host = urlparse(target).hostname or ''
    log = logging.getLogger('love.space')
    if upstream.status_code >= 400:
        try:
            detail = ((upstream.json() or {}).get('error') or {}).get('message', '')
        except Exception:
            detail = upstream.text[:240]
        log.warning('ai proxy 失败 %s %s %.1fs %s', upstream.status_code, host, elapsed, (detail or '')[:240])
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


@app.post('/api/setup')
def setup(body: Credentials, request: Request, response: Response):
    rate_limit(request, 'setup')
    required = os.getenv('SETUP_TOKEN', '')
    if required and not secrets.compare_digest(required, body.token):
        raise HTTPException(403, '初始化口令不正确')
    if not required and request.client.host not in {'127.0.0.1', '::1', 'testclient'}:
        raise HTTPException(403, '请在服务器设置 SETUP_TOKEN 后初始化')
    hashed = password_hash(body.password)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        if c.execute('SELECT count(*) FROM users').fetchone()[0]:
            raise HTTPException(409, '空间已经初始化')
        user_id = uid()
        c.execute('INSERT INTO users(id,username,name,password,admin,created) VALUES (?,?,?,?,1,?)',
                  (user_id, body.username.lower(), body.name.strip(), hashed, now()))
        login_session(c, user_id, response, request)
    return {'ok': True}


@app.post('/api/login')
def login(body: Credentials, request: Request, response: Response):
    rate_limit(request, 'login')
    with connect() as c:
        row = c.execute('SELECT * FROM users WHERE username=?', (body.username.lower(),)).fetchone()
        if not row or not password_ok(body.password, row['password']):
            raise HTTPException(401, '账号或密码不正确')
        login_session(c, row['id'], response, request)
    return {'ok': True}


@app.post('/api/logout')
def logout(request: Request, response: Response, user=Depends(current_user)):
    with connect() as c:
        c.execute('DELETE FROM sessions WHERE token=?', (digest_token(request.cookies.get('love_session', '')),))
    response.delete_cookie('love_session')
    return {'ok': True}


@app.post('/api/invite')
def invite(user=Depends(current_user)):
    with connect() as c:
        if c.execute('SELECT count(*) FROM users').fetchone()[0] >= 2:
            raise HTTPException(409, '你们已经绑定了')
        token = secrets.token_urlsafe(24)
        c.execute('DELETE FROM invites')
        c.execute('INSERT INTO invites VALUES (?,?,0)', (digest_token(token), now() + 86400))
    return {'token': token, 'expires_in': 86400}


@app.post('/api/join')
def join(body: Credentials, request: Request, response: Response):
    rate_limit(request, 'join')
    hashed = password_hash(body.password)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        invitation = c.execute('SELECT * FROM invites WHERE token=? AND used=0 AND expires>?',
                               (digest_token(body.token), now())).fetchone()
        if not invitation or c.execute('SELECT count(*) FROM users').fetchone()[0] != 1:
            raise HTTPException(403, '邀请已失效或空间已满')
        if c.execute('SELECT 1 FROM users WHERE username=?', (body.username.lower(),)).fetchone():
            raise HTTPException(409, '这个账号已经存在')
        user_id = uid()
        c.execute('INSERT INTO users(id,username,name,password,created) VALUES (?,?,?,?,?)',
                  (user_id, body.username.lower(), body.name.strip(), hashed, now()))
        c.execute('UPDATE invites SET used=1')
        login_session(c, user_id, response, request)
        db.notice(c, 'system', '你们的双人空间已开启', actor=user_id)
    return {'ok': True}


@app.get('/api/me')
def me(user=Depends(current_user)):
    with connect() as c:
        # 每个账号使用独立且不可预测的推送 topic，避免通知发给错误账号。
        # NTFY_ENABLED=0（默认）时不下发 topic：前端不连 WS、原生不启动前台服务。
        topic = db.ensure_push_topic(c, user['id']) if ntfy_enabled() else None
        return {'user': public_user(user), 'users': [public_user(u) for u in c.execute('SELECT * FROM users')],
                'space': db.setting(c, 'space'), 'unread': c.execute('SELECT count(*) FROM notices WHERE user_id=? AND seen=0', (user['id'],)).fetchone()[0],
                'chat_unread': c.execute("SELECT count(*) FROM notices WHERE user_id=? AND seen=0 AND event='chat'", (user['id'],)).fetchone()[0],
                'ntfy_topic': topic, 'ntfy_server': ntfy_server_url() if topic else None}


class Profile(BaseModel):
    name: str = Field(min_length=1, max_length=30)
    avatar: str = ''
    old_password: str = ''
    new_password: str = ''
    # 2.4.6 气泡各发各的：按人三键。None=本次不改；bubble_skin/bubble_fg 用 ''
    # 表示清空（bubble_skin='' 时连同 fg/swap 一起清空=恢复未设置整体）；
    # bubble_swap 只能设置 true/false（独立清空无入口，随 skin='' 整体清空，
    # 摘要注明取舍）。Profile 没有 user id 字段，pydantic 对额外字段默认忽略
    # ——请求里带别人的 id 一律被丢弃，永远只改当前登录用户自己。
    bubble_skin: str | None = Field(default=None, max_length=80)
    bubble_fg: str | None = Field(default=None, max_length=8)
    bubble_swap: bool | None = None


def validate_bubble_skin(skin):
    """按人皮肤 id 必须在 /api/bubbles 目录内（与清单同一套正则与排除规则），
    不存在 → 422 透传文案。镜像图 <名>-r.png 不是可选皮肤，一并拒绝。"""
    m = re.fullmatch(r'([A-Za-z0-9_-]{1,24})/([A-Za-z0-9_-]{1,40})\.png', skin or '')
    if not m or (m.group(2) + '.png').endswith('-r.png'):
        raise HTTPException(422, '没有这张气泡')
    path = _bubble_dir() / m.group(1) / (m.group(2) + '.png')
    if not path.is_file():
        raise HTTPException(422, '没有这张气泡')


@app.put('/api/profile')
def profile(body: Profile, user=Depends(current_user)):
    with connect() as c:
        validate_owned_image(c, body.avatar, user['id'])
        # 按人三键：先全部校验通过再落库（一次 UPDATE，半途不写脏数据）。
        # bubble_skin=''：清空=三键整体回未设置（不走 COALESCE，直接置空）。
        # 其余情况三参数恒绑定，None=保留现值（COALESCE），值=设置。
        sets = {'name': body.name, 'avatar': body.avatar}
        if body.bubble_skin is not None and body.bubble_skin != '':
            validate_bubble_skin(body.bubble_skin)
        if body.bubble_fg is not None and body.bubble_fg not in ('', 'dark', 'light'):
            raise HTTPException(422, '字色只能是深色或浅色')
        if body.bubble_skin == '':
            c.execute("UPDATE users SET name=:name, avatar=:avatar,"
                      " bubble_skin='', bubble_fg='', bubble_swap=NULL WHERE id=:id",
                      {**sets, 'id': user['id']})
        else:
            sets['bubble_skin'] = body.bubble_skin
            sets['bubble_fg'] = body.bubble_fg
            sets['bubble_swap'] = None if body.bubble_swap is None else (1 if body.bubble_swap else 0)
            c.execute('UPDATE users SET name=:name, avatar=:avatar,'
                      ' bubble_skin=COALESCE(:bubble_skin, bubble_skin),'
                      ' bubble_fg=COALESCE(:bubble_fg, bubble_fg),'
                      ' bubble_swap=COALESCE(:bubble_swap, bubble_swap) WHERE id=:id',
                      {**sets, 'id': user['id']})
        if body.new_password:
            if not password_ok(body.old_password, user['password']):
                raise HTTPException(403, '原密码不正确')
            c.execute('UPDATE users SET password=? WHERE id=?', (password_hash(body.new_password), user['id']))
            c.execute('DELETE FROM sessions WHERE user_id=?', (user['id'],))
    return {'ok': True, 'login_required': bool(body.new_password)}


def validate_owned_image(c, mid, user_id):
    if mid:
        row = c.execute('SELECT * FROM media WHERE id=? AND owner=?', (mid, user_id)).fetchone()
        if not row or not row['mime'].startswith('image/'):
            raise HTTPException(422, '请选择自己上传的照片')
        # 头像 / 封面 / 背景 / pose_ai 同族：首次绑定定区 space；
        # 拿已有媒体当封面是引用，zone 已有值时 classify_media 直接跳过。
        db.mark_attached(c, [mid], zone='space')


# 首页封面（hero 卡）的显示区域：x/y 是 object-position 的百分比，z 是放大倍数。
# 存在 space 里而不是把图裁好再存：原图不损失、随时可反悔，两个人在不同尺寸的屏幕上看到的是同一套构图。
COVER_POS_DEFAULT = {'x': 50.0, 'y': 50.0, 'z': 1.0}


def clean_cover_pos(raw):
    """把裁剪参数规范成 {x, y, z}。非法值一律回落到默认值——
    一个坏字段不该把首页打成空白，所以这里只夹紧不报错。"""
    if not isinstance(raw, dict):
        return dict(COVER_POS_DEFAULT)
    out = {}
    for key, lo, hi, dflt in (('x', 0.0, 100.0, 50.0), ('y', 0.0, 100.0, 50.0), ('z', 1.0, 3.0, 1.0)):
        try:
            val = float(raw.get(key, dflt))
        except (TypeError, ValueError):
            val = dflt
        if val != val or val in (float('inf'), float('-inf')):   # NaN / inf
            val = dflt
        out[key] = round(min(hi, max(lo, val)), 2)
    return out


class Space(BaseModel):
    name: str = Field(min_length=1, max_length=60)
    since: str = ''
    cover: str = ''
    # 封面在 hero 卡里的构图。None = 客户端没带这个字段（旧前端/旧 APK），沿用库里的原值
    cover_pos: dict | None = None
    theme: str = 'rose'
    custom_color: str = Field(default='', max_length=7)
    motion: bool = True
    timezone: str = 'Asia/Shanghai'
    # 聊天壁纸。None 表示"客户端没带这个字段"（旧版前端/旧 APK 保存空间设置时），
    # 此时沿用库里的原值——否则旧客户端一保存就把壁纸清空了。
    # 空间级那三个字段是「没单独设置的人」用的共同默认值。
    chat_bg: str | None = Field(default=None, max_length=20)
    chat_bg_media: str | None = Field(default=None, max_length=64)
    chat_bg_dim: int | None = None
    # 每人一份的聊天背景：{用户 id: {bg, media, dim}}。谁都能替对方设（这是两个人的空间）。
    chat_bg_users: dict[str, dict] | None = None
    # 这次要改谁的背景；留空表示改共同默认值（旧客户端的行为）
    chat_bg_target: str | None = Field(default=None, max_length=64)
    # 聊天气泡皮肤，形如 "p1/1000.png"；空串表示用回默认的圆角气泡。
    # None = 旧客户端没带这个字段，沿用原值（否则旧版一保存就把皮肤清掉）。
    chat_bubble: str | None = Field(default=None, max_length=80)
    # 皮肤上的字色：气泡图的底色深浅不一，白字/深字只能由人选一次。
    chat_bubble_fg: str | None = Field(default=None, max_length=8)
    # 气泡皮肤的左右镜像要不要对调。素材是网上收的整图，"装饰/尾巴"画在左边还是
    # 右边全看作者，而且三个包并不统一（p1 多朝右、p2 多朝左），没法靠一张图判断。
    # 于是留一个开关：默认对调（原图给"我"那侧），不合适一键换回来。
    chat_bubble_swap: bool | None = None


# 内置壁纸预设（前端 CSS 里同名实现）；'photo' 表示用自己上传的照片，'' 表示默认无壁纸
CHAT_BG_PRESETS = {'sakura', 'night', 'cream', 'mint', 'stars'}
CHAT_BG_DEFAULT_DIM = 35
# 七套内置主题 + 'custom'。必须跟 static/app.js 的 THEME_IDS 对齐——
# 少一个就会在保存时报 422，而这条文案把日期/时区/主题/背景全归成一句，
# 用户根本看不出是主题的问题（1.7.13 海盐汽水保存失败就是这么来的）。
SPACE_THEMES = {'rose', 'peach', 'lemon', 'mint', 'sky', 'lavender', 'cocoa'}


@app.put('/api/space')
def space(body: Space, user=Depends(current_user)):
    try:
        ZoneInfo(body.timezone)
        if body.since:
            try:
                dt.date.fromisoformat(body.since)
            except ValueError:
                raise ValueError('相恋日期的格式不对')
        if body.theme not in SPACE_THEMES | {'custom'}:
            raise ValueError('未知的主题配色')
        if body.theme == 'custom' and not re.fullmatch(r'#[0-9a-fA-F]{6}', body.custom_color):
            raise ValueError('自定义颜色要是 #RRGGBB')
        if body.theme != 'custom':
            body.custom_color = ''
        if body.chat_bg is not None and body.chat_bg not in CHAT_BG_PRESETS | {'', 'photo'}:
            raise ValueError('聊天背景参数不正确')
        if body.chat_bg_dim is not None and not 0 <= body.chat_bg_dim <= 80:
            raise ValueError('聊天背景的对比度超出范围')
        if body.chat_bubble is not None and body.chat_bubble:
            if not re.fullmatch(r'[A-Za-z0-9_-]{1,24}/[A-Za-z0-9_-]{1,40}\.png', body.chat_bubble):
                raise ValueError('气泡皮肤的名字不对')
        if body.chat_bubble_fg not in (None, '', 'dark', 'light'):
            raise ValueError('气泡字色只能选深色或浅色')
    except ValueError as exc:
        # 逐项自带中文说明就透出去，比笼统一句好定位
        raise HTTPException(422, str(exc) or '请检查日期、时区、主题和聊天背景')
    except Exception:
        raise HTTPException(422, '请检查日期、时区、主题和聊天背景')
    with connect() as c:
        old = db.setting(c, 'space') or {}
        data = body.model_dump()
        # ── 聊天背景：每人一份，谁都能替对方设 ──
        # 带 chat_bg_target 表示"改某个人那份"，此时不动空间级那三个字段（它们是共同默认值）。
        target = data.pop('chat_bg_target', None)
        if target:
            members = [r['id'] for r in c.execute('SELECT id FROM users').fetchall()]
            if target not in members:
                raise HTTPException(422, '找不到要设置背景的人')
            bg = data['chat_bg'] or ''
            media = data['chat_bg_media'] or ''
            dim = data['chat_bg_dim'] if data['chat_bg_dim'] is not None else CHAT_BG_DEFAULT_DIM
            if bg not in CHAT_BG_PRESETS | {'', 'photo'} or not 0 <= dim <= 80:
                raise HTTPException(422, '聊天背景参数不正确')
            # 切回预设时清掉照片引用，否则这张图会一直被判定为"正在使用"而无法清理
            if bg != 'photo':
                media = ''
            elif not media:
                raise HTTPException(422, '请先选择一张照片作为聊天背景')
            elif media != (old.get('chat_bg_users') or {}).get(target, {}).get('media'):
                validate_owned_image(c, media, user['id'])
            bg_users = dict(old.get('chat_bg_users') or {})
            bg_users[target] = {'bg': bg, 'media': media, 'dim': dim}
            data['chat_bg_users'] = bg_users
            # 个人背景的改动不落到共同默认值上，否则两个人会互相顶掉对方的默认
            for key, default in (('chat_bg', ''), ('chat_bg_media', ''), ('chat_bg_dim', CHAT_BG_DEFAULT_DIM)):
                data[key] = old.get(key, default)
        else:
            # 旧客户端没带壁纸字段时保留原值，别把对方设好的背景抹掉
            fallback = {'chat_bg': '', 'chat_bg_media': '', 'chat_bg_dim': CHAT_BG_DEFAULT_DIM}
            for key in fallback:
                if data.get(key) is None:
                    data[key] = old.get(key, fallback[key])
            # 切回预设时清掉照片引用，否则这张图会一直被判定为"正在使用"而无法清理
            if data['chat_bg'] != 'photo':
                data['chat_bg_media'] = ''
            elif not data['chat_bg_media']:
                raise HTTPException(422, '请先选择一张照片作为聊天背景')
            elif data['chat_bg_media'] != old.get('chat_bg_media'):
                validate_owned_image(c, data['chat_bg_media'], user['id'])
        if data.get('chat_bg_users') is None:
            data['chat_bg_users'] = old.get('chat_bg_users') or {}
        # 气泡皮肤同理：旧客户端不带这个字段时保留现状，别一保存就退回默认气泡
        if data.get('chat_bubble') is None:
            data['chat_bubble'] = old.get('chat_bubble') or ''
        if data.get('chat_bubble_fg') is None:
            data['chat_bubble_fg'] = old.get('chat_bubble_fg') or 'dark'
        # 左右互换：库里还没有这个键的老空间按"对调"起步（素材多数画成了右侧样式，
        # 原图给"我"才顺眼），用户自己点过开关就以库里的为准
        if data.get('chat_bubble_swap') is None:
            data['chat_bubble_swap'] = bool(old.get('chat_bubble_swap', True))
        # 旧客户端保存空间设置时不会带 cover_pos，此时保留主人已经调好的构图
        data['cover_pos'] = clean_cover_pos(
            body.cover_pos if body.cover_pos is not None else old.get('cover_pos'))
        if body.cover != old.get('cover'):
            validate_owned_image(c, body.cover, user['id'])
        db.set_setting(c, 'space', data)
    return {'ok': True}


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
        st['position'] = min(float(st.get('position') or 0) + elapsed, dur if dur > 0 else 1e9)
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
        info = watch_shared._verify_token(b'capy-cover-v1', t)
        sid, provider = info['k'].split(':', 1)
        with connect() as c:
            svc = _drama_svc(c, sid, provider)
        if not watch_shared._same_origin(info['u'], svc['base']):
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


class RecordInput(BaseModel):
    # 客户端打开编辑器时看到的原始正文。旧客户端可省略。
    base_body: dict | None = None
    kind: str
    body: dict
    client_id: str | None = Field(default=None, max_length=100)


class PersonalWishInput(BaseModel):
    title: str = Field(min_length=1, max_length=100)
    content: str = Field(min_length=1, max_length=20000)
    password: str = Field(min_length=6, max_length=128)
    client_id: str | None = Field(default=None, max_length=100)


class PersonalWishUnlockInput(BaseModel):
    password: str = Field(min_length=1, max_length=128)


from . import trips, journey_maps


@app.post('/api/trips/road')
async def trip_road(query: journey_maps.Road, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-road', 60, 300)
    return await journey_maps.road(query)


@app.post('/api/trips/weather')
async def trip_weather(query: journey_maps.Weather, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-weather', 30, 300)
    return await journey_maps.weather(query)


@app.post('/api/trips/plan')
async def trip_plan(query: trips.TravelPrompt, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-plan', 6, 300)
    return await trips.suggest_trip(query)


@app.post('/api/trips/places')
async def trip_places(query: trips.PlaceQuery, request: Request, user=Depends(current_user)):
    rate_limit(request, 'trip-places', 60, 300)
    return await trips.places(query)


def clean_body(c, kind, data, user_id, previous=None):
    if kind == 'trip':
        data = trips.clean_trip(data, previous, user_id)
    if kind not in db.KINDS:
        raise HTTPException(422, '未知记录类型')
    if kind == 'personal_wish':
        raise HTTPException(422, '个人心愿请使用专属加密接口保存')
    permitted = {'title', 'content', 'date', 'media', 'album', 'publish_at', 'annual', 'remind_days',
                 'category', 'done', 'emoji', 'target', 'completion_post', 'sticker', 'amount',
                 'start', 'cycle', 'length', 'flow', 'symptoms',
                 'color', 'pain', 'sex', 'mood', 'weight', 'discharge', 'temp',
                 'reply_to', 'pinned', 'location', 'song', 'watch_invite',
                 'album_only', 'dur', 'lock_mode',
                 'order_no', 'merchant', 'item_name', 'source_app', 'pay_mode', 'daifu_role',
                 'auto_captured', 'dedup_key', 'scope'}
    if kind == 'music':
        permitted.update({'lyrics'})
        if not isinstance(data.get('lyrics', ''), str) or len(data.get('lyrics', '')) > 30000:
            raise HTTPException(422, '歌词最多 30000 字')
    if kind == 'trip':
        permitted.update({'days', 'entries', 'budget', 'revision', 'plans', 'confirmed', 'journey'})
    body = {k: v for k, v in data.items() if k in permitted}
    if 'watch_invite' in body:
        invite = body['watch_invite']
        if not isinstance(invite, dict) or invite.get('v') != 1:
            raise HTTPException(422, '邀请卡片格式不正确')
        clean_inv = {'v': 1}
        inv_title = str(invite.get('title') or '').strip()[:120]
        inv_src = str(invite.get('source_label') or '').strip()[:40]
        if inv_title:
            clean_inv['title'] = inv_title
        if inv_src:
            clean_inv['source_label'] = inv_src
        body['watch_invite'] = clean_inv
    # 2.4.12 裁定1：顶层 dur（秒）= 投放文件夹入库的本地歌曲时长。
    # 非负数校验、非法直接丢弃（不报错——手造请求的脏值不该毁掉整条记录）。
    if 'dur' in body:
        dur_val = body['dur']
        try:
            dur_val = int(dur_val)
        except (TypeError, ValueError):
            dur_val = -1
        if dur_val < 0:
            body.pop('dur', None)
        else:
            body['dur'] = min(dur_val, 86400)
    if kind == 'album':
        if 'lock_mode' in body:
            raw_mode = str(body.get('lock_mode') or 'none').strip().lower()
            if raw_mode not in {'none', 'shared', 'personal'}:
                raise HTTPException(422, '加密相册类型不正确')
            if raw_mode == 'none':
                body.pop('lock_mode', None)
            else:
                body['lock_mode'] = raw_mode
        elif previous and previous.get('lock_mode') in {'shared', 'personal'}:
            body['lock_mode'] = previous['lock_mode']
    else:
        body.pop('lock_mode', None)
    if 'album_only' in body:
        # 传照片专属动态的显式标记（2.4.2）：只有 body 里带这个键的 post 才
        # 会被动态列表收口过滤（见 GET /api/records）；禁止按"正文为空"之类
        # 特征猜测——正常发动态（哪怕纯图无字）绝不带这个键。
        if not isinstance(body['album_only'], bool):
            raise HTTPException(422, '标记格式不正确')
    elif kind == 'post' and previous and previous.get('album_only') is True:
        # 编辑既有标记记录时客户端以原始 body 为底只盖改动键，可能不显式
        # 带这个键：保留原标记，防止半截 body 的 PUT 把标记洗掉，退化成
        # 普通动态重新出现在时光里。
        body['album_only'] = True
    if 'location' in body:
        # 聊天里的「位置」消息：只存经纬度，地名让客户端去地图里显示，
        # 免得把第三方逆地理编码服务写进数据层。
        loc = body['location']
        if not isinstance(loc, dict):
            raise HTTPException(422, '位置格式不正确')
        try:
            lat, lng = float(loc.get('lat')), float(loc.get('lng'))
        except (TypeError, ValueError):
            raise HTTPException(422, '位置坐标不正确')
        if not (-90 <= lat <= 90 and -180 <= lng <= 180):
            raise HTTPException(422, '位置坐标超出范围')
        body['location'] = {'lat': round(lat, 5), 'lng': round(lng, 5)}
    if 'song' in body:
        # 聊天里分享的歌：只存歌单条目的摘要 + 音频媒体 id，不复制音频文件本身。
        song = body['song']
        if not isinstance(song, dict):
            raise HTTPException(422, '歌曲格式不正确')
        title = song.get('title')
        artist = song.get('artist') or ''
        mid = song.get('mid') or ''
        if not isinstance(title, str) or not title.strip() or len(title) > 120:
            raise HTTPException(422, '歌名不能为空且不超过 120 字')
        if not isinstance(artist, str) or len(artist) > 200:
            raise HTTPException(422, '歌手信息过长')
        if not isinstance(mid, str) or not re.fullmatch(r'[0-9A-Za-z_-]{0,64}', mid):
            raise HTTPException(422, '音频编号不正确')
        # 在线搜来的歌可能只有网易云/开源接口的 song_id 或试听/外链地址；两个都没有就拦掉。
        src = _music_url(song.get('src'))
        art = _music_url(song.get('art'))
        provider = str(song.get('provider') or '').strip().lower()[:32]
        song_id = str(song.get('song_id') or song.get('id') or '').strip()[:64]
        if not mid and not src and not song_id:
            raise HTTPException(422, '这首歌没有可播放的音频')
        try:
            dur = int(song.get('dur') or 0)
        except (TypeError, ValueError):
            dur = 0
        song_clean = {'title': title.strip()[:120], 'artist': artist.strip()[:200], 'mid': mid,
                      'src': src, 'art': art, 'dur': max(0, min(3600, dur))}
        if provider:
            song_clean['provider'] = provider
        if song_id:
            song_clean['song_id'] = song_id
        if kind == 'music':
            if song.get('art') and not art and song.get('art') != ((previous or {}).get('song') or {}).get('art'):
                raise HTTPException(422, '请使用支持的音乐平台封面地址')
            prior = (previous or {}).get('song') or {}
            if mid and prior.get('mid') == mid:
                for key in ('sha256', 'source_key'):
                    if key in prior:
                        song_clean[key] = prior[key]
        body['song'] = song_clean
    if 'sticker' in body and (not isinstance(body['sticker'], str)
                              or not re.fullmatch(r'/static/stickers/[a-z0-9]+/\d+\.(webm|webp)', body['sticker'])):
        raise HTTPException(422, '表情格式不正确')
    for key in ('title', 'content', 'date', 'album', 'category', 'emoji', 'target', 'completion_post'):
        if key in body and (not isinstance(body[key], str) or len(body[key]) > (20000 if key == 'content' else 200)):
            raise HTTPException(422, '文字长度或格式不正确')
    for key in ('annual', 'done'):
        if key not in body:
            continue
        if not isinstance(body[key], (bool, str)):
            raise HTTPException(422, '状态格式不正确')
        if key == 'annual' and isinstance(body[key], str) and body[key] != 'lunar':
            raise HTTPException(422, '重复方式仅支持 每年公历 / 每年农历 / 一次')
    if 'remind_days' in body and (type(body['remind_days']) is not int or not 0 <= body['remind_days'] <= 365):
        raise HTTPException(422, '提前提醒天数需在 0–365 之间')
    if 'amount' in body:
        # 账本金额：只接受数字，落库前统一成两位小数；上限 1 亿，挡住误输的长串数字
        try:
            amount = round(float(body['amount']), 2)
        except (TypeError, ValueError):
            raise HTTPException(422, '金额格式不正确')
        if not 0 <= amount <= 100000000:
            raise HTTPException(422, '金额需在 0–1 亿之间')
        body['amount'] = amount
    if kind == 'ledger':
        for k, limit in (('order_no', 100), ('merchant', 120), ('item_name', 200),
                         ('source_app', 64), ('dedup_key', 128)):
            if k in body:
                v = str(body[k] or '').strip()
                if k == 'order_no':
                    v = auto_ledger.normalize_order_no(v)
                if v:
                    body[k] = v[:limit]
                else:
                    body.pop(k, None)
        if 'pay_mode' in body:
            pm = str(body['pay_mode'] or 'normal').strip().lower()
            if pm in auto_ledger.PAY_MODES and pm != 'normal':
                body['pay_mode'] = pm
            else:
                body.pop('pay_mode', None)
        if 'daifu_role' in body:
            dr = str(body['daifu_role'] or '').strip().lower()
            if dr in {'payer', 'requester'}:
                body['daifu_role'] = dr
            else:
                body.pop('daifu_role', None)
        if 'auto_captured' in body:
            if isinstance(body['auto_captured'], bool):
                if not body['auto_captured']:
                    body.pop('auto_captured', None)
            else:
                body.pop('auto_captured', None)
        if 'scope' in body:
            sc = str(body['scope'] or 'shared').strip().lower()
            if sc == 'personal':
                body['scope'] = 'personal'
            else:
                body.pop('scope', None)
    else:
        for k in ('order_no', 'merchant', 'item_name', 'source_app', 'pay_mode',
                  'daifu_role', 'auto_captured', 'dedup_key', 'scope'):
            body.pop(k, None)
    if kind == 'period':
        # 生理期只有一种 kind，靠字段分两类行：
        #   · 经期行：有 start，记这次从哪天来、来几天，参与周期推算
        #   · 日记录行：有 date、没有 start，记那一天的量/色/痛感/心情/体重/体温
        # cycle/length 允许用户手工改（默认由历史自动推算），但必须落在生理上说得通的区间，
        # 否则日历和预测会画出不可能的格子。
        for key in ('cycle', 'length'):
            if body.get(key) in (None, ''):
                body.pop(key, None)
                continue
            if type(body[key]) is not int or not (15 <= body[key] <= 60 if key == 'cycle' else 1 <= body[key] <= 15):
                raise HTTPException(422, '周期需在 15–60 天、经期需在 1–15 天之间')
        # flow 从「少/中/多」扩成 1–5 档，旧数据里的中文档位继续认，不至于打不开老记录
        flow = body.get('flow')
        if flow in (None, ''):
            body.pop('flow', None)
        elif not (flow in ('少', '中', '多') or (type(flow) is int and 1 <= flow <= 5)):
            raise HTTPException(422, '经量只能是 1–5 档')
        # 档位字段统一按 1..N 编号落库：文案和图标只活在前端，加选项不用改后端
        for key, top, name in (('color', 5, '颜色'), ('pain', 5, '痛感'),
                               ('discharge', 5, '白带'), ('mood', 20, '心情')):
            if key not in body:
                continue
            value = body[key]
            if value in (None, ''):
                body.pop(key)
                continue
            if type(value) is not int or not 1 <= value <= top:
                raise HTTPException(422, f'{name}的档位不正确')
        sex = body.get('sex')
        if sex is not None:
            # 一天可以有好几次，每次单独记措施（w）和时间（t）。两种形状都收：
            #   [2, 4]                      —— 早期版本只记了措施编号
            #   [{'t': '16:14', 'w': [2]}]  —— 现在的一次记录
            # 落库前统一成后者，前端只处理一种形状。
            if not isinstance(sex, list) or len(sex) > 8:
                raise HTTPException(422, '最多记八次')
            entries = []
            for item in sex:
                if type(item) is int:
                    if not 1 <= item <= 10:
                        raise HTTPException(422, '避孕方式的选项不正确')
                    entries.append({'t': '', 'w': [item]})
                    continue
                if not isinstance(item, dict):
                    raise HTTPException(422, '避孕方式的选项不正确')
                ways = item.get('w') or []
                if not isinstance(ways, list) or len(ways) > 10 \
                        or any(type(w) is not int or not 1 <= w <= 10 for w in ways):
                    raise HTTPException(422, '避孕方式的选项不正确')
                when = item.get('t') or ''
                if when:
                    if not isinstance(when, str) or not re.fullmatch(r'([01]\d|2[0-3]):[0-5]\d', when):
                        raise HTTPException(422, '时间格式不正确')
                entries.append({'t': when, 'w': list(dict.fromkeys(ways))})
            body['sex'] = entries
        for key, low, high, name in (('weight', 20.0, 300.0, '体重'), ('temp', 30.0, 45.0, '体温')):
            if key not in body:
                continue
            try:
                value = round(float(body[key]), 1)
            except (TypeError, ValueError):
                body.pop(key)
                continue
            if not low <= value <= high:
                raise HTTPException(422, f'{name}需在 {low:g}–{high:g} 之间')
            body[key] = value
        symptoms = body.get('symptoms')
        if symptoms is not None:
            if not isinstance(symptoms, list) or len(symptoms) > 20 \
                    or any(not isinstance(s, str) or not s.strip() or len(s) > 16 for s in symptoms):
                raise HTTPException(422, '症状最多二十项，每项不超过十六个字')
            body['symptoms'] = list(dict.fromkeys(s.strip() for s in symptoms if s.strip()))
    for key in ('date', 'target', 'start'):
        if body.get(key):
            try:
                dt.date.fromisoformat(body[key])
            except ValueError:
                raise HTTPException(422, '日期格式不正确')
    if kind != 'chat':
        # 引用/置顶只对聊天消息有意义，别的类型带进来一律丢掉，不留脏字段
        body.pop('reply_to', None)
        body.pop('pinned', None)
    if 'reply_to' in body:
        # 只存「引用了哪条 + 当时那句话的摘要」：原消息之后被撤回或改掉，引用条也还看得懂
        quote = body['reply_to']
        if quote in (None, '', {}):
            body.pop('reply_to')
        elif not isinstance(quote, dict):
            raise HTTPException(422, '引用的消息格式不正确')
        else:
            rid = str(quote.get('id') or '').strip()
            if not rid or len(rid) > 64:
                raise HTTPException(422, '引用的消息格式不正确')
            text = quote.get('text') or ''
            body['reply_to'] = {'id': rid, 'text': str(text)[:80]}
    if 'pinned' in body and not isinstance(body['pinned'], bool):
        raise HTTPException(422, '置顶状态不正确')
    if kind == 'anniversary' and not body.get('date'):
        raise HTTPException(422, '请选择纪念日日期')
    if kind == 'period' and not (body.get('start') or body.get('date')):
        raise HTTPException(422, '请选择这次经期开始的日期')
    mids = body.get('media', [])
    if not isinstance(mids, list) or len(mids) > 30 or any(not isinstance(m, str) for m in mids):
        raise HTTPException(422, '每条记录最多添加三十个附件')
    body['media'] = list(dict.fromkeys(mids))
    if kind in {'album', 'anniversary', 'wish', 'habit', 'question', 'music'} and not body.get('title', '').strip():
        raise HTTPException(422, '请填写标题')
    if kind in {'post', 'diary', 'surprise', 'note', 'chat'} and not (
            body.get('content', '').strip() or mids or body.get('sticker')
            or body.get('location') or body.get('song') or body.get('watch_invite')):
        raise HTTPException(422, '写点什么或添加一个附件吧')
    if kind == 'question' and mids:
        raise HTTPException(422, '问答暂不支持附件')
    for mid in mids:
        row = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        # 上一行的 media_visible 已经涵盖"能被引用"的判断；原来后面还跟着一条
        # 完全等价的重复校验，等于每张图多付一次全表扫描的代价
        if not row or not db.media_visible(c, mid, user_id):
            raise HTTPException(403, '附件不可访问')
        if kind == 'trip' and not row['mime'].startswith('image/'):
            raise HTTPException(422, '旅记只支持图片附件')
    if mids:
        # 附件随记录保存，脱离"未使用"状态，不再被孤儿清理
        # （原来靠 AFTER UPDATE ON media 触发器顺带推进共享 revision，已改为显式调用）
        # 2.4.11：按记录 kind 首次定区（album 按 timeline 引用计——裁定1）
        db.mark_attached(c, mids, zone=db.zone_for_kind(kind, body))
    if body.get('album'):
        album = c.execute('SELECT * FROM records WHERE id=? AND kind=\'album\' AND deleted IS NULL', (body['album'],)).fetchone()
        if not album or not db.visible(album, user_id):
            raise HTTPException(422, '相册不存在')
    if kind == 'surprise':
        value = body.get('publish_at')
        if not isinstance(value, (int, float)) or not now() < value < now() + 50 * 366 * 86400:
            raise HTTPException(422, '请选择未来的公开时间')
    else:
        body.pop('publish_at', None)
    return body


# serialize / serialize_many 的唯一实现在 app/serializers.py，顶部直接 import。
# 这里曾留过一份逐字相同的副本，把 import 遮蔽掉：改了 serializers.py 却不生效，
# 两份实现迟早各自漂移。别再往这儿加同名函数（见 tests/test_import_graph.py 守卫）。


@app.get('/api/records')
def records(kind: str = '', q: str = '', author: str = '', date: str = '', media_type: str = '',
            trash: bool = False, limit: int = 0, before: float = 0, before_id: str = '',
            exclude: str = '', include_album_only: bool = False, user=Depends(current_user)):
    with connect() as c:
        # 上限 1000：首屏要把「除聊天外」的记录一次拿全（纪念日、清单、账本这些增长很慢），
        # 聊天自己有独立的 200 条窗口。原来卡在 200，聊天一多就把老纪念日挤出窗口。
        limit = min(max(limit, 0), 1000)
        clauses, params = [], []
        if trash:
            clauses.extend(['author=?', 'deleted IS NOT NULL'])
            params.append(user['id'])
        else:
            clauses.append('deleted IS NULL')
            if not kind:
                clauses.append("kind NOT IN ('diary','draft','surprise')")
        kinds = [value for value in kind.split(',') if value]
        if kinds:
            clauses.append('kind IN (' + ','.join('?' for _ in kinds) + ')')
            params.extend(kinds)
        # 传照片专属动态（album_only=true 的 post）只进相册（2.4.2）：
        # 动态列表/搜索的唯一收口在这里过滤一次，App 时光、Web 时光、
        # 站内搜索全部覆盖；回收站（trash）不过滤，删除/恢复链路照常。
        # SQLite `x IS NOT 1`：键不存在（NULL）与非 1 值都算未标记。
        # 只在可能含 post 的查询上加条件（未指定 kind 或显式含 post）。
        if not trash and not include_album_only and (not kinds or 'post' in kinds):
            clauses.append("json_extract(body,'$.album_only') IS NOT 1")
        # 独立的排除列表：比让前端把十几个类型名拼进 kind 更好读，也不会漏
        excluded = [value for value in exclude.split(',') if value]
        # 生理期在独立的 period.db 里：列表要把它并进来，前端不必知道换了库。
        # 只有 period 一种类型时直接查分库，别白跑一遍主库。
        only_period = kinds == ['period']
        merge_period = (not only_period and (not kinds or 'period' in kinds)
                        and 'period' not in excluded and not media_type)
        # 还有没搬完的旧行（迁移失败/正在迁移）时，让主库查询照旧兜住它，别返回空列表
        if only_period and not period.pending_count():
            return period.rows_for(user['id'], author=author, date=date, q=q, trash=trash,
                                   before=before, before_id=before_id, limit=limit)
        if excluded:
            clauses.append('kind NOT IN (' + ','.join('?' for _ in excluded) + ')')
            params.extend(excluded)
        if author:
            clauses.append('author=?')
            params.append(author)
        date_in_python = bool(date and (trash or any(value in db.PRIVATE for value in kinds)))
        if date and not date_in_python:
            clauses.append("json_extract(body,'$.date')=?")
            params.append(date)
        other_personal_albums = set()
        if not trash:
            for arow in c.execute("SELECT id,author,body FROM records WHERE kind='album' AND deleted IS NULL"):
                try:
                    abody = json.loads(arow['body']) if isinstance(arow['body'], str) else {}
                except Exception:
                    abody = {}
                if abody.get('lock_mode') == 'personal' and arow['author'] != user['id']:
                    other_personal_albums.add(arow['id'])
        result, cursor_time, cursor_id = [], before, before_id
        while True:
            page_clauses, page_params = list(clauses), list(params)
            if cursor_time:
                page_clauses.append('(created<? OR (created=? AND id<?))')
                page_params.extend([cursor_time, cursor_time, cursor_id])
            sql = 'SELECT * FROM records WHERE ' + ' AND '.join(page_clauses) + ' ORDER BY created DESC,id DESC LIMIT ?'
            batch_size = 500 if not limit else min(500, max(100, (limit + 1 - len(result)) * 4))
            rows = c.execute(sql, (*page_params, batch_size)).fetchall()
            if not rows:
                break
            cursor_time, cursor_id = rows[-1]['created'], rows[-1]['id']
            candidates = []
            for row in rows:
                if not trash and not db.visible(row, user['id']):
                    continue
                body = db.body_decode(row)
                if not trash and other_personal_albums and body.get('album') in other_personal_albums:
                    continue
                if date_in_python and body.get('date') != date:
                    continue
                if q:
                    searchable = str(body.get('content') or '') + str(body.get('title') or '')
                    if row['kind'] == 'chat':
                        if body.get('recalled'):
                            continue
                        reply = body.get('reply_to')
                        if isinstance(reply, dict):
                            searchable += ' ' + str(reply.get('text') or '')
                    if q.casefold() not in searchable.casefold():
                        continue
                candidates.append(row)
            items = serialize_many(c, candidates, user['id'])
            if media_type:
                items = [item for item in items if any(m['mime'].startswith(media_type + '/') for m in item['media'])]
            result.extend(items)
            if limit and len(result) > limit:
                break
            if len(rows) < batch_size:
                break
        if limit:
            result = result[:limit]
        if merge_period:
            # 分库的记录并进同一个倒序列表——前端 recordsOf('period') 照旧能拿到
            result.extend(period.rows_for(user['id'], author=author, date=date, q=q, trash=trash,
                                          before=before, before_id=before_id, limit=limit))
            result.sort(key=lambda item: (item['created'], item['id']), reverse=True)
            if limit:
                result = result[:limit]
    return result


# ── 生理期：独立库的读写入口 ────────────────────────────────────────
# 生理期在你们两个人之间没有"共享/私密"之分：谁都能记、谁都能改，
# 页面看到的也是同一份周期。这里只管"写哪个库"以及跨库副作用的顺序：
# 先提交分库，再回主库推 revision / 发通知。

def _period_touch():
    """分库写完之后回主库推进版本号：两边都要刷新。"""
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        db.bump_shared(c)


def _notice_meta(c, body):
    """给通知标题用的旁证：首个附件的 mime + 所属相册名（2.8.1）。

    只读两条轻查询，取不到一律给空值——标题构造必须容错，不许因旁证失败
    让整条记录的创建路径报错。
    """
    mime = None
    media_ids = body.get('media') or []
    if media_ids:
        row = c.execute('SELECT mime FROM media WHERE id=?', (media_ids[0],)).fetchone()
        if row:
            mime = row['mime']
    album_name = ''
    aid = body.get('album')
    if aid:
        arow = c.execute("SELECT kind, body FROM records WHERE id=? AND kind='album'", (aid,)).fetchone()
        if arow:
            album_name = notice_title.plain(db.body_decode(arow).get('title'))
    return mime, album_name


def create_period_record(body, user):
    with connect() as c:
        existing = period.find_by_client(user['id'], body.client_id)
        if existing:
            return period.serialize(existing, user['id'])
        cleaned = clean_body(c, 'period', body.body, user['id'])
    rid = uid()
    period.insert(rid, user['id'], cleaned, body.client_id)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        db.bump_shared(c)
        db.notice(c, 'activity', notice_title.build_title('period', cleaned), rid, user['id'])
    nudge_worker()
    return period.serialize(period.get(rid), user['id'])


def update_period_record(rid, body, row, user):
    if body.kind != 'period':
        raise HTTPException(422, '已发布内容不能改变可见范围，请另建记录')
    with connect() as c:
        old_body = db.body_decode(row)
        cleaned = clean_body(c, 'period', body.body, user['id'], old_body)
    period.update(rid, cleaned)
    _period_touch()
    return period.serialize(period.get(rid), user['id'])


def delete_period_record(rid, row, user):
    # period 在 SHARED_EDIT 里：谁都能删，恢复只有本人能做（回收站是按人分的）
    period.soft_delete(rid)
    _period_touch()
    return {'ok': True}


def restore_period_record(rid, row, user):
    if row['author'] != user['id']:
        raise HTTPException(404, '记录不存在')
    period.restore(rid)
    _period_touch()
    return {'ok': True}


@app.post('/api/records')
def create_record(body: RecordInput, user=Depends(current_user)):
    if body.kind == 'period':
        return create_period_record(body, user)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        author_id = user['id']
        if body.client_id:
            existing = c.execute('SELECT * FROM records WHERE author=? AND client_id=?', (author_id, body.client_id)).fetchone()
            if existing:
                return serialize(c, existing, user['id'])
        cleaned = clean_body(c, body.kind, body.body, user['id'])
        rid = uid()
        timestamp = now()
        c.execute('INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)',
                  (rid, body.kind, author_id, db.body_encode(body.kind, rid, cleaned), timestamp, timestamp,
                   timestamp if body.kind not in db.PRIVATE else None, body.client_id))
        if body.kind not in db.PRIVATE and not (body.kind == 'ledger' and cleaned.get('scope') == 'personal'):
            event = 'chat' if body.kind == 'chat' else ('note' if body.kind == 'note' else 'activity')
            if body.kind == 'chat':
                # 红线：聊天不解密，标题恒不带内容
                title = ('TA 邀请你一起看视频，快来' if cleaned.get('watch_invite')
                         else '收到一条新消息')
            else:
                n_mime, n_album = _notice_meta(c, cleaned)
                title = notice_title.build_title(body.kind, cleaned,
                                                 first_media_mime=n_mime, album_name=n_album)
            db.notice(c, event, title, rid, user['id'])
            # 新通知已入队：立即唤醒后台投递循环，推送不再等下一个轮询周期
            nudge_worker()
        res = serialize(c, c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone(), user['id'])
    # 使用在线音乐（加入歌单 / 聊天发歌 / 动态配乐）后自动下载到音乐库并回填 mid
    if body.kind in {'music', 'chat', 'post'} and isinstance(cleaned.get('song'), dict):
        music_online.schedule_auto_download(
            owner_id=user['id'],
            target_record_id=rid,
            record_kind=body.kind,
            song=cleaned['song'],
        )
    return res


class AutoLedgerInput(BaseModel):
    amount: float = Field(ge=0, le=100000000)
    category: str = Field(default='', max_length=32)
    date: str = Field(default='', max_length=16)
    content: str = Field(default='', max_length=20000)
    order_no: str = Field(default='', max_length=100)
    merchant: str = Field(default='', max_length=120)
    item_name: str = Field(default='', max_length=200)
    source_app: str = Field(default='', max_length=64)
    pay_mode: str = Field(default='normal', max_length=32)
    daifu_role: str = Field(default='', max_length=32)
    scope: str = Field(default='personal', max_length=16)
    occurred_at: float | None = None
    client_id: str | None = Field(default=None, max_length=100)


class AutoLedgerParseInput(BaseModel):
    text: str = Field(min_length=1, max_length=20000)
    source_app: str = Field(default='', max_length=64)


@app.post('/api/ledger/parse')
def parse_auto_ledger(body: AutoLedgerParseInput, user=Depends(current_user)):
    """解析账单/屏幕文本/代付消息，返回结构化消费字段与建议分类。"""
    return auto_ledger.parse_bill_text(body.text, source_app=body.source_app)


@app.post('/api/ledger/auto')
def create_auto_ledger(body: AutoLedgerInput, user=Depends(current_user)):
    """自动记账入账端点：内置三层防重（订单号 / 指纹 / 短时间窗）与信息自动补全。"""
    today_str = dt.datetime.now(ZoneInfo('Asia/Shanghai')).date().isoformat()
    date_str = body.date.strip() or today_str
    try:
        dt.date.fromisoformat(date_str)
    except ValueError:
        raise HTTPException(422, '日期格式不正确')

    amount = round(float(body.amount), 2)
    norm_order = auto_ledger.normalize_order_no(body.order_no)
    pay_mode = (body.pay_mode or 'normal').strip().lower()
    if pay_mode not in auto_ledger.PAY_MODES:
        pay_mode = 'normal'
    daifu_role = (body.daifu_role or '').strip().lower()
    if daifu_role not in {'payer', 'requester'}:
        daifu_role = ''
    scope = 'personal' if (body.scope or '').strip().lower() == 'personal' else 'shared'
    merchant = (body.merchant or '').strip()[:120]
    item_name = (body.item_name or '').strip()[:200]
    category = (body.category or '').strip()
    if category not in auto_ledger.LEDGER_CATEGORIES:
        category = auto_ledger.infer_category(f'{merchant} {item_name} {body.content}', pay_mode=pay_mode)
    content = auto_ledger.build_ledger_content(
        merchant=merchant,
        item_name=item_name,
        pay_mode=pay_mode,
        daifu_role=daifu_role,
        order_no=norm_order,
        fallback_content=body.content,
    )
    dedup_key = auto_ledger.make_dedup_key(
        date_str=date_str,
        amount=amount,
        order_no=norm_order,
        merchant=merchant,
        item_name=item_name,
        pay_mode=pay_mode,
    )

    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        author_id = user['id']
        if body.client_id:
            existing = c.execute('SELECT * FROM records WHERE author=? AND client_id=?', (author_id, body.client_id)).fetchone()
            if existing:
                return {'duplicate': True, 'reason': 'client_id', 'enriched': False,
                        'record': serialize(c, existing, user['id'])}
        dup_row, reason = auto_ledger.find_duplicate_ledger(
            c,
            amount=amount,
            date_str=date_str,
            order_no=norm_order,
            dedup_key=dedup_key,
            merchant=merchant,
            item_name=item_name,
            pay_mode=pay_mode,
            occurred_at=body.occurred_at,
            author_id=author_id,
            scope=scope,
        )
        if dup_row is not None:
            enriched = auto_ledger.enrich_existing_ledger(
                c,
                dup_row,
                order_no=norm_order,
                merchant=merchant,
                item_name=item_name,
                pay_mode=pay_mode,
                daifu_role=daifu_role,
                dedup_key=dedup_key,
            )
            refreshed = c.execute('SELECT * FROM records WHERE id=?', (dup_row['id'],)).fetchone()
            return {'duplicate': True, 'reason': reason, 'enriched': enriched,
                    'record': serialize(c, refreshed, user['id'])}

        raw_body = {
            'amount': amount,
            'category': category,
            'date': date_str,
            'content': content,
            'order_no': norm_order,
            'merchant': merchant,
            'item_name': item_name,
            'source_app': (body.source_app or '').strip().lower()[:64],
            'pay_mode': pay_mode,
            'daifu_role': daifu_role,
            'auto_captured': True,
            'dedup_key': dedup_key,
            'scope': scope,
        }
        cleaned = clean_body(c, 'ledger', raw_body, author_id)
        rid = uid()
        timestamp = now()
        c.execute('INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)',
                  (rid, 'ledger', author_id, db.body_encode('ledger', rid, cleaned),
                   timestamp, timestamp, timestamp, body.client_id))
        if scope == 'shared':
            title = notice_title.build_title('ledger', cleaned)
            db.notice(c, 'activity', title, rid, author_id)
            nudge_worker()
        created_row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
        return {'duplicate': False, 'reason': '', 'enriched': False,
                'record': serialize(c, created_row, user['id'])}


@app.post('/api/personal-wishes')
def create_personal_wish(body: PersonalWishInput, user=Depends(current_user)):
    title, content = body.title.strip(), body.content.strip()
    if not title or not content or not body.password.strip():
        raise HTTPException(422, '请填写心愿名称、具体内容和独立密码')
    with connect() as c:
        if body.client_id:
            existing = c.execute('SELECT * FROM records WHERE author=? AND client_id=?',
                                 (user['id'], body.client_id)).fetchone()
            if existing:
                if existing['kind'] != 'personal_wish':
                    raise HTTPException(409, '请求标识已被其他记录使用，请重新提交')
                return serialize(c, existing, user['id'])
        # Each wish in the shared space must have its own password, including the partner's wishes.
        for row in c.execute("SELECT body FROM records WHERE kind='personal_wish'").fetchall():
            existing = json.loads(row['body']).get('password_hash')
            if existing and password_ok(body.password, existing):
                raise HTTPException(422, '这个密码已经用于另一条个人心愿，请为每条心愿设置不同密码')
        encoded_password = password_hash(body.password, 6)
        rid, timestamp = uid(), now()
        # sealed：凭密码解密（对方凭密码首次解锁用）；owner_sealed：服务端主密钥封存的副本，作者回看不必再输密码
        stored = {'title': title, 'sealed': personal_wish_encrypt(body.password, content),
                  'owner_sealed': seal_for_owner(content), 'password_hash': encoded_password}
        c.execute('INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)',
                  (rid, 'personal_wish', user['id'], dumps(stored), timestamp, timestamp, timestamp, body.client_id))
        db.notice(c, 'activity', '对方许下了一份个人心愿', rid, user['id'])
        return serialize(c, c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone(), user['id'])


@app.post('/api/personal-wishes/{rid}/unlock')
def unlock_personal_wish(rid: str, body: PersonalWishUnlockInput, request: Request, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        if row['kind'] != 'personal_wish':
            raise HTTPException(404, '心愿不存在')
        stored = json.loads(row['body'])
        author = row['author'] == user['id']
        readers = stored.get('readers_sealed') or {}
        # 作者本人、以及已经解锁过的一方，都不必再输密码
        if author and stored.get('owner_sealed'):
            return {'content': open_sealed(stored['owner_sealed'])}
        if user['id'] in readers:
            return {'content': open_sealed(readers[user['id']])}
        # 只有密码错误才计入限流；正确密码不该被拦截。key 带上用户，避免两人共用出口 IP 时挤占同一配额
        if not password_ok(body.password, stored.get('password_hash', '')):
            rate_limit(request, 'personal-wish-unlock:%s:%s' % (rid, user['id']))
            raise HTTPException(403, '密码不正确，请向心愿本人确认')
        content = personal_wish_decrypt(body.password, stored.get('sealed', {}))
        # 解锁一次后永久可见：为这一方留一份主密钥封存的副本（旧心愿由作者凭密码补一份，之后同样免密）
        if author:
            stored['owner_sealed'] = seal_for_owner(content)
        else:
            readers[user['id']] = seal_for_owner(content)
            stored['readers_sealed'] = readers
            unlocked_by = stored.get('unlocked_by') or []
            if user['id'] not in unlocked_by:
                unlocked_by.append(user['id'])
            stored['unlocked_by'] = unlocked_by
        c.execute('UPDATE records SET body=? WHERE id=?', (dumps(stored), rid))
        return {'content': content}


def get_record(c, rid, user, editable=False, include_deleted=False):
    row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
    if not row or (not include_deleted and not db.visible_record(c, row, user['id'])):
        raise HTTPException(404, '记录不存在')
    if include_deleted and row['author'] != user['id']:
        raise HTTPException(404, '记录不存在')
    if editable and row['author'] != user['id'] and row['kind'] not in db.SHARED_EDIT:
        raise HTTPException(403, '只有作者可以修改这条记录')
    return row


@app.get('/api/records/{rid}')
def record_detail(rid: str, user=Depends(current_user)):
    with connect() as c:
        if c.execute('SELECT 1 FROM records WHERE id=?', (rid,)).fetchone():
            return serialize(c, get_record(c, rid, user), user['id'])
    prow = period.get(rid)
    if not prow:
        raise HTTPException(404, '记录不存在')
    return period.serialize(prow, user['id'])


def _merge_edit(base, proposed, current):
    """在写锁下做三方合并。列表和嵌套对象整体比较，删除与置空分别处理。"""
    if base is None or base == current:
        return proposed
    merged = current.copy()
    missing = object()
    for key in base.keys() | proposed.keys():
        previous = base.get(key, missing)
        value = proposed.get(key, missing)
        if previous == value:
            continue
        latest = current.get(key, missing)
        if latest != previous and latest != value:
            raise HTTPException(409, '对方也修改了同一项，请保留你的修改，刷新后核对再保存')
        if value is missing:
            merged.pop(key, None)
        else:
            merged[key] = value
    return merged


@app.put('/api/records/{rid}')
def update_record(rid: str, body: RecordInput, user=Depends(current_user)):
    prow = period.get(rid)
    if prow:
        return update_period_record(rid, body, prow, user)
    with connect() as c:
        # 先读后写（读记录 → 读其他记录判断附件引用 → 写）：不先拿写锁，
        # 锁升级时会直接 SQLITE_BUSY 而不是等待
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user, True)
        if body.kind != row['kind'] and not (row['kind'] == 'draft' and body.kind in {'post', 'diary', 'surprise'}):
            raise HTTPException(422, '已发布内容不能改变可见范围，请另建记录')
        old_body = db.body_decode(row)
        proposed = body.body
        if body.kind == row['kind'] and body.kind != 'trip':
            proposed = _merge_edit(body.base_body, proposed, old_body)
        cleaned = clean_body(c, body.kind, proposed, user['id'], old_body)
        if body.kind == 'period' and row['author'] != user['id']:
            # 另一半可以帮忙改内容（她说难受的时候你替她补一条症状），
            # 但「共享给 TA」是隐私开关，只能由记录本人改。
            cleaned['shared'] = old_body.get('shared', True)
        if body.kind == 'album' and row['author'] != user['id']:
            if old_body.get('lock_mode') in {'shared', 'personal'} and cleaned.get('lock_mode') != old_body.get('lock_mode'):
                raise HTTPException(403, '只有相册创建者可以修改加密保护模式')
        publish = now() if row['kind'] == 'draft' and body.kind == 'post' else row['published']
        c.execute('UPDATE records SET kind=?,body=?,updated=?,published=? WHERE id=?',
                  (body.kind, db.body_encode(body.kind, rid, cleaned), now(), publish, rid))
        # 编辑后失去引用的附件回到"未使用"状态，交由孤儿清理及时回收
        for mid in old_body.get('media', []):
            if mid in cleaned.get('media', []):
                continue
            still_used = any(mid in db.body_decode(other).get('media', [])
                             for other in c.execute('SELECT id,kind,body FROM records WHERE id<>?', (rid,)))
            if not still_used:
                c.execute('UPDATE media SET attached=0 WHERE id=?', (mid,))
        if row['kind'] == 'draft' and body.kind == 'post':
            # 草稿发布：与新建动态同口径（2.8.1 明文标题）
            pub_mime, pub_album = _notice_meta(c, cleaned)
            db.notice(c, 'activity',
                      notice_title.build_title('post', cleaned,
                                                first_media_mime=pub_mime, album_name=pub_album),
                      rid, user['id'])
        res = serialize(c, c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone(), user['id'])
    # 使用在线音乐（加入歌单 / 聊天发歌 / 动态配乐）后自动下载到音乐库并回填 mid
    if body.kind in {'music', 'chat', 'post'} and isinstance(cleaned.get('song'), dict):
        music_online.schedule_auto_download(
            owner_id=user['id'],
            target_record_id=rid,
            record_kind=body.kind,
            song=cleaned['song'],
        )
    return res


@app.delete('/api/records/{rid}')
def delete_record(rid: str, user=Depends(current_user)):
    prow = period.get(rid)
    if prow:
        return delete_period_record(rid, prow, user)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')  # 先读后写，见 update_record 注释
        row = get_record(c, rid, user, True)
        if row['kind'] == 'music' and row['author'] != user['id']:
            raise HTTPException(403, '只有添加者可以删除歌曲')
        c.execute('UPDATE records SET deleted=?,updated=? WHERE id=?', (now(), now(), rid))
        if row['kind'] == 'album':
            album_body = db.body_decode(row)
            is_personal_album = album_body.get('lock_mode') == 'personal'
            del_ts = now()
            for item in c.execute("SELECT id,kind,body FROM records WHERE deleted IS NULL AND kind NOT IN ('diary','draft','surprise')").fetchall():
                data = db.body_decode(item)
                if data.get('album') == rid:
                    if is_personal_album:
                        # 删除个人私密相册时一并软删旗下动态进作者回收站，避免清除 album 字段后意外向伴侣公开
                        c.execute('UPDATE records SET deleted=?,updated=? WHERE id=?', (del_ts, del_ts, item['id']))
                    else:
                        data['album'] = ''
                        c.execute('UPDATE records SET body=? WHERE id=?',
                                  (db.body_encode(item['kind'], item['id'], data), item['id']))
    return {'ok': True}


@app.post('/api/records/{rid}/restore')
def restore_record(rid: str, user=Depends(current_user)):
    prow = period.get(rid, include_deleted=True)
    if prow:
        return restore_period_record(rid, prow, user)
    with connect() as c:
        get_record(c, rid, user, include_deleted=True)
        c.execute('UPDATE records SET deleted=NULL,updated=? WHERE id=?', (now(), rid))
    return {'ok': True}


def _other_refs_excluding(c, rid, mid):
    """除记录 rid 外，mid 是否还被别人引用（精确判定，含 song.mid 与各设置）。"""
    ph = ','.join('?' * len(db.PRIVATE))
    for row in c.execute(f'SELECT id,body FROM records WHERE kind NOT IN ({ph}) AND id!=?', (*db.PRIVATE, rid)):
        parsed = json.loads(row['body'])
        if mid in parsed.get('media', []):
            return True
        song = parsed.get('song')
        if isinstance(song, dict) and song.get('mid') == mid:
            return True
    for row in c.execute(f'SELECT id,kind,body FROM records WHERE kind IN ({ph}) AND id!=?', (*db.PRIVATE, rid)):
        body = db.body_decode(row)
        if mid in body.get('media', []):
            return True
        song = body.get('song')
        if isinstance(song, dict) and song.get('mid') == mid:
            return True
    space = db.setting(c, 'space', {})
    if mid in ([space.get('cover'), space.get('chat_bg_media')] + db.chat_bg_media_ids(space)
               + list(db.pose_ai_media_ids(c))):
        return True
    if c.execute('SELECT 1 FROM users WHERE avatar=?', (mid,)).fetchone():
        return True
    if c.execute('SELECT 1 FROM import_messages WHERE media_id=?', (mid,)).fetchone():
        return True
    return False


@app.post('/api/records/{rid}/purge')
def purge_record(rid: str, user=Depends(current_user)):
    """手动彻底删除（2.4.11）：仅作者本人、仅已在回收站（两步制，活记录 4xx）。

    · 主库裸 DELETE 让 SQLite 按 FK 级联 likes/comments/answers/checks——与旧
      cleanup 30 天自动 purge 的级联语义完全一致（不碰 notices / media）；
    · 独占媒体（除待删记录外无任何引用）同步删行 + 删文件（原图/preview/poster），
      共享媒体一律保留；
    · period 按作者 + deleted 校验硬删单条（无子表、无媒体引用）。
    """
    prow = period.get(rid, include_deleted=True)
    if prow:
        if prow['author'] != user['id'] or not prow['deleted']:
            raise HTTPException(404, '记录不存在')
        if not period.purge_one(rid, user['id']):
            raise HTTPException(404, '记录不存在')
        return {'ok': True}
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
        if not row or row['author'] != user['id'] or not row['deleted']:
            raise HTTPException(404, '记录不存在')
        own = set(db.media_ids(db.body_decode(row)))
        for mid in own:
            if not _other_refs_excluding(c, rid, mid):
                db.purge_media_files(c, mid)
        c.execute('DELETE FROM records WHERE id=?', (rid,))  # FK 级联四张关联表
    return {'ok': True}


@app.post('/api/records/{rid}/recall')
def recall_record(rid: str, user=Depends(current_user)):
    """撤回聊天消息：仅作者本人、2 分钟内；内容与附件清空，保留一条系统提示供双方渲染。"""
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')  # 先读后写，见 update_record 注释
        row = get_record(c, rid, user, True)
        if row['kind'] != 'chat':
            raise HTTPException(400, '只有悄悄话可以撤回')
        if now() - row['created'] > 120:
            raise HTTPException(400, '超过两分钟的消息不能撤回啦')
        data = db.body_decode(row)
        if data.get('recalled'):
            return {'ok': True}
        old_media = data.pop('media', [])
        data['recalled'] = True
        data['content'] = ''
        c.execute('UPDATE records SET body=?,updated=? WHERE id=?', (db.body_encode(row['kind'], rid, data), now(), rid))
        # 被撤回消息的附件回到"未使用"状态，交由孤儿清理回收
        # （media id 为 32 位十六进制，直接全文匹配即可命中数组任意位置；
        #   旧模式只匹配首位元素，非首位引用会被误判为无引用）
        for mid in old_media:
            still_used = c.execute("SELECT 1 FROM records WHERE body LIKE ? LIMIT 1", (f'%{mid}%',)).fetchone()
            if not still_used:
                c.execute('UPDATE media SET attached=0 WHERE id=?', (mid,))
    return {'ok': True}


@app.post('/api/records/{rid}/pin')
def pin_record(rid: str, user=Depends(current_user)):
    """置顶 / 取消置顶一条聊天消息。

    单独开一个端点而不是走整体 PUT：PUT 会经过 clean_body 的白名单，
    `recalled` 这类只由服务端写入的字段会被洗掉——等于顺手把撤回的消息又翻出来了。
    置顶不区分作者：两个人谁都能置顶哪条，这是"我们俩都该看到"的事。
    """
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user, True)
        if row['kind'] != 'chat':
            raise HTTPException(400, '只有聊天消息可以置顶')
        data = db.body_decode(row)
        pinned = not data.get('pinned')
        data['pinned'] = pinned
        c.execute('UPDATE records SET body=?,updated=? WHERE id=?',
                  (db.body_encode(row['kind'], rid, data), now(), rid))
    return {'ok': True, 'pinned': pinned}


@app.post('/api/typing')
async def set_typing(request: Request, user=Depends(current_user)):
    """「正在输入」心跳上报（2.4.10 第 08 项）。

    内存态：typing=true 刷新 TTL（5s 自动过期即停）；typing=false 显式停
    （发送消息/退出聊天页时调用）。🔴 不落库、不写 records、不产生通知；
    客户端 ≥3s 节流，服务端写入幂等不再加严格限流。
    """
    try:
        body = await request.json()
    except Exception:
        body = {}
    with _typing_lock:
        if body.get('typing') is False:
            _typing.pop(user['id'], None)
        else:
            _typing[user['id']] = time.time() + _TYPING_TTL
    db.wake_sse()
    return {'ok': True}


@app.post('/api/records/{rid}/like')
def like(rid: str, user=Depends(current_user)):
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        row = get_record(c, rid, user)
        if c.execute('SELECT 1 FROM likes WHERE record_id=? AND user_id=?', (rid, user['id'])).fetchone():
            c.execute('DELETE FROM likes WHERE record_id=? AND user_id=?', (rid, user['id']))
        else:
            c.execute('INSERT INTO likes VALUES (?,?)', (rid, user['id']))
            # 2.4.10 第 09 项（主人批准一行特化）：聊天点赞不发通知——
            # 对方就在聊天页（爱心回应即时可见），「喜欢了你的记录」这类
            # 文案对聊天场景违和；其余 kind 照旧。
            if row['kind'] not in db.PRIVATE and row['kind'] != 'chat':
                # 同一条记录的点赞只提醒一次：反复点赞/取消不再刷屏（dedupe 全局唯一）
                db.notice(c, 'comment', '对方喜欢了你的记录', rid, user['id'], recipient=row['author'],
                          dedupe=f'like:{rid}')
        # 2.6.0 P10：likes/comments 表没有 revision 触发器——yearbook 聚合
        # 含赞/评计数（rev_cache 键控缓存），写路径必须显式推进 content_revision
        # 失效缓存（机主口径「写路径显式失效」的同族落地）。
        db.bump_shared(c)
    return {'ok': True}


class TextInput(BaseModel):
    content: str = Field(min_length=1, max_length=5000)


@app.post('/api/records/{rid}/comments')
def comment(rid: str, body: TextInput, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        cid = uid()
        c.execute('INSERT INTO comments VALUES (?,?,?,?,?)', (cid, rid, user['id'], body.content, now()))
        # 2.6.0 P10：同上——comments 无触发器，显式失效聚合缓存
        db.bump_shared(c)
        if row['kind'] not in db.PRIVATE:
            # 2.8.1 明文：带评论摘录；只通知被评论的记录作者——
            # 自己评论自己的记录时 recipient 命中 actor，db.notice 自然跳过
            db.notice(c, 'comment',
                      notice_title.build_title('comment', None, comment_text=body.content),
                      rid, user['id'], recipient=row['author'])
    return {'id': cid}


@app.delete('/api/comments/{cid}')
def delete_comment(cid: str, user=Depends(current_user)):
    with connect() as c:
        if not c.execute('DELETE FROM comments WHERE id=? AND author=?', (cid, user['id'])).rowcount:
            raise HTTPException(404, '评论不存在或不是你发布的')
    return {'ok': True}


@app.post('/api/records/{rid}/answer')
def answer(rid: str, body: TextInput, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        if row['kind'] != 'question':
            raise HTTPException(422, '这不是问答')
        c.execute('INSERT INTO answers VALUES (?,?,?) ON CONFLICT(record_id,author) DO UPDATE SET content=excluded.content',
                  (rid, user['id'], body.content))
        # 2.8.1 补通知覆盖：问答回答此前完全静默。dedupe 按「记录+人+日」——
        # 首次回答必发；同日反复修改答案只提醒一次（避免边改边炸）
        day = dt.datetime.now(ZoneInfo(db.setting(c, 'space')['timezone'])).date().isoformat()
        db.notice(c, 'activity',
                  notice_title.build_title('answer', None, answer_text=body.content),
                  rid, user['id'], dedupe=f'answer:{rid}:{user["id"]}:{day}')
    return {'ok': True}


@app.post('/api/records/{rid}/check')
def check(rid: str, user=Depends(current_user)):
    with connect() as c:
        row = get_record(c, rid, user)
        if row['kind'] != 'habit':
            raise HTTPException(422, '这不是打卡目标')
        day = dt.datetime.now(ZoneInfo(db.setting(c, 'space')['timezone'])).date().isoformat()
        inserted = c.execute('INSERT OR IGNORE INTO checks VALUES (?,?,?)',
                             (rid, user['id'], day)).rowcount
        # 2.8.1 补通知覆盖：打卡此前完全静默。只在**真正插入**时发（重复打卡
        # 走 IGNORE，rowcount=0，不许轰炸）；dedupe 再按「记录+人+日」兜一层，
        # 并发重复请求也只会有一条通知
        if inserted:
            db.notice(c, 'activity',
                      notice_title.build_title('check', db.body_decode(row)),
                      rid, user['id'], dedupe=f'check:{rid}:{user["id"]}:{day}')
    return {'ok': True}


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




# ── 2.8.0 定位守护（docs/location-guard-plan.md 拍板定案）────────────────


def _bump_peer(c):
    """推进 peer 状态版本（SSE 第 7 段 peer 事件；不 bump content_revision）。"""
    c.execute("UPDATE app_state SET value=value+1 WHERE key='peer_revision'")


@app.get('/api/peer/places')
def my_map_places(response: Response, user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    with connect() as c:
        return peer_places.snapshot(c, user['id'])


@app.put('/api/peer/places')
def edit_map_place(response: Response, body: dict = Body(default=...), user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        state = peer_places.change(c, user['id'], body, now())
        _bump_peer(c)
        return state


@app.get('/api/peer/home')
def peer_home_get(user=Depends(current_user)):
    with connect() as c:
        return {'enabled': peer_home.load(c, user['id']) is not None}


@app.put('/api/peer/home')
def peer_home_put(body: dict = Body(default=...), user=Depends(current_user)):
    enabled = body.get('enabled')
    if not isinstance(enabled, bool):
        raise HTTPException(422, '请确认到家提醒设置')
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        if enabled:
            if not peer_home.allowed(c, user['id']):
                raise HTTPException(422, '请先开启精确定位和事件共享')
            if not peer_home.set_here(c, user['id'], now()):
                raise HTTPException(422, '请在家中静止，等待获取准确定位后重试')
        else:
            peer_places.change(c, user['id'], {'kind': 'home', 'delete': True}, now())
    return {'enabled': enabled}


@app.post('/api/peer/location')
def peer_location(request: Request, body: dict = Body(default=...),
                  user=Depends(current_user)):
    """批量上报轨迹点 + 可选最新状态（App 自适应采样攒批：≤50 条/批）。

    points: [{id, ts, lat, lng, acc?, speed?, backfill?}]（client_id 幂等）
    latest: {lat, lng, acc, speed, battery, charging, net, wifi} 可选
    上报者自身定位共享开关关闭 → 422 拒（App 侧停采后不应再发，后端兜底）。
    成功 bump peer_revision（对方地图标记刷新），不 bump content_revision。
    """
    points = body.get('points') or []
    if not isinstance(points, list) or len(points) > peer.LOCATION_BATCH_MAX:
        raise HTTPException(422, f'轨迹点一次最多 {peer.LOCATION_BATCH_MAX} 条')
    samples = []
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        policy = peer.load_policy(c, user['id'])
        halt = peer.halt_state(policy)
        if halt['halted']:
            raise HTTPException(
                422, '报备已关闭' if halt['reason'] == 'off' else '报备已暂停')
        if policy.get('location_level') == 'off':
            raise HTTPException(422, '定位共享已关闭，请先在守护设置中开启')
        # street 档：落库前**网格化**（服务端兜底版，端侧已先圆整一次）——
        # 「仅街区」就不该在库里留下原始坐标，哪怕是防意外的第二道。
        street = policy.get('location_level') == 'street'
        accepted = 0
        for pt in points:
            if not isinstance(pt, dict):
                continue
            pid = str(pt.get('id') or '')
            if not pid or not isinstance(pt.get('lat'), (int, float)) \
                    or not isinstance(pt.get('lng'), (int, float)):
                continue
            dup = c.execute('SELECT 1 FROM peer_location_points WHERE id=?',
                            (pid,)).fetchone()
            if dup:
                continue  # client_id 幂等：补传重发不落重复点
            plat, plng = float(pt['lat']), float(pt['lng'])
            if not (-90 <= plat <= 90 and -180 <= plng <= 180):
                continue
            try:
                ts = db.ts_to_sec(pt.get('ts'))
            except (TypeError, ValueError, OverflowError):
                continue
            if not math.isfinite(ts) or ts <= 0:
                continue
            if any(v is not None and (not isinstance(v, (int, float)) or not math.isfinite(v))
                   for v in (pt.get('acc'), pt.get('speed'))):
                continue
            if street:
                plat, plng = peer_agg.grid_round(plat), peer_agg.grid_round(plng)
            raw_pt_place = pt.get('place_name')
            pt_place = raw_pt_place.strip()[:80] if isinstance(raw_pt_place, str) else ''
            # 2.8.10 换源：源标识落 src 列（白名单，未知值一律按 native）。
            # 客户端按「实际生效的源」上报 provider；老版本不带 → native。
            pt_src = peer.point_src(pt)
            raw_trig = pt.get('trigger')
            pt_trigger = raw_trig.strip()[:16] if isinstance(raw_trig, str) else ''
            c.execute('INSERT INTO peer_location_points'
                      '(id,user,ts,lat,lng,acc,speed,backfill,place_name,src,trigger,created) '
                      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                      # 写侧归一：任何版本客户端发毫秒进来都按秒落库（ts>1e11 → /1000）
                      (pid, user['id'], ts, plat,
                       plng, pt.get('acc'), pt.get('speed'),
                       1 if pt.get('backfill') else 0, pt_place, pt_src, pt_trigger, now()))
            accepted += 1
            if not street:
                samples.append(dict(pt, ts=ts, lat=plat, lng=plng))
        if samples:
            peer_home.observe(c, user['id'], samples, now())
        latest = body.get('latest')
        received = now()
        stamp = latest.get('ts', received) if isinstance(latest, dict) else None
        try:
            stamp = min(db.ts_to_sec(stamp), received) if type(stamp) in (int, float) else 0
        except (ValueError, OverflowError):
            stamp = 0
        if (stamp > 0 and isinstance(latest, dict) and isinstance(latest.get('lat'), (int, float))
                and isinstance(latest.get('lng'), (int, float))
                and -90 <= latest['lat'] <= 90 and -180 <= latest['lng'] <= 180):
            llat, llng = float(latest['lat']), float(latest['lng'])
            if street:
                llat, llng = peer_agg.grid_round(llat), peer_agg.grid_round(llng)
            raw_place = latest.get('place_name')
            place_name = raw_place.strip()[:80] if isinstance(raw_place, str) else ''
            c.execute('INSERT INTO peer_location_latest'
                      '(user,lat,lng,acc,speed,battery,charging,net,wifi,place_name,updated) '
                      'VALUES (?,?,?,?,?,?,?,?,?,?,?) '
                      'ON CONFLICT(user) DO UPDATE SET lat=excluded.lat,'
                      'lng=excluded.lng,acc=excluded.acc,speed=excluded.speed,'
                      'battery=excluded.battery,charging=excluded.charging,'
                      'net=excluded.net,wifi=excluded.wifi,'
                      'place_name=excluded.place_name,updated=excluded.updated '
                      'WHERE excluded.updated >= peer_location_latest.updated',
                      (user['id'], llat, llng,
                       latest.get('acc'), latest.get('speed'),
                       latest.get('battery'), latest.get('charging'),
                       latest.get('net'), latest.get('wifi'), place_name, stamp))
        _bump_peer(c)
    return {'ok': True, 'accepted': accepted}


@app.post('/api/peer/events')
def peer_events(request: Request, body: dict = Body(default=...),
                user=Depends(current_user)):
    """批量报备事件（≤100/批，动态流恒全量）。

    events: [{id, type, ts, summary}]
    关键类型（DEFAULT_PUSH_TYPES，逐项开关二期接）写通知中心（非 chat 类，
    计入铃铛口径）并置 pushed=1；其余入流不推送。
    """
    events = body.get('events') or []
    if not isinstance(events, list) or len(events) > peer.EVENTS_BATCH_MAX:
        raise HTTPException(422, f'事件一次最多 {peer.EVENTS_BATCH_MAX} 条')
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        if not peer.load_settings(c, user['id'])['events']:
            raise HTTPException(422, '报备动态已关闭')
        accepted = 0
        for ev in events:
            eid = str(ev.get('id') or '')
            etype = str(ev.get('type') or '')
            if not eid or not etype or not isinstance(ev.get('ts'), (int, float)):
                continue
            if c.execute('SELECT 1 FROM peer_events WHERE id=?', (eid,)).fetchone():
                continue
            summary = str(ev.get('summary') or '')[:200]
            push = etype in peer.DEFAULT_PUSH_TYPES
            c.execute('INSERT INTO peer_events'
                      '(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,?,?)',
                      (eid, user['id'], etype, float(ev['ts']), summary,
                       1 if push else 0, now()))
            if push:
                db.notice(c, 'peer', summary, actor=user['id'])
            accepted += 1
        _bump_peer(c)
    return {'ok': True, 'accepted': accepted}


@app.post('/api/peer/sos')
def peer_sos(request: Request, user=Depends(current_user)):
    """紧急求助（二期紧急强提醒的后端承载）：pushed=2 强推送口径，
    写通知中心 + 事件流；对方端经 SSE peer 事件拉起全屏强提醒。"""
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        eid = uid()
        c.execute('INSERT INTO peer_events'
                  '(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,?,?)',
                  (eid, user['id'], 'sos', now(), '紧急求助', 2, now()))
        db.notice(c, 'peer', '对方发起了紧急求助！', actor=user['id'])
        _bump_peer(c)
    return {'ok': True, 'id': eid}


@app.get('/api/peer/status')
def peer_status(user=Depends(current_user)):
    """双方最新状态 + 四类共享开关 + 分档政策 + 对方关闭态明示。

    2.8.7 全量：对方**停用**（全局关闭/暂停中）→ `peer.halted` 明示，且
    快照里的敏感字段按对方 policy 裁剪后下发（网络/电量/正在使用）。
    """
    with connect() as c:
        mine = peer.load_settings(c, user['id'])
        pid = peer.peer_partner(c, user['id'])
        theirs = peer.load_settings(c, pid)
        my_policy = peer.load_policy(c, user['id'])
        peer_policy = peer.load_policy(c, pid)
        rows = c.execute('SELECT * FROM peer_location_latest WHERE user IN (?,?)',
                         (user['id'], pid)).fetchall()
        by_user = {r['user']: dict(r) for r in rows}
        # 读侧兜底：时间列按秒下发（ts>1e11 → /1000，见 db.ts_to_sec，不许删）
        for _row in by_user.values():
            for _k in ('updated', 'state_updated'):
                if _row.get(_k) is not None:
                    _row[_k] = db.ts_to_sec(_row[_k])
        peer_rev = c.execute(
            "SELECT value FROM app_state WHERE key='peer_revision'").fetchone()[0]
        current_app = peer_agg.current_app(c, pid, peer_policy)
        mine_current_app = peer_agg.current_app(c, user['id'], my_policy)
    mine_row = by_user.get(user['id'])
    peer_row = by_user.get(pid)
    halt = peer.halt_state(peer_policy)
    mine_halt = peer.halt_state(my_policy)
    if mine_halt['halted']:
        mine_current_app = None
    if halt['halted']:
        # 停用期间不返回任何历史敏感字段（只留关闭态所需的元信息）
        peer_row = None
        current_app = None
    else:
        if peer_row:
            peer_row = peer.trim_snapshot(peer_row, peer_policy)
    return {
        'revision': int(peer_rev),
        'mine': {'settings': mine, 'policy': my_policy,
                 'location': mine_row, 'enabled': mine['location'],
                 'current_app': mine_current_app,
                 'halted': mine_halt},
        'peer': {'settings': theirs, 'policy': peer_policy,
                 'location': peer_row,
                 'enabled': theirs['location'],
                 'closed_off': not theirs['location'],
                 'halted': halt,
                 'current_app': current_app,
                 # 对等口径：关闭态明示（不空白/不假故障）
                 },
    }


@app.get('/api/peer/track')
def peer_track(date: str = '', user=Depends(current_user)):
    """按日双方轨迹（轨迹页回放）。

    2.8.7 全量：按**各自属主**的 policy 裁剪——
    exact 给点列/距离/停留/分段；street 只给网格化停留点与街区级最新位置
    （**无点列**）；off 沿用既有 `closed_off`；停用给 `halted`。
    """
    with connect() as c:
        tz_default = peer_agg.space_tz(c)
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        mine_on = peer.load_settings(c, user['id'])['track']
        pid = peer.peer_partner(c, user['id'])
        theirs_on = peer.load_settings(c, pid)['track']
        my_policy = peer.load_policy(c, user['id'])
        peer_policy = peer.load_policy(c, pid)
        mine_halt = peer.halt_state(my_policy)
        peer_halt = peer.halt_state(peer_policy)
        mine_body = (peer_agg.empty_track()
                     if (not mine_on or mine_halt['halted'])
                     else peer_agg.track_for(c, user['id'], day, my_policy))
        peer_places.label_stays(c, user['id'], mine_body)
        peer_body = (peer_agg.empty_track()
                     if (not theirs_on or peer_halt['halted'])
                     else peer_agg.track_for(c, pid, day, peer_policy))
    return {
        'date': day,
        'mine': {'closed_off': not mine_on, 'halted': mine_halt, **mine_body},
        'peer': {'closed_off': not theirs_on, 'halted': peer_halt, **peer_body},
    }


@app.get('/api/peer/state-daily')
def peer_state_daily(date: str = '', user=Depends(current_user)):
    """按日双方设备状态汇总（2.8.7 自动报备）：亮屏时长 / 解锁次数。

    口径与 `/api/peer/events?date=` 完全一致：空间时区切日、对方 `events`
    关闭时 `closed_off` 明示（对等口径，不给空白/假 0）。

    纯只读：不写任何表；**不读不写 `usage` 开关**（本阶段围栏——状态汇总
    与「应用使用时长」是两件事，别混）。
    """
    with connect() as c:
        tz_default = ZoneInfo((db.setting(c, 'space') or {}).get(
            'timezone', 'Asia/Shanghai'))
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        mine_on = peer.load_settings(c, user['id'])['events']
        pid = peer.peer_partner(c, user['id'])
        theirs_on = peer.load_settings(c, pid)['events']
        peer_policy = peer.load_policy(c, pid)
        halt = peer.halt_state(peer_policy)
        # 一套账：亮屏/解锁与手机页同源（reconcile_usage_day），不读可能漂移的汇总列
        my_led = peer_agg.reconcile_usage_day(c, user['id'], day, peer.load_policy(c, user['id']))
        peer_led = peer_agg.reconcile_usage_day(c, pid, day, peer_policy)
    usage_off = peer_policy.get('usage_level') == 'off'
    peer_hidden = (not theirs_on) or usage_off or halt['halted']
    return {
        'date': day,
        'mine': {
            # 自己一侧恒可读（events 关的是「不往外发」，不是「自己都看不到」）
            'screen_sec': int(my_led['screen_sec']),
            'unlocks': int(my_led['unlocks']),
        },
        'peer': {
            'closed_off': peer_hidden,
            'halted': halt,
            'screen_sec': (int(peer_led['screen_sec']) if not peer_hidden else 0),
            'unlocks': (int(peer_led['unlocks']) if not peer_hidden else 0),
        },
    }


@app.get('/api/peer/usage-daily')
def peer_usage_daily(date: str = '', user=Depends(current_user)):
    """按日双方应用使用汇总（手机页数据源；按属主 policy 裁剪）。

    停止/关闭 → 各自 `halted` / `closed_off` 明示；screen_only 只给亮屏与
    解锁；top5 档只给排行不给会话流；network 档控 SSID；全部同源同数
    （亮屏/解锁复用 `peer_usage_daily`，不造第二套口径）。
    """
    with connect() as c:
        tz_default = peer_agg.space_tz(c)
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        pid = peer.peer_partner(c, user['id'])
        my_policy = peer.load_policy(c, user['id'])
        peer_policy = peer.load_policy(c, pid)
        mine_body, mine_off = peer_agg.usage_daily_for(c, user['id'], day, my_policy)
        peer_body, peer_off = peer_agg.usage_daily_for(c, pid, day, peer_policy)
        peer_current = peer_agg.current_app(c, pid, peer_policy)
        mine_current = peer_agg.current_app(c, user['id'], my_policy)
    mine_halt = peer.halt_state(my_policy)
    peer_halt = peer.halt_state(peer_policy)
    return {
        'date': day,
        'mine': {
            'closed_off': mine_off or mine_halt['halted'],
            'halted': mine_halt,
            'current_app': (None if (mine_off or mine_halt['halted'])
                            else mine_current),
            **(mine_body if not (mine_off or mine_halt['halted']) else {}),
        },
        'peer': {
            'closed_off': peer_off or peer_halt['halted'],
            'halted': peer_halt,
            'current_app': (None if (peer_off or peer_halt['halted'])
                            else peer_current),
            **(peer_body if not (peer_off or peer_halt['halted']) else {}),
        },
    }


@app.get('/api/peer/policy-audit')
def peer_policy_audit(limit: int = 100, user=Depends(current_user)):
    """双方策略变更流水（只读、不可删；倒序，上限 100 条）。"""
    cap = max(1, min(int(limit or 100), 200))
    with connect() as c:
        pid = peer.peer_partner(c, user['id'])
        rows = peer.list_policy_audit(c, cap)
    return {
        'items': [dict(r, mine=r['user'] == user['id']) for r in rows],
        'peer_id': pid,
    }



@app.get('/api/peer/events')
def peer_events_list(date: str = '', user=Depends(current_user)):
    """按日双方报备事件流（动态流页；按属主 policy 裁剪，停用/关闭明示）。"""
    with connect() as c:
        tz_default = ZoneInfo((db.setting(c, 'space') or {}).get(
            'timezone', 'Asia/Shanghai'))
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        mine_on = peer.load_settings(c, user['id'])['events']
        pid = peer.peer_partner(c, user['id'])
        theirs_on = peer.load_settings(c, pid)['events']
        peer_policy = peer.load_policy(c, pid)
        halt = peer.halt_state(peer_policy)
        tz = ZoneInfo((db.setting(c, 'space') or {}).get('timezone',
                                                        'Asia/Shanghai'))
        start = dt.datetime.strptime(day, '%Y-%m-%d').replace(tzinfo=tz).timestamp()
        end = start + 86400
        rows = []
        if mine_on:
            for r in c.execute(
                    'SELECT id,user,type,ts,summary,pushed,created,source,scene,'
                    'note,place_name,client_id,ack_by,ack_emoji,ack_at,payload '
                    'FROM peer_events '
                    'WHERE user=? AND ts>=? AND ts<? ORDER BY ts DESC',
                    (user['id'], start, end)):
                item = peer.serialize_peer_event(r)
                item['mine'] = True
                rows.append(item)
        peer_rows = []
        if theirs_on and not halt['halted']:
            for r in c.execute(
                    'SELECT id,user,type,ts,summary,pushed,created,source,scene,'
                    'note,place_name,client_id,ack_by,ack_emoji,ack_at,payload '
                    'FROM peer_events '
                    'WHERE user=? AND ts>=? AND ts<? ORDER BY ts DESC',
                    (pid, start, end)):
                item = peer.trim_event(peer.serialize_peer_event(r), peer_policy)
                if item is not None:
                    peer_rows.append(item)
    return {'date': day,
            'mine': rows,
            'peer': {'closed_off': (not theirs_on) or halt['halted'],
                     'halted': halt,
                     'events': peer_rows}}


@app.get('/api/peer/settings')
def peer_settings_get(user=Depends(current_user)):
    """四类共享开关 + 分档 policy（v2；老客户端只读前四个键，行为不变）。"""
    with connect() as c:
        return {**peer.load_settings(c, user['id']),
                'policy': peer.load_policy(c, user['id'])}


@app.put('/api/peer/settings')
def peer_settings_put(body: dict = Body(default=...), user=Depends(current_user)):
    """四类共享开关（location/track/events/usage）+ 分档 policy 各自独立。

    2.8.7：policy 为事实源、四开关是投影（映射表见 `peer.SWITCH_MAP_DOC`）；
    每次策略变更落一行审计（双方可读、不可删），并把变更写进对方动态流。
    """
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        saved, changes, _rev = peer.save_settings_with_audit(
            c, user['id'], body or {})
        if not peer_home.allowed(c, user['id']):
            peer_places.change(c, user['id'], {'kind': 'arrival', 'enabled': False}, now())
        _bump_peer(c)
    return {**saved, 'changes': [d for _, d in changes]}


@app.get('/api/peer/collector-state')
def peer_collector_state_get(user=Depends(current_user)):
    """查询本机采集期望态（未上报过的用户返回 expected=None，巡检休眠）。"""
    with connect() as c:
        st = peer.load_collector_expected(c, user['id'])
        return st if st is not None else {'expected': None, 'updated_at': None}


@app.put('/api/peer/collector-state')
def peer_collector_state_put(body: dict = Body(default=...), user=Depends(current_user)):
    """端侧上报采集期望态（expected + 可选 sample_interval_min=30|60），供 L2 断联巡检武装。"""
    if not isinstance(body, dict) or not isinstance(body.get('expected'), bool):
        raise HTTPException(422, 'expected 必须为布尔值')
    mode = body.get('sampling_mode')
    if mode is not None and mode not in ('point', 'continuous'):
        raise HTTPException(422, 'sampling_mode 必须为 point 或 continuous')
    interval_min = body.get('sample_interval_min')
    if interval_min is not None and interval_min not in (30, 60):
        raise HTTPException(422, 'sample_interval_min 仅支持 30 或 60')
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        return peer.save_collector_expected(
            c, user['id'], body['expected'], sample_interval_min=interval_min, sampling_mode=mode)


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


# 分片仅暂存在用户独立的临时文件内，最后仍走 upload 的格式、大小和 EXIF 校验。
_chunk_locks = [threading.Lock() for _ in range(32)]


def _chunk_paths(user, digest, total, mime, filename, gps_lat, gps_lng):
    key = hashlib.sha256(db.dumps([user['id'], digest, total, mime, filename,
                                    gps_lat, gps_lng]).encode()).hexdigest()
    partial = db.DATA / 'tmp' / ('resume-' + key + '.part')
    receipt = partial.with_suffix('.done')
    return key, partial, receipt


@app.post('/api/media/chunk/status')
def chunk_status(body: dict, user=Depends(current_user)):
    digest, total = body.get('digest'), body.get('total')
    mime, name = body.get('mime'), body.get('filename')
    if (not isinstance(digest, str) or not re.fullmatch('[a-f0-9]{64}', digest)
            or type(total) is not int or not 0 < total <= int(os.getenv('MAX_UPLOAD_MB', '250')) * 1024**2
            or not isinstance(mime, str) or mime not in MIME_EXT or not isinstance(name, str)):
        raise HTTPException(422, '续传参数错误')
    key, partial, receipt = _chunk_paths(user, digest, total, mime, name,
                                         body.get('gps_lat'), body.get('gps_lng'))
    with _chunk_locks[int(key[:2], 16) % len(_chunk_locks)]:
        try:
            mid = receipt.read_text(encoding='ascii')
        except FileNotFoundError:
            mid = None
        if mid:
            with connect() as c:
                row = c.execute('SELECT * FROM media WHERE id=? AND owner=? AND attached=0',
                                (mid, user['id'])).fetchone()
            if row and db.original_path(row).is_file():
                return {'offset': total, 'id': mid}
        try:
            pos = partial.stat().st_size
        except FileNotFoundError:
            pos = 0
        # 完整分片尚无回执时仍须由上传接口做最终校验。
        return {'offset': pos if pos < total else 0}


def _partial_usage(clean=False):
    count = size = reclaimable = removed = 0
    for path in (db.DATA / 'tmp').glob('resume-*.part'):
        match = re.fullmatch(r'resume-([0-9a-f]{64})[.]part', path.name)
        if not match:
            continue
        with _chunk_locks[int(match[1][:2], 16) % len(_chunk_locks)]:
            try:
                if path.is_symlink() or not path.is_file():
                    continue
                st = path.stat()
                if now() - st.st_mtime > 3600:
                    if clean:
                        path.unlink()
                        removed += st.st_size
                        continue
                    reclaimable += st.st_size
                size += st.st_size
                count += 1
            except FileNotFoundError:
                continue
    return {'count': count, 'bytes': size, 'reclaimable': reclaimable, 'removed': removed}


@app.post('/api/storage/clear-partials')
def clear_partials(user=Depends(current_user)):
    if not user['admin']:
        raise HTTPException(403, '需要管理员账号')
    return _partial_usage(clean=True)


@app.post('/api/media/chunk')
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
    with _chunk_locks[int(key[:2], 16) % len(_chunk_locks)]:
        if receipt.is_file():
            mid = receipt.read_text(encoding='ascii')
            with connect() as c:
                row = c.execute("SELECT * FROM media WHERE id=? AND owner=? AND attached=0",
                                (mid, user['id'])).fetchone()
            if row and db.original_path(row).is_file():
                return {'offset': total, 'id': mid}
            receipt.unlink(missing_ok=True)
        pos = partial.stat().st_size if partial.exists() else 0
        if pos != offset and pos != total:
            return {'offset': pos}
        if not pos:
            rate_limit(request, 'upload-start', 30, 300)
        if pos < total:
            with partial.open('ab') as out:
                out.write(buf)
                pos = out.tell()
        if pos < total:
            return {'offset': pos}
        with partial.open('rb') as stream:
            actual = hashlib.sha256()
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                actual.update(block)
            if actual.hexdigest() != digest:
                stream.close()
                partial.unlink(missing_ok=True)
                raise HTTPException(422, '文件已变更，请重新上传')
            stream.seek(0)
            complete = UploadFile(stream, filename=file.filename, headers=Headers({'content-type': mime}))
            result = upload(request, complete, gps_lat, gps_lng, user)
        receipt.write_text(result['id'], encoding='ascii')
        partial.unlink(missing_ok=True)
        return {**result, 'offset': total}


@app.post('/api/media')
def upload(
    request: Request,
    file: UploadFile = File(...),
    gps_lat: str | None = Form(default=None),
    gps_lng: str | None = Form(default=None),
    user=Depends(current_user),
):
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
    except Exception as e:
        path.unlink(missing_ok=True)
        if isinstance(e, HTTPException):
            raise
        raise HTTPException(422, '文件无法读取，请重新选择')
    return {'id': mid, 'mime': mime, 'name': file.filename, 'status': 'pending'}


@app.get('/media/{mid}')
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


def _album_lock_sets(c, user_id: str = '') -> tuple[set[str], set[str]]:
    """返回 (所有加密相册 id 集合, 对当前用户不可见的伴侣个人私密相册 id 集合)。"""
    locked_albums: set[str] = set()
    other_personal: set[str] = set()
    for arow in c.execute("SELECT id,author,body FROM records WHERE kind='album' AND deleted IS NULL"):
        try:
            abody = json.loads(arow['body']) if isinstance(arow['body'], str) else {}
        except Exception:
            abody = {}
        mode = abody.get('lock_mode')
        if mode in {'shared', 'personal'}:
            locked_albums.add(arow['id'])
            if mode == 'personal' and user_id and arow['author'] != user_id:
                other_personal.add(arow['id'])
    return locked_albums, other_personal


def _photo_candidates(c, album: str = '', include_gps: bool = False, user_id: str = '') -> list[dict]:
    """相册候选集：记录引用 → 媒体行，同 mid 只留首次出现（归属口径不变）。

    加密相册规则：
    · 未指定 album（全部照片 / 按时间 / 照片地图）时，彻底隐藏所有加密相册（shared / personal）内的照片；
    · 指定 album 时，若为伴侣的个人私密相册直接返回空列表。
    """
    locked_albums, other_personal = _album_lock_sets(c, user_id)
    if album and album in other_personal:
        return []
    refs = []  # [(mid, record_id, date, caption)]，按记录时间倒序，同一媒体只留首次出现
    seen = set()
    for row in c.execute("SELECT id,body FROM records WHERE kind='post' AND deleted IS NULL ORDER BY created DESC"):
        body = json.loads(row['body'])
        post_album = body.get('album') or ''
        if album:
            if post_album != album:
                continue
        elif post_album and post_album in locked_albums:
            continue
        for mid in body.get('media', []):
            if mid in seen:
                continue
            seen.add(mid)
            refs.append((mid, row['id'], body.get('date', ''), body.get('content', '')))
    if not refs:
        return []
    media_map = {}
    ids = [ref[0] for ref in refs]
    for start in range(0, len(ids), 500):  # SQLite 变量上限 999，分块
        chunk = ids[start:start + 500]
        placeholders = ','.join('?' for _ in chunk)
        for m in c.execute(
                f"SELECT id,name,mime,owner,status,preview,created,taken_at,gps_lat,gps_lng "
                f"FROM media WHERE id IN ({placeholders}) AND mime LIKE 'image/%'", chunk):
            media_map[m['id']] = dict(m)
    out = []
    for mid, record_id, date, caption in refs:
        media = media_map.get(mid)
        if not media:
            continue
        item = {
            **{k: media[k] for k in ('id', 'name', 'mime', 'owner', 'status', 'preview')},
            'record_id': record_id,
            'date': date,
            'caption': caption,
            'created': float(media['created'] or 0.0),
            'taken_at': media['taken_at'],
            'has_gps': media['gps_lat'] is not None and media['gps_lng'] is not None,
        }
        if include_gps:  # 仅 map 聚合用；带下划线=私有键，photos 出口不带
            item['_gps_lat'] = media['gps_lat']
            item['_gps_lng'] = media['gps_lng']
        out.append(item)
    return out


def _photo_sort_key(item: dict, sort: str):
    """全序键（规格 §2.1，逐字实现；降序即返回负值后的元组）。"""
    if sort == 'taken':
        has_taken = 1 if item['taken_at'] is not None else 0
        taken = item['taken_at'] if item['taken_at'] is not None else -1.0
        return (-has_taken, -taken, -item['created'], item['id'])
    return (-item['created'], item['id'])


def _encode_cursor(sort: str, item: dict) -> str:
    payload = {
        's': sort,
        'ht': 1 if item['taken_at'] is not None else 0,
        't': item['taken_at'],
        'c': item['created'],
        'id': item['id'],
    }
    raw = json.dumps(payload, separators=(',', ':')).encode()
    return base64.urlsafe_b64encode(raw).decode().rstrip('=')


def _decode_cursor(cursor: str) -> dict | None:
    try:
        pad = '=' * (-len(cursor) % 4)
        return json.loads(base64.urlsafe_b64decode(cursor + pad).decode())
    except Exception:
        return None


def _after_cursor(item: dict, sort: str, cur: dict) -> bool:
    """item 是否严格排在游标之后（即下一页该取的那一侧）。规格 §2.1 三段判定。"""
    cur_id = str(cur.get('id') or '')
    cur_c = float(cur.get('c') or 0.0)
    if sort != 'taken':
        return (-item['created'], item['id']) > (-cur_c, cur_id)
    item_ht = 1 if item['taken_at'] is not None else 0
    cur_ht = int(cur.get('ht') or 0)
    if cur_ht == 1:
        cur_t = float(cur.get('t') if cur.get('t') is not None else -1.0)
        if item_ht == 1:
            item_t = float(item['taken_at'])
            return (-item_t, -item['created'], item['id']) > (-cur_t, -cur_c, cur_id)
        return True  # 有时间照片翻完，进入无时间区间
    if item_ht == 1:
        return False
    return (-item['created'], item['id']) > (-cur_c, cur_id)


@app.post('/api/photos/duplicates')
def duplicate_photos(body: dict, user=Depends(current_user)):
    # 只比较普通相册内可见的照片。不返回原图、文件名、相册或未请求的摘要。
    files = body.get('files')
    if not isinstance(files, list) or not 1 <= len(files) <= 100:
        raise HTTPException(422, '请提供需要检查的照片')
    wanted = {}
    for item in files:
        if (not isinstance(item, dict) or type(item.get('size')) is not int or item['size'] <= 0
                or not isinstance(item.get('digest'), str)
                or not re.fullmatch('[0-9a-f]{64}', item['digest'])):
            raise HTTPException(422, '照片校验信息不完整')
        wanted.setdefault(item['size'], set()).add(item['digest'])
    with connect() as c:
        visible = {item['id'] for item in _photo_candidates(c, user_id=user['id'])}
        args = ','.join('?' for _ in wanted)
        rows = [row for row in c.execute(f'SELECT * FROM media WHERE size IN ({args})', tuple(wanted))
                if row['id'] in visible]
    found = set()
    budget = 512 * 1024**2
    complete = True
    for row in rows:
        targets = wanted[row['size']] - found
        if not targets:
            continue
        if row['size'] > budget:
            complete = False
            continue
        budget -= row['size']
        try:
            with db.original_path(row).open('rb') as src:
                h = hashlib.sha256()
                for block in iter(lambda: src.read(1024 * 1024), b''):
                    h.update(block)
        except OSError:
            complete = False
            continue
        if h.hexdigest() in targets:
            found.add(h.hexdigest())
    return {'duplicates': sorted(found), 'complete': complete}


@app.get('/api/photos')
def photos(album: str = '', sort: str = 'upload', limit: int = 0, cursor: str = '',
           user=Depends(current_user)):
    """相册汇总：先收集记录里的媒体引用，再批量取媒体，消除逐张查询的 N+1。

    2.9.2 起支持 `sort=upload|taken` 与游标分页（`paged=1` 形态）：
    · limit=0（默认）保持**老行为**——直接返回 List，老 App / 老单测零破坏；
    · limit=1..200 返回 {items, next_cursor, has_more, total}；
    · 排序在**全量候选集**上统一做后再按游标切片，绝不允许按页各自排。
    """
    if sort not in ('upload', 'taken'):
        raise HTTPException(422, 'sort 只支持 upload / taken')
    limit = max(0, min(200, limit))
    uid_val = user['id'] if isinstance(user, dict) else ''
    with connect() as c:
        items = _photo_candidates(c, album, user_id=uid_val) if uid_val else _photo_candidates(c, album)
    if not items:
        return [] if limit == 0 else {'items': [], 'next_cursor': None, 'has_more': False, 'total': 0}
    items.sort(key=lambda it: _photo_sort_key(it, sort))
    if limit == 0:
        return items  # 老调用：全量 List，字段只增不改
    total_all = len(items)  # total 是全量候选总数（游标过滤前），供前端显示
    cur = _decode_cursor(cursor) if cursor else None
    if cur is not None:
        cur_sort = cur.get('s')
        if cur_sort and cur_sort != sort:
            raise HTTPException(422, 'cursor 与 sort 不匹配')
        items = [it for it in items if _after_cursor(it, sort, cur)]
    page = items[:limit]
    has_more = len(items) > limit
    next_cursor = _encode_cursor(sort, page[-1]) if has_more and page else None
    return {
        'items': page,
        'next_cursor': next_cursor,
        'has_more': has_more,
        'total': total_all,
    }


@app.get('/api/photos/map')
def photos_map(min_lat: float | None = None, max_lat: float | None = None,
               min_lng: float | None = None, max_lng: float | None = None,
               zoom: float = 4.0, album: str = '', user=Depends(current_user)):
    """图片地图：服务端网格聚合（B1 + 补令一裁定）。

    · 数据范围同 /api/photos（记录引用、未删、去重、仅 image），并强制双 GPS 非空——
      无 GPS 的图永不进返回集，不用轨迹/上传位置冒充；
    · 库里存 WGS-84，**只在这里转一次 GCJ-02**（境外原样），再用 GCJ-02 bbox 过滤；
    · 聚合网格 cell_deg = 360 / 2**zoom * 0.14；zoom >= 16 时只合并 15m 内重叠点；
    · 簇位置严格锚定在封面照片（members[0]，按拍摄时间最新）的真实 GCJ-02 坐标，
      禁止使用算术平均质心或网格几何中心，彻底消除跨公里偏差。
    """
    zoom = max(1.0, min(20.0, float(zoom)))
    uid_val = user['id'] if isinstance(user, dict) else ''
    with connect() as c:
        items = (
            _photo_candidates(c, album, include_gps=True, user_id=uid_val)
            if uid_val
            else _photo_candidates(c, album, include_gps=True)
        )
    with_gps = []
    for it in items:
        lat, lng = it.get('_gps_lat'), it.get('_gps_lng')
        if lat is None or lng is None:
            continue
        gcj_lat, gcj_lng = exif_meta.wgs84_to_gcj02(float(lat), float(lng))
        if min_lat is not None and gcj_lat < min_lat:
            continue
        if max_lat is not None and gcj_lat > max_lat:
            continue
        if min_lng is not None and gcj_lng < min_lng:
            continue
        if max_lng is not None and gcj_lng > max_lng:
            continue
        with_gps.append({'id': it['id'], 'lat': gcj_lat, 'lng': gcj_lng,
                         'taken_at': it['taken_at'], 'created': it['created']})
    total = len(with_gps)
    if not with_gps:
        return {'coord_sys': 'gcj02', 'total_with_gps': 0, 'bounds': None, 'clusters': []}

    lats = [p_['lat'] for p_ in with_gps]
    lngs = [p_['lng'] for p_ in with_gps]
    bounds = {'min_lat': min(lats), 'max_lat': max(lats),
              'min_lng': min(lngs), 'max_lng': max(lngs)}
    cell = 360.0 / (2 ** zoom) * 0.14
    groups: dict[tuple, list[dict]] = {}
    if zoom >= 16:
        # 近逐点：只合并 15 m 内重叠点（按 taken/created 倒序贪心归并）
        with_gps.sort(key=lambda x: (-(x['taken_at'] or -1), -x['created'], x['id']))
        for p_ in with_gps:
            placed = False
            for key, members in groups.items():
                head = members[0]
                if _haversine_m(head['lat'], head['lng'], p_['lat'], p_['lng']) <= 15.0:
                    members.append(p_)
                    placed = True
                    break
            if not placed:
                groups[(p_['id'],)] = [p_]
    else:
        for p_ in with_gps:
            key = (int(p_['lat'] // cell), int(p_['lng'] // cell))
            groups.setdefault(key, []).append(p_)

    clusters = []
    for key, members in groups.items():
        members.sort(key=lambda x: (-(x['taken_at'] or -1), -x['created'], x['id']))
        c_lat = members[0]['lat']
        c_lng = members[0]['lng']
        cid = f'g_{key[0]}_{key[1]}' if len(key) == 2 else f'p_{key[0]}'
        clusters.append({
            'id': cid,
            'lat': c_lat,
            'lng': c_lng,
            'count': len(members),
            'cover_id': members[0]['id'],
            'photo_ids': [m['id'] for m in members],
        })
    clusters.sort(key=lambda c_: (-c_['count'], c_['id']))
    return {'coord_sys': 'gcj02', 'total_with_gps': total, 'bounds': bounds, 'clusters': clusters}


def _haversine_m(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = p2 - p1
    dl = math.radians(lng2 - lng1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(a)))


@app.post('/api/photos/by-ids')
def photos_by_ids(body: dict = Body(default=...), user=Depends(current_user)):
    """簇详情取图：按拍摄时间新→旧（无时间按上传新→旧）返回，直接喂现有查看器。"""
    ids = body.get('ids') or []
    if not isinstance(ids, list):
        raise HTTPException(422, 'ids 必须是数组')
    ids = [str(i) for i in ids][:500]
    if not ids:
        return []
    uid_val = user['id'] if isinstance(user, dict) else ''
    with connect() as c:
        items = _photo_candidates(c, '', user_id=uid_val) if uid_val else _photo_candidates(c, '')
    index = {it['id']: it for it in items}
    picked = [index[i] for i in ids if i in index]
    picked.sort(key=lambda it: (
        -(1 if it['taken_at'] is not None else 0),
        -(it['taken_at'] if it['taken_at'] is not None else -1.0),
        -it['created'], it['id']))
    return picked


def _album_lock_hash(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.pbkdf2_hmac('sha256', password.encode('utf-8'), salt, 200_000)
    return f'pbkdf2_sha256$200000${salt.hex()}${dk.hex()}'


def _album_lock_verify_hash(password: str, stored: str) -> bool:
    try:
        scheme, iters, salt_hex, dk_hex = stored.split('$', 3)
        if scheme != 'pbkdf2_sha256':
            return False
        dk = hashlib.pbkdf2_hmac(
            'sha256', password.encode('utf-8'), bytes.fromhex(salt_hex), int(iters)
        )
        return hmac.compare_digest(dk.hex(), dk_hex)
    except Exception:
        return False


def _album_lock_setting_key(scope: str, user_id: str) -> str:
    s = (scope or '').strip().lower()
    if s == 'shared':
        return 'album_lock_shared_hash'
    if s == 'personal':
        return f'album_lock_personal_hash_{user_id}'
    raise HTTPException(422, '加密作用域只支持 shared 或 personal')


@app.get('/api/album-lock/status')
def album_lock_status(user=Depends(current_user)):
    """查询共享加密相册与当前用户个人私密相册是否已设置密码（绝不返回哈希）。"""
    with connect() as c:
        shared_set = bool(db.setting(c, _album_lock_setting_key('shared', user['id'])))
        personal_set = bool(db.setting(c, _album_lock_setting_key('personal', user['id'])))
    return {
        'shared_configured': shared_set,
        'personal_configured': personal_set,
    }


@app.post('/api/album-lock/password')
def album_lock_set_password(request: Request, body: dict = Body(default=...), user=Depends(current_user)):
    """设置或修改加密相册密码（共享 / 个人私密分作用域独立管理）。"""
    rate_limit(request, f'album-lock-pwd:{user["id"]}', 20, 300)
    scope = str(body.get('scope') or '').strip().lower()
    key = _album_lock_setting_key(scope, user['id'])
    password = str(body.get('password') or '')
    old_password = str(body.get('old_password') or '')
    if len(password) < 4 or len(password) > 32:
        raise HTTPException(422, '密码长度需在 4 到 32 位之间')
    with connect() as c:
        existing = db.setting(c, key)
        if existing:
            if not old_password or not _album_lock_verify_hash(old_password, existing):
                raise HTTPException(403, '原密码不正确')
        db.set_setting(c, key, _album_lock_hash(password))
        shared_set = bool(db.setting(c, _album_lock_setting_key('shared', user['id'])))
        personal_set = bool(db.setting(c, _album_lock_setting_key('personal', user['id'])))
    return {
        'ok': True,
        'shared_configured': shared_set,
        'personal_configured': personal_set,
    }


@app.post('/api/album-lock/verify')
def album_lock_verify(request: Request, body: dict = Body(default=...), user=Depends(current_user)):
    """校验共享或个人私密相册密码。"""
    rate_limit(request, f'album-lock-verify:{user["id"]}', 20, 300)
    scope = str(body.get('scope') or '').strip().lower()
    key = _album_lock_setting_key(scope, user['id'])
    password = str(body.get('password') or '')
    with connect() as c:
        existing = db.setting(c, key)
    if not existing:
        raise HTTPException(422, '尚未设置加密密码')
    if not password or not _album_lock_verify_hash(password, existing):
        return {'ok': False, 'detail': '密码不正确'}
    return {'ok': True}


@app.get('/api/media/images')
def media_images(limit: int = 200, user=Depends(current_user)):
    """选图面板用：我能看见的图片，最近上传的排在前面。

    首页封面和聊天背景都想「从相册里挑一张」，但相册页只列记录引用过的图——聊天里
    发过、当过头像、合成台出的图都不在里面。这里直接扫 media 表，再用 media_visible
    兜可见性（另一半私密日记里的图不会漏出来）。
    """
    limit = max(1, min(400, limit))
    with connect() as c:
        rows = c.execute(
            "SELECT id,name,owner,created FROM media WHERE mime LIKE 'image/%' "
            "ORDER BY created DESC LIMIT ?", (limit * 4,)).fetchall()
        out = []
        for row in rows:
            if row['owner'] == user['id'] or db.media_visible(c, row['id'], user['id']):
                out.append({'id': row['id'], 'name': row['name'], 'created': row['created']})
                if len(out) >= limit:
                    break
    return out


@app.get('/api/media/videos')
def media_videos(limit: int = 60, user=Depends(current_user)):
    """一起看选片用：我能看见的视频，最近上传的排在前面。

    片源必须是服务器上的媒体，「一起看」才谈得上同步 —— 各自打开本机文件的话，
    两边是不是同一部片、时长对不对得上，前端无从判断。走 media 则天然同源。
    """
    limit = max(1, min(200, limit))
    with connect() as c:
        rows = c.execute(
            "SELECT id,name,owner,created,status FROM media WHERE mime LIKE 'video/%' "
            "ORDER BY created DESC LIMIT ?", (limit * 4,)).fetchall()
        out = []
        for row in rows:
            if row['owner'] == user['id'] or db.media_visible(c, row['id'], user['id']):
                out.append({'id': row['id'], 'name': row['name'],
                            'created': row['created'], 'status': row['status']})
                if len(out) >= limit:
                    break
    return out


# ── 在线音乐搜索（iTunes Search API）───────────────────────────────────────
# 聊天里想分享一首"在线"的歌，又不想让用户去第三方音乐平台找链接。这里用 Apple 的
# 公开搜索接口：不需要任何 KEY，返回的是**30 秒试听片段**（previewUrl），不是整首歌，
# 既够在聊天里听一句，也不涉及完整版权内容。
#
# 一个坑：中国区店铺（country=cn）返回的结果里没有 previewUrl，只有曲目信息；把
# storefront 固定成 us 之后中文歌名/歌手照样能搜到，而且每条都带试听地址。
MUSIC_STOREFRONT = 'us'
MUSIC_SEARCH_URL = 'https://itunes.apple.com/search'
# 只允许代理 Apple 自家的地址：这个端点会把上游字节原样转给浏览器，
# 白名单是挡 SSRF 的唯一一道门（urlparse 出来的 hostname 已小写化）。
MUSIC_MEDIA_SUFFIX = ('.apple.com', '.mzstatic.com', '.itunes.apple.com')
_music_cache = {}
_music_cache_lock = threading.Lock()

# ── 2.4.10 第 08 项「正在输入」内存态信号（主人批准的后端小改）──────
# 客户端打字期间 ≥3s 节流上报心跳；服务端只存内存、短 TTL 自动过期，
# 经 SSE 载荷第 6 段带给对方端。🔴 不落库、不写 records、不产生通知；
# 前台服务（notify_task）只消费 chat/unread 字段，对新信号天然忽略。
_TYPING_TTL = 5.0
_typing: dict[str, float] = {}
_typing_lock = threading.Lock()


def _music_host_ok(host):
    return music_online.is_music_host_ok(host)


def _music_url(raw, max_len=700):
    """校验并返回可安全存进 body.song 的地址；不合格就返回空串（不报错，少个字段而已）。"""
    return music_online.music_url(raw, max_len=max_len)


class MusicImportInput(BaseModel):
    title: str = Field(min_length=1, max_length=120)
    artist: str = Field(default='', max_length=200)
    album: str = Field(default='', max_length=200)
    provider: str = Field(default='netease', max_length=32)
    song_id: str = Field(default='', max_length=64)
    src: str = Field(default='', max_length=700)
    art: str = Field(default='', max_length=700)
    dur: int = Field(default=0, ge=0, le=3600)
    add_to_playlist: bool = True


class MusicConfigInput(BaseModel):
    lx_script: str | None = Field(default=None, max_length=32)
    provider: str | None = Field(default=None, max_length=32)
    api_base: str | None = Field(default=None, max_length=300)
    netease_cookie: str | None = Field(default=None, max_length=4000)
    clear_cookie: bool = False
    quality: str | None = Field(default=None, max_length=32)
    auto_download: bool | None = None


@app.get('/api/music/config')
def music_config(user=Depends(current_user)):
    return {**music_online.get_public_config(), 'login_methods': music_login.methods(),
            'lx_scripts': {k: v['name'] for k, v in lx_runtime.SCRIPTS.items()}}


@app.put('/api/music/config')
def update_music_config(body: MusicConfigInput, user=Depends(current_user)):
    if body.lx_script and body.lx_script not in lx_runtime.SCRIPTS:
        raise HTTPException(422, '未知的洛雪音源脚本')
    if body.provider is not None and body.provider.strip().lower() not in music_online.VALID_PROVIDERS:
        raise HTTPException(422, '不支持的在线音乐来源')
    if body.quality is not None and body.quality.strip().lower() not in music_online.VALID_QUALITIES:
        raise HTTPException(422, '不支持的音质档位')
    if body.api_base is not None and body.api_base.strip():
        parts = urlparse(body.api_base.strip())
        if parts.scheme not in ('http', 'https') or not parts.hostname or parts.username or parts.password:
            raise HTTPException(422, '自建音乐 API 地址格式不正确（需 http:// 或 https:// 开头）')
    try:
        return music_online.save_config(
            lx_script=body.lx_script,
            provider=body.provider,
            api_base=body.api_base,
            netease_cookie=body.netease_cookie,
            clear_cookie=body.clear_cookie,
            quality=body.quality,
            auto_download=body.auto_download,
        )
    except ValueError as exc:
        raise HTTPException(422, str(exc))


@app.post('/api/music/test')
async def test_music_config(user=Depends(current_user)):
    res = await music_online.search_online_music(q='晴天', limit=1)
    items = res.get('items') or []
    if items:
        first = items[0]
        return {
            'ok': True,
            'provider': res.get('provider') or music_online.get_provider(),
            'sample_title': f"{first.get('title', '')} - {first.get('artist', '')}".strip(' -'),
        }
    return {
        'ok': False,
        'provider': res.get('provider') or music_online.get_provider(),
        'error': res.get('error') or '未搜索到结果，请检查网络或接口配置',
    }


@app.get('/api/music/search')
async def music_search(q: str = '', limit: int = 20, source: str = '', user=Depends(current_user)):
    """在线搜歌：优先网易云音乐 / 自建开源音乐 API，失败自动降级兜底。"""
    return await music_online.search_online_music(q=q, limit=limit, source=source)


@app.get('/api/music/lyrics')
async def music_lyrics(id: str = '', provider: str = 'netease', title: str = '', artist: str = '',
                       user=Depends(current_user)):
    try:
        return await music_online.fetch_lyrics(provider, id, title=title, artist=artist)
    except RuntimeError as exc:
        raise HTTPException(502, str(exc)) from exc


@app.get('/api/music/check')
async def music_check(provider: str = 'netease', id: str = '', u: str = '', user=Depends(current_user)):
    """探测指定在线曲目当前是否可下载到音乐库。"""
    return await music_online.check_song_downloadable(
        provider=provider, song_id=id, fallback_url=u,
    )


@app.get('/api/music/library/{rid}')
def music_file_info(rid: str, user=Depends(current_user)):
    return music_repair.info(rid, user)


@app.post('/api/music/audition')
async def music_audition(body: MusicImportInput, request: Request, user=Depends(current_user)):
    rate_limit(request, 'music-audition', 20, 300)
    try:
        return await music_online.import_song_to_library(
            owner_id=user['id'], **body.model_dump(exclude={'add_to_playlist'}),
            add_to_playlist=False, audition=True)
    except RuntimeError as exc:
        log.warning('music audition failed (provider=%s title=%s): %s', body.provider, body.title, exc)
        # 用 422 返回业务原因，避免反向代理拦截 502 并替换掉 JSON detail 导致客户端只看到通用报错。
        raise HTTPException(422, str(exc))


@app.post('/api/music/library/{rid}/replace')
def replace_music(rid: str, body: music_repair.Replacement, user=Depends(current_user)):
    return music_repair.replace(rid, body, user)


@app.post('/api/music/import')
async def music_import(body: MusicImportInput, user=Depends(current_user)):
    """选中在线音乐后立即下载到媒体库（zone='music'）并去重加入音乐库。"""
    try:
        return await music_online.import_song_to_library(
            owner_id=user['id'],
            title=body.title,
            artist=body.artist,
            album=body.album,
            provider=body.provider,
            song_id=body.song_id,
            src=body.src,
            art=body.art,
            dur=body.dur,
            add_to_playlist=body.add_to_playlist,
        )
    except RuntimeError as exc:
        log.warning('music import failed (provider=%s title=%s): %s', body.provider, body.title, exc)
        raise HTTPException(502, str(exc))


@app.get('/api/music/stream')
async def music_stream(request: Request, u: str = '', provider: str = '', id: str = '', title: str = '', artist: str = '',
                       user=Depends(current_user)):
    """音频/封面同源转发：按优先级解析、支持 Range/206、仅在主源不可用时才触发多源解灰。"""
    url = _music_url(u)
    sid = (id or '').strip()[:64]
    prov = (provider or '').strip().lower()[:32]
    # 若 u 是网易云外链，提取 song_id 以便外链受限时自动走开源/自建 API 解析
    if not sid and url and 'music.163.com/song/media/outer/url' in url:
        m = re.search(r'[?&]id=(\d+)', url)
        if m:
            sid = m.group(1)
            prov = prov or 'netease'
    if not url and not sid and not title.strip():
        raise HTTPException(400, '音频地址不正确')

    def _validate_music_redirect(target_url: str) -> None:
        if not music_online.music_url(target_url, max_len=2048, allow_http_cdn=True):
            raise ValueError('redirect host not allowed')

    range_header = (request.headers.get('range') or '').strip()
    client = httpx.AsyncClient(
        timeout=httpx.Timeout(20.0, connect=8.0),
        trust_env=False,
        follow_redirects=True,
        event_hooks={'response': [net_guard.make_redirect_guard(_validate_music_redirect)]},
    )
    # 封面图片等静态 URL 仅放行真正光栅图片魔数，防止绕过音频校验透传 HTML/JSON
    is_image = bool(url and any(ext in url.lower() for ext in ('.jpg', '.jpeg', '.png', '.webp', 'param=')))
    verified_image_mime = ''
    trial_backup_url = ''

    def _stream_headers(cand: str) -> dict[str, str]:
        if '163.com' in cand or '126.net' in cand:
            hdrs = dict(music_online._NETEASE_HEADERS)
        else:
            hdrs = {'User-Agent': music_online._NETEASE_HEADERS['User-Agent']}
            if 'bilivideo.com' in cand:
                hdrs['Referer'] = 'https://www.bilibili.com/'
            elif 'qqmusic.qq.com' in cand or 'tc.qq.com' in cand:
                hdrs['Referer'] = 'https://y.qq.com/'
            elif 'kugou.com' in cand or 'kugou.net' in cand:
                hdrs['Referer'] = 'https://www.kugou.com/'
            elif 'kuwo.cn' in cand:
                hdrs['Referer'] = 'https://www.kuwo.cn/'
        if not is_image and range_header:
            hdrs['Range'] = range_header
        return hdrs

    async def _open_candidate(cand: str, *, skip_short: bool) -> tuple | None:
        nonlocal trial_backup_url, verified_image_mime
        try:
            if not music_online.music_url(cand, max_len=2048, allow_http_cdn=True):
                return None
            req = client.build_request('GET', cand, headers=_stream_headers(cand))
            resp = await client.send(req, stream=True)
            if resp.status_code >= 400:
                await resp.aclose()
                return None
            ct = (resp.headers.get('content-type') or '').lower()
            if not is_image and ('text/html' in ct or 'application/json' in ct):
                await resp.aclose()
                return None
            if not is_image and skip_short and resp.status_code == 200:
                try:
                    cl = int(resp.headers.get('content-length') or 0)
                except (TypeError, ValueError):
                    cl = 0
                if 0 < cl < music_online.TRIAL_MAX_BYTES:
                    await resp.aclose()
                    if not trial_backup_url:
                        trial_backup_url = cand
                    return None
            ait = resp.aiter_bytes(64 * 1024)
            try:
                chunk0 = await ait.__anext__()
            except StopAsyncIteration:
                await resp.aclose()
                return None
            if is_image:
                img_mime = net_guard.detect_raster_image_mime(chunk0[:32])
                if not img_mime:
                    await resp.aclose()
                    return None
                verified_image_mime = img_mime
            elif resp.status_code == 200 and not music_online.sniff_audio_format(chunk0[:32], ct):
                await resp.aclose()
                return None
            return (resp, ait, chunk0)
        except Exception as exc:
            log.debug('music stream candidate failed (%s): %s', cand, exc)
            return None

    upstream = None
    first_chunk = b''
    try:
        if is_image or (not sid and not title.strip()):
            candidates = [url] if url else []
        else:
            candidates = await music_online.resolve_audio_candidates(
                client, provider=prov, song_id=sid, fallback_url=url,
                title=title, artist=artist, include_unblock=False,
            )

        for idx, cand in enumerate(candidates):
            res = await _open_candidate(cand, skip_short=(idx < len(candidates) - 1 or bool(title.strip())))
            if res is not None:
                resp, ait, first_chunk = res
                upstream = (resp, ait)
                break

        # 仅当主源全部失败或仅有 30 秒试听时，才按需触发多源解灰
        if (upstream is None and not is_image and title.strip()
                and prov not in music_lx.PLATFORMS and not prov.startswith('lx:')):
            unblock_urls = await music_online._resolve_unblock_candidates(client, title, artist)
            for idx, cand in enumerate(unblock_urls):
                res = await _open_candidate(cand, skip_short=(idx < len(unblock_urls) - 1))
                if res is not None:
                    resp, ait, first_chunk = res
                    upstream = (resp, ait)
                    break

        if upstream is None and trial_backup_url:
            res = await _open_candidate(trial_backup_url, skip_short=False)
            if res is not None:
                resp, ait, first_chunk = res
                upstream = (resp, ait)
    except BaseException:
        await client.aclose()
        raise

    if upstream is None:
        await client.aclose()
        raise HTTPException(502, '试听线路暂时打不开')

    resp, ait = upstream
    headers = {'Cache-Control': 'private, max-age=3600' if not is_image else 'private, max-age=86400'}
    for hdr in ('content-length', 'content-range', 'accept-ranges'):
        val = resp.headers.get(hdr)
        if val:
            headers[hdr.title()] = val

    async def relay():
        try:
            if first_chunk:
                yield first_chunk
            async for chunk in ait:
                yield chunk
        finally:
            await resp.aclose()
            await client.aclose()

    mime = (resp.headers.get('content-type') or '').lower()
    if is_image:
        mime = verified_image_mime or 'image/jpeg'
    else:
        fmt = music_online.sniff_audio_format(first_chunk[:32], mime)
        if fmt:
            mime = fmt[0]
        elif 'm4p' in mime or 'm4a' in mime or mime.startswith('audio/x-'):
            mime = 'audio/mp4'
    return StreamingResponse(
        relay(),
        status_code=resp.status_code if resp.status_code in (200, 206) else 200,
        media_type=mime or ('image/jpeg' if is_image else 'audio/mpeg'),
        headers=headers)


# ── 聊天气泡皮肤 ────────────────────────────────────────────────────────
# 素材是用户自己整理的微信风格气泡图（128×112 的整图，四角带装饰），
# 前端用 CSS border-image 切九宫格拉伸，所以服务器只要把文件原样吐出来。
# 不放进 static/：两千多张图会把仓库和镜像一起撑大，而且这些是"用户内容"，
# 跟业务代码不该混在一块——它们在数据卷里，导出备份也自然带上。
BUBBLE_DIR_NAME = 'bubbles'
_BUBBLE_PACK_RE = re.compile(r'[A-Za-z0-9_-]{1,24}')
_BUBBLE_FILE_RE = re.compile(r'[A-Za-z0-9_-]{1,40}\.png')


def _bubble_dir():
    return db.DATA / BUBBLE_DIR_NAME


@app.get('/api/bubbles')
def bubble_list(user=Depends(current_user)):
    """气泡皮肤清单：按目录分组，每组只回文件名。

    两千多张图不可能一次全发给前端当预览（光缩略图就十几兆），
    所以只回名字、图片靠浏览器自己 lazyload——原图本来就是 128×112，当缩略图够用。
    """
    root = _bubble_dir()
    if not root.is_dir():
        return {'groups': []}
    groups = []
    for folder in sorted(p for p in root.iterdir() if p.is_dir()):
        if not _BUBBLE_PACK_RE.fullmatch(folder.name):
            continue
        names = sorted(f.name for f in folder.glob('*.png')
                       if _BUBBLE_FILE_RE.fullmatch(f.name) and not f.name.endswith('-r.png'))
        if names:
            groups.append({'id': folder.name, 'count': len(names), 'items': names})
    return {'groups': groups}


@app.get('/api/bubbles/{pack}/{name}')
def bubble_image(pack: str, name: str, user=Depends(current_user)):
    if not _BUBBLE_PACK_RE.fullmatch(pack) or not _BUBBLE_FILE_RE.fullmatch(name):
        raise HTTPException(404, '没有这张气泡')
    path = _bubble_dir() / pack / name
    if not path.is_file():
        raise HTTPException(404, '没有这张气泡')
    # 图不会改：一年强缓存，来回切皮肤不再重复打网络
    return FileResponse(path, media_type='image/png',
                        headers={'Cache-Control': 'private, max-age=31536000, immutable'})


@app.get('/api/notices')
def notices(user=Depends(current_user)):
    with connect() as c:
        return [dict(r) for r in c.execute('SELECT * FROM notices WHERE user_id=? ORDER BY created DESC LIMIT 200', (user['id'],))]


@app.post('/api/notices/read')
def mark_read(record_id: str = '', event: str = '', user=Depends(current_user)):
    with connect() as c:
        if record_id:
            # 打开过详情的单条通知即视为已读
            c.execute('UPDATE notices SET seen=1 WHERE user_id=? AND record_id=?', (user['id'], record_id))
        elif event:
            # 按事件类型批量已读（进入私聊页时清空聊天未读红点）
            c.execute('UPDATE notices SET seen=1 WHERE user_id=? AND event=?', (user['id'], event))
        else:
            c.execute('UPDATE notices SET seen=1 WHERE user_id=?', (user['id'],))
    return {'ok': True}


@app.delete('/api/notices/read')
def delete_read_notices(user=Depends(current_user)):
    """删除当前账号通知中心里的已读提醒；聊天记录与未读提醒不受影响。"""
    with connect() as c:
        deleted = c.execute(
            "DELETE FROM notices WHERE user_id=? AND seen=1 AND event!='chat'",
            (user['id'],),
        ).rowcount
    return {'ok': True, 'deleted': deleted}


def _sse_probe(token: str, user_id: str, check_session: bool):
    """SSE 心跳探针：同步 sqlite 查询，必须放到线程里执行。

    返回 (revision, private_revision, unread, chat_revision, other_revision,
    peer_typing)；
    会话失效返回 None。
    chat_revision / other_revision 是「刷新的颗粒度」：聊天变了只重拉聊天窗口，
    别为了一句话把 1000 条非聊天记录和整本相册都搬一遍。
    """
    with connect() as c:
        # session 校验不必每轮都做：这个流只推"该刷新了"，不含任何数据，
        # 晚 45s 发现登出没有代价，却能省掉每连接每 5s 一次查询
        if check_session and not c.execute(
                'SELECT 1 FROM sessions WHERE token=? AND expires>?', (token, now())).fetchone():
            return None
        # 一次查询拿五样东西。revision 由触发器维护，是 O(1)，
        # 与库里有多少年的记录无关。
        row = c.execute(
            "SELECT (SELECT value FROM app_state WHERE key='content_revision'),"
            "       (SELECT value FROM user_revisions WHERE user_id=:u),"
            "       (SELECT count(*) FROM notices WHERE user_id=:u AND seen=0),"
            "       (SELECT value FROM app_state WHERE key='chat_revision'),"
            "       (SELECT value FROM app_state WHERE key='other_revision'),"
            "       (SELECT value FROM app_state WHERE key='peer_revision'),"
            "       (SELECT value FROM app_state WHERE key='watch_revision')",
            {'u': user_id}).fetchone()
        # 对方正在输入（内存态，TTL 过期顺手清理；单人单空间 → 其余任一
        # 用户即对方）
        with _typing_lock:
            expired = [k for k, v in _typing.items() if v < time.time()]
            for k in expired:
                _typing.pop(k, None)
            peer_typing = 1 if any(uid != user_id for uid in _typing) else 0
        return (row[0], row[1] or 0, row[2], row[3] or 0, row[4] or 0, peer_typing, row[5] or 0, row[6] or 0)


def _sse_payload(revision, private_revision, unread, previous,
                 chat_revision=0, other_revision=0, peer_typing=0,
                 peer_revision=0, watch_revision=0):
    """这一轮 SSE 该推什么。

    refresh —— 整站数据变了（记录/聊天/照片），客户端要重拉一遍；
    chat / other —— 变化具体落在哪一类：
      chat=True 且 other=False 时，客户端只重拉聊天窗口就行（对方发了条消息的场景，
      占全部刷新的绝大多数）；其它组合一律退回整站刷新，宁可多拉不许漏。
    """
    parts = (previous or '').split(':')

    def prev(index):
        try:
            return int(parts[index])
        except (IndexError, ValueError):
            return -1

    changed = (revision != prev(0)) or (private_revision != prev(1)) \
        or (unread != prev(2))
    if len(parts) < 5:
        # 签名只有三段（升级瞬间的旧连接）：拿不到分类计数就当作两类都变了，
        # 让客户端走整站刷新——兼容优先，不能因为缺字段就把变化漏过去。
        chat = other = peer = watch = True
    else:
        chat = chat_revision != prev(3)
        other = other_revision != prev(4)
        # 第 7 段（2.8.0 定位守护）：peer 位置/报备更新——客户端只刷地图
        # 标记与报备动态，不整站刷新；旧签名缺段按「变了」兜底（宁多不漏）。
        peer = len(parts) < 7 or peer_revision != prev(6)
        # 第 8 段：一起看播放状态变化（watch_revision）——客户端只拉一次 /api/watch
        watch = len(parts) < 8 or watch_revision != prev(7)
    # 第 6 段：对方正在输入（2.4.10）。typing 字段 = 当前状态（非变化
    # 标志——变化检测由 6 段 signature 对比承担）；旧签名缺段时推送与
    # 否由 signature 差异决定，这里只如实给状态。旧客户端只解析已知
    # 字段，多余段/字段自然忽略（硬顺序双向兼容）。
    return {'refresh': changed, 'unread': unread,
            'chat': chat, 'other': other, 'typing': bool(peer_typing),
            'peer': peer, 'watch': watch}


@app.get('/api/events')
async def events(request: Request, user=Depends(current_user)):
    async def stream():
        # retry: 浏览器断线后 3s 自动重连（默认值因浏览器而异，显式指定）
        yield 'retry: 3000\n\n'
        previous = None
        token = digest_token(request.cookies.get('love_session', ''))
        rounds = 0
        ev = asyncio.Event()
        loop = asyncio.get_running_loop()
        db.register_sse_waiter(loop, ev)
        try:
            # 长连接循环：靠 is_disconnected（客户端断开）与 session 失效退出；
            # db.connect 写提交或 set_typing 调用 wake_sse() 即刻唤醒，空闲 5s 心跳防代理超时
            while True:
                if await request.is_disconnected():
                    break
                ev.clear()
                # 同步 sqlite 查询一律丢进线程池：busy_timeout=30s，一旦遇到写锁，
                # 在事件循环里直接查库会把整个进程（单 uvicorn worker）卡死。
                probe = await asyncio.to_thread(_sse_probe, token, user['id'], rounds % 10 == 0)
                if probe is None:
                    break
                revision, private_revision, unread, chat_revision, other_revision, \
                    peer_typing, peer_revision, watch_revision = probe
                signature = (f'{revision}:{private_revision}:{unread}'
                             f':{chat_revision}:{other_revision}:{peer_typing}'
                             f':{peer_revision}:{watch_revision}')
                if previous is None:
                    # 首轮只建立基线，不推 data；发 2KB : padding 注释帧顶破代理首包缓冲
                    previous = signature
                    yield ': padding ' + (' ' * 2048) + '\n\n'
                elif signature != previous:
                    payload = _sse_payload(revision, private_revision, unread,
                                           previous, chat_revision,
                                           other_revision, peer_typing,
                                           peer_revision, watch_revision)
                    payload['rev'] = signature
                    payload['ts'] = int(time.time() * 1000)
                    yield 'data: ' + dumps(payload) + '\n\n'
                    previous = signature
                else:
                    yield ': heartbeat\n\n'
                rounds += 1
                try:
                    await asyncio.wait_for(ev.wait(), timeout=5.0)
                except asyncio.TimeoutError:
                    pass
        finally:
            db.unregister_sse_waiter(loop, ev)
    return StreamingResponse(stream(), media_type='text/event-stream', headers={'X-Accel-Buffering': 'no', 'Cache-Control': 'no-cache'})


@app.get('/api/dashboard')
def dashboard(user=Depends(current_user)):
    """两个人的数据看板：记录、心情、互动与近一年趋势。只统计当前用户可见的内容。

    2.6.0 性能段 P3/P12：revision 键控缓存——键含用户与今天日期
    （days_together 随天变，revision 不变也得换键）。计算体 _dashboard_compute。
    """
    with connect() as c:
        space = db.setting(c, 'space') or {}
    tz = ZoneInfo(space.get('timezone', 'Asia/Shanghai'))
    today_iso = dt.datetime.now(tz).date().isoformat()
    return rev_cache.cached(
        ('dashboard', user['id'], today_iso),
        lambda: _dashboard_compute(user['id'], today_iso, space))


def _dashboard_compute(user_id: str, today_iso: str, space: dict) -> dict:
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        rows = [r for r in c.execute('SELECT * FROM records WHERE deleted IS NULL')
                if db.visible_record(c, r, user_id, hidden_albums)]
        vis_ids = [r['id'] for r in rows]
        total = len(rows)
        by_kind: dict[str, int] = {}
        month_counts: dict[str, int] = {}
        moods: dict[str, int] = {}
        photo_mids: set[str] = set()
        wishes_done = 0
        for r in rows:
            k = r['kind']
            by_kind[k] = by_kind.get(k, 0) + 1
            m_str = dt.datetime.fromtimestamp(r['created'], dt.timezone.utc).strftime('%Y-%m')
            month_counts[m_str] = month_counts.get(m_str, 0) + 1
            if k in {'mood', 'post', 'wish'}:
                body = db.body_decode(r)
                if k == 'mood':
                    emoji = body.get('emoji')
                    if emoji:
                        moods[emoji] = moods.get(emoji, 0) + 1
                elif k == 'post':
                    for mid in body.get('media') or []:
                        photo_mids.add(mid)
                elif k == 'wish' and body.get('done'):
                    wishes_done += 1
        months = [{'month': m, 'count': month_counts[m]} for m in sorted(month_counts.keys())[-12:]]
        likes = comments = 0
        for pos in range(0, len(vis_ids), 500):
            chunk = vis_ids[pos:pos + 500]
            marks = ','.join('?' for _ in chunk)
            likes += c.execute(f'SELECT count(*) FROM likes WHERE record_id IN ({marks})', chunk).fetchone()[0]
            comments += c.execute(f'SELECT count(*) FROM comments WHERE record_id IN ({marks})', chunk).fetchone()[0]
        photos = len(photo_mids)
    days = None
    since = (space.get('since') or '')[:10]
    if since:
        try:
            tz = ZoneInfo(space.get('timezone', 'Asia/Shanghai'))
            days = max(0, (dt.datetime.now(tz).date() - dt.date.fromisoformat(since)).days + 1)
        except ValueError:
            days = None
    return {'total': total, 'by_kind': by_kind, 'months': months, 'moods': moods,
            'likes': likes, 'comments': comments, 'photos': photos,
            'days_together': days, 'wishes_total': by_kind.get('wish', 0), 'wishes_done': wishes_done}


@app.get('/api/weekly')
def weekly(offset: int = 0, user=Depends(current_user)):
    """回忆周报：最近一周（或往前第 N 周）的回忆小结。只统计当前用户可见的内容。"""
    if offset > 0 or offset < -52:
        raise HTTPException(422, '只能查看最近一年的周报')
    with connect() as c:
        space = db.setting(c, 'space') or {}
    try:
        tz = ZoneInfo(space.get('timezone') or 'Asia/Shanghai')
    except Exception:
        tz = ZoneInfo('Asia/Shanghai')
    today = dt.datetime.now(tz).date()
    monday = today - dt.timedelta(days=today.weekday()) + dt.timedelta(weeks=offset)
    sunday = monday + dt.timedelta(days=6)

    def stamp(day):
        return int(dt.datetime.combine(day, dt.time.min, tzinfo=tz).timestamp())

    start, end = stamp(monday), stamp(sunday + dt.timedelta(days=1))
    vis = db.VISIBLE_SQL
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user['id'])
        raw_rows = c.execute(f'SELECT * FROM records WHERE {vis} AND created>=? AND created<? ORDER BY created',
                             (user['id'], start, end)).fetchall()
        rows = [r for r in raw_rows if db.visible_record(c, r, user['id'], hidden_albums)]
        prev_raw = c.execute(f'SELECT * FROM records WHERE {vis} AND created>=? AND created<?',
                             (user['id'], start - 7 * 86400, start)).fetchall()
        prev_total = sum(1 for r in prev_raw if db.visible_record(c, r, user['id'], hidden_albums))
        ids = [row['id'] for row in rows]
        likes, comments = {}, {}
        for pos in range(0, len(ids), 500):
            chunk = ids[pos:pos + 500]
            marks = ','.join('?' for _ in chunk)
            for row in c.execute(f'SELECT record_id, count(*) n FROM likes WHERE record_id IN ({marks}) GROUP BY record_id', chunk):
                likes[row['record_id']] = row['n']
            for row in c.execute(f'SELECT record_id, count(*) n FROM comments WHERE record_id IN ({marks}) GROUP BY record_id', chunk):
                comments[row['record_id']] = row['n']
        bodies = {row['id']: db.body_decode(row) for row in rows}
        media_ids = []
        for row in rows:
            for mid in bodies[row['id']].get('media') or []:
                if mid not in media_ids:
                    media_ids.append(mid)
        photos = 0
        for pos in range(0, len(media_ids), 500):
            chunk = media_ids[pos:pos + 500]
            marks = ','.join('?' for _ in chunk)
            photos += c.execute(f"SELECT count(*) FROM media WHERE id IN ({marks}) AND mime LIKE 'image/%'",
                                chunk).fetchone()[0]
        by_kind, moods, days = {}, {}, set()
        # 传照片专属动态只进相册（2.4.2）：不进动态分类计数与本周精选；
        # 天数活跃格（days/streak）保留——传照片也是当天的真实活动。
        presentable = [r for r in rows
                       if not (r['kind'] == 'post' and bodies[r['id']].get('album_only'))]
        for row in rows:
            by_kind[row['kind']] = by_kind.get(row['kind'], 0) + 1
            days.add(dt.datetime.fromtimestamp(row['created'], tz).date())
            if row['kind'] == 'mood':
                emoji = bodies[row['id']].get('emoji')
                if emoji:
                    moods[emoji] = moods.get(emoji, 0) + 1
        # 修正 post 计数：album_only 的 post 不算"动态"
        if 'post' in by_kind:
            hidden = sum(1 for r in rows
                         if r['kind'] == 'post' and bodies[r['id']].get('album_only'))
            by_kind['post'] -= hidden
            if by_kind['post'] <= 0:
                by_kind.pop('post')
        # 挑最有内容的几条做"本周精选"：有图优先，再看互动（album_only 除外）
        def weight(row):
            return ((2 if bodies[row['id']].get('media') else 0)
                    + 2 * likes.get(row['id'], 0) + comments.get(row['id'], 0))

        picked = sorted(sorted(presentable, key=weight, reverse=True)[:4], key=lambda row: row['created'])
        highlights = serialize_many(c, picked, user['id'])

    # streak：从今天往前数连续有记录的天数（上限 365 天，够用即可）
    streak = 0
    last_record_days_ago = None
    cutoff = stamp(today)
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user['id'])
        # 取最近一年所有可见记录的日期（去重），按天倒序
        day_rows = [
            r for r in c.execute(
                f'SELECT * FROM records WHERE {vis} AND created>=? ORDER BY created DESC',
                (user['id'], cutoff - 365 * 86400)).fetchall()
            if db.visible_record(c, r, user['id'], hidden_albums)
        ]
    active_days = set()
    for r in day_rows:
        active_days.add(dt.datetime.fromtimestamp(r['created'], tz).date())
    d = today
    while d in active_days and streak < 365:
        streak += 1
        d -= dt.timedelta(days=1)
    # 若今天没记录，则从昨天开始往回找"最近一次记录是几天前"
    if streak == 0:
        for r in day_rows:
            day = dt.datetime.fromtimestamp(r['created'], tz).date()
            diff = (today - day).days
            if diff >= 0:
                last_record_days_ago = diff
                break

    total = len(rows)
    label = '这一周' if offset == 0 else ('上一周' if offset == -1 else f'{-offset} 周前')
    if total:
        message = f'{label}，你们一起写下了 {total} 段回忆'
        if photos:
            message += f'、{photos} 张照片'
        if days:
            message += f'，有 {len(days)} 天留下了痕迹'
        message += '。'
    else:
        message = f'{label}还没有记录，一起去写一点吧。'
    top_mood = max(moods.items(), key=lambda kv: kv[1])[0] if moods else None
    return {'offset': offset, 'label': label,
            'start': monday.isoformat(), 'end': sunday.isoformat(),
            'total': total, 'prev_total': prev_total, 'delta': total - prev_total,
            'days_active': len(days), 'photos': photos,
            'by_kind': by_kind, 'moods': moods, 'top_mood': top_mood,
            'likes': sum(likes.values()), 'comments': sum(comments.values()),
            'streak': streak, 'last_record_days_ago': last_record_days_ago,
            'highlights': highlights, 'message': message}


_WORD_STOP = set('''我们 你们 他们 她们 它们 自己 这个 那个 什么 怎么 就是 还是 因为 所以 但是 然后 如果
这样 那样 可以 已经 没有 真的 其实 不是 这就 是那 都很 也很 不会 觉得 时候 现在 今天 昨天 明天
一下 一点 一些 有点 好多 一直 知道 看到 感觉 心里 开心 喜欢 一个 两个 咱们 大家 东西 事情
还是 就会 就是 可是 而且 或者 虽然 不过 只是 有点 一样 也是 都是'''.split())


def _year_words(texts, limit=8):
    """年度关键词：中文按 2-gram 切词统计，配停用表过滤。

    不引第三方分词库——两个人一年的记录量级上，2-gram + 停用表已经够看出
    "这一年反复在写什么"，而多一个依赖就多一份装不上/升不动的风险。
    """
    counter = {}
    for text in texts:
        for seg in re.findall(r'[\u4e00-\u9fa5]{2,}', str(text or '')[:2000]):
            for i in range(len(seg) - 1):
                word = seg[i:i + 2]
                if word in _WORD_STOP or word[0] == word[1]:
                    continue
                counter[word] = counter.get(word, 0) + 1
    ranked = sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))
    return [{'w': w, 'n': n} for w, n in ranked[:limit] if n >= 2]


@app.get('/api/yearbook')
def yearbook(year: int = 0, user=Depends(current_user)):
    """小年报：指定年份的统计聚合，默认取当前年。

    除了基础计数，还给几项"留得住人"的：连续记录天数、最活跃的月份与星期、
    最常记的类型、心情 Top、年度关键词、这一年收到的赞与评论。

    2.6.0 性能段 P3：revision 键控缓存——键含用户/年份；计算体在
    _yearbook_compute，与缓存前逐字对等（护栏 tests/test_rev_cache_260.py）。
    """
    with connect() as c:
        space = db.setting(c, 'space')
    tz = ZoneInfo((space or {}).get('timezone', 'Asia/Shanghai'))
    current_year = dt.datetime.now(tz).year
    y = year or current_year
    return rev_cache.cached(
        ('yearbook', user['id'], y),
        lambda: _yearbook_compute(user['id'], y, tz, current_year))


def _yearbook_compute(user_id: str, y: int, tz, current_year: int) -> dict:
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        # 先按可见性过滤、再批量取关联数据：逐行 serialize 会让每条记录各查 4 次，
        # 年报这类全表扫的场景是 O(4N) 次查询。serialize_many 按 300 条分批，O(N/300)。
        candidates = [r for r in c.execute('SELECT * FROM records ORDER BY created')
                      if db.visible_record(c, r, user_id, hidden_albums) and r['kind'] not in {'chat', 'album'}]
        rows = serialize_many(c, candidates, user_id)
        like_count = dict(c.execute('SELECT record_id, count(*) FROM likes GROUP BY record_id').fetchall())
        comment_count = dict(c.execute('SELECT record_id, count(*) FROM comments GROUP BY record_id').fetchall())

    # 按"这条记录属于哪天"归年：优先 body.date（用户填的事发日），没有就用创建时间
    in_year = []
    for r in rows:
        # 传照片专属动态只进相册：年报统计不捞回（2.4.2 album_only 口径对齐，
        # 与 /api/on-this-day main.py 同规则；否则 total/photos 会混入专属照片）
        if r['kind'] == 'post' and r['body'].get('album_only'):
            continue
        day = (r['body'].get('date') or '')[:10]
        if not day:
            try:
                day = dt.datetime.fromtimestamp(r['created'], tz).strftime('%Y-%m-%d')
            except (TypeError, ValueError, OSError):
                day = ''
        if day[:4] == str(y):
            r['_day'] = day
            in_year.append(r)

    by_kind, by_month, by_weekday, moods = {}, {}, {}, {}
    photos = 0
    for r in in_year:
        by_kind[r['kind']] = by_kind.get(r['kind'], 0) + 1
        by_month[r['_day'][5:7]] = by_month.get(r['_day'][5:7], 0) + 1
        try:
            weekday = dt.date.fromisoformat(r['_day']).weekday()
        except ValueError:
            weekday = None
        if weekday is not None:
            by_weekday[weekday] = by_weekday.get(weekday, 0) + 1
        if r['kind'] == 'mood':
            emoji = r['body'].get('emoji') or '☀️'
            moods[emoji] = moods.get(emoji, 0) + 1
        photos += len([m for m in r.get('media', []) if (m.get('mime') or '').startswith('image/')])

    days = sorted({r['_day'] for r in in_year if r['_day']})
    streak = run = 0
    prev = None
    for day in days:
        try:
            run = run + 1 if prev and (dt.date.fromisoformat(day) - dt.date.fromisoformat(prev)).days == 1 else 1
        except ValueError:
            run = 1
        streak = max(streak, run)
        prev = day

    def top(counter, limit=1):
        return sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))[:limit]

    best_month = top(by_month)
    best_weekday = top(by_weekday)
    top_kind = top(by_kind)
    return {'year': y, 'is_current': y == current_year,
            'total': len(in_year), 'by_kind': by_kind, 'photos': photos,
            'moods': sum(1 for r in in_year if r['kind'] == 'mood'),
            # 2.4.3 四格「天心情」：今年有 mood 记录的去重天数（App 端 records
            # 列表 limit=1000 无法证明拉全，口径单一事实源放在这里算）
            'mood_days': len({r['_day'] for r in in_year
                              if r['kind'] == 'mood' and r['_day']}),
            'wishes_done': sum(1 for r in in_year if r['kind'] == 'wish' and r['body'].get('done')),
            'anniversaries': sum(1 for r in in_year if r['kind'] == 'anniversary'),
            'active_days': len(days), 'streak': streak,
            'best_month': {'month': int(best_month[0][0]), 'count': best_month[0][1]} if best_month else None,
            'best_weekday': {'weekday': best_weekday[0][0], 'count': best_weekday[0][1]} if best_weekday else None,
            'top_kind': {'kind': top_kind[0][0], 'count': top_kind[0][1]} if top_kind else None,
            'mood_top': [{'emoji': e, 'n': n} for e, n in top(moods, 3)],
            'words': _year_words([(r['body'].get('title') or '') + ' ' + (r['body'].get('content') or '')
                                  for r in in_year]),
            'interactions': sum(like_count.get(r['id'], 0) + comment_count.get(r['id'], 0) for r in in_year)}


@app.get('/api/calendar')
def calendar(month: str = '', user=Depends(current_user)):
    """共同年历：某月每天的心情/纪念日/打卡/动态聚合。

    2.6.0 性能段 P3：revision 键控缓存——键含用户/月份（计算体 _calendar_compute）。
    """
    if not re.fullmatch(r'\d{4}-\d{2}', month):
        with connect() as c:
            space = db.setting(c, 'space')
        month = dt.datetime.now(ZoneInfo((space or {}).get('timezone', 'Asia/Shanghai'))).strftime('%Y-%m')
    return rev_cache.cached(
        ('calendar', user['id'], month),
        lambda: _calendar_compute(user['id'], month))


def _calendar_compute(user_id: str, month: str) -> dict:
    year, mon = int(month[:4]), int(month[5:7])
    first, last = dt.date(year, mon, 1), (dt.date(year, mon + 1, 1) if mon < 12 else dt.date(year + 1, 1, 1))
    days = {}
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        candidates = [r for r in c.execute('SELECT * FROM records') if db.visible_record(c, r, user_id, hidden_albums)]
        rows = serialize_many(c, candidates, user_id)
    for r in rows:
        if r['kind'] == 'mood' and (r['body'].get('date') or '').startswith(month):
            days.setdefault(r['body']['date'][8:10], {}).setdefault('moods', []).append(
                {'author': r['author'], 'emoji': r['body'].get('emoji', '☀️')})
        elif r['kind'] == 'post' and (r['body'].get('date') or '').startswith(month):
            # 传照片专属动态只进相册：月历 dashboard 的动态点不呈现（2.4.2）
            if r['body'].get('album_only'):
                continue
            days.setdefault(r['body']['date'][8:10], {}).setdefault('posts', []).append(
                {'id': r['id'], 'title': r['body'].get('title') or (r['body'].get('content') or '')[:40]})
        elif r['kind'] == 'anniversary':
            due = None
            body = r['body']
            if body.get('annual') == 'lunar':
                try:
                    from . import lunar_compat
                    base = dt.date.fromisoformat(body['date'])
                    lunar = lunar_compat.from_solar(base)
                    for y in (year, year + 1):
                        candidate = lunar_compat.anniversary(lunar, y)
                        if candidate is not None and first <= candidate <= last:
                            due = candidate
                            break
                except Exception:
                    due = None
            elif body.get('annual', True):
                try:
                    candidate = dt.date.fromisoformat(body['date']).replace(year=year)
                    due = candidate if candidate >= first else candidate.replace(year=year + 1)
                except ValueError:
                    due = None
            else:
                due = dt.date.fromisoformat(body['date']) if body.get('date') else None
            if due and first <= due <= last:
                days.setdefault(f'{due.day:02d}', {}).setdefault('anniversaries', []).append(
                    {'id': r['id'], 'title': body.get('title', '纪念日')})
    for r in rows:
        if r['kind'] == 'habit':
            for check in r.get('checks', []):
                if check['day'].startswith(month):
                    days.setdefault(check['day'][8:10], {}).setdefault('checks', []).append({'author': check['author']})
    return {'month': month, 'days': {k: v for k, v in sorted(days.items())}}


@app.get('/api/memories')
def shared_memories(response: Response, month: str = '', day: str = '', before: str = '',
                    offset: int = 0, place: str = '', user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    return memories.page(user['id'], month, day, before, offset, place)


@app.get('/api/memories/stories')
def memory_stories(response: Response, month: str = '', place: str = '', user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    return memories.page(user['id'], month=month, place=place, stories=True)


@app.get('/api/memories/annual')
def annual_memories(response: Response, year: int | None = None, user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    return memories.page(user['id'], year=year if year is not None else 0)


@app.get('/api/on-this-day')
def on_this_day(user=Depends(current_user)):
    """历史上的今天：返回今天月-日匹配的所有可见记录，按年份分组。

    2.6.0 性能段 P3：revision 键控缓存——键含用户与今天月日/年份
    （is_today 随天变，revision 不变也得换键）。计算体 _on_this_day_compute。
    """
    with connect() as c:
        space = db.setting(c, 'space')
    tz_name = (space or {}).get('timezone', 'Asia/Shanghai')
    now_local = dt.datetime.now(ZoneInfo(tz_name))
    today_md = now_local.strftime('-%m-%d')
    today_year = now_local.year
    return rev_cache.cached(
        ('on-this-day', user['id'], today_md, today_year),
        lambda: _on_this_day_compute(user['id'], today_md, today_year))


def _on_this_day_compute(user_id: str, today_md: str, today_year: int) -> list:
    with connect() as c:
        hidden_albums = db.other_personal_album_ids(c, user_id)
        candidates = [r for r in c.execute('SELECT * FROM records ORDER BY created')
                      if db.visible_record(c, r, user_id, hidden_albums) and r['kind'] not in {'chat', 'album'}]
        rows = serialize_many(c, candidates, user_id)
    groups = {}
    for r in rows:
        # 传照片专属动态只进相册：历史上的今天不呈现（2.4.2）
        if r['kind'] == 'post' and r['body'].get('album_only'):
            continue
        date = (r['body'].get('date') or '')[:10]
        if date.endswith(today_md):
            groups.setdefault(int(date[:4]), []).append(r)
    return [{'year': y, 'is_today': y == today_year, 'items': groups[y]}
            for y in sorted(groups.keys(), reverse=True)]


class BrowserPushInput(BaseModel):
    endpoint: str = Field(min_length=1, max_length=4096)
    keys: dict[str, str]


class BrowserPushEndpoint(BaseModel):
    endpoint: str = Field(min_length=1, max_length=4096)


@app.post('/api/native-push/test')
def test_native_push(user=Depends(current_user)):
    if not ntfy_enabled():
        raise HTTPException(503, '内置 ntfy 系统推送已停用，通知由第三方渠道与浏览器 Web Push 承担')
    with connect() as c:
        topic = db.ensure_push_topic(c, user['id'])
        nid = uid()
        timestamp = now()
        c.execute('INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)',
                  (nid, user['id'], 'test', '后台推送测试', None, timestamp, None))
        c.execute('INSERT INTO push_outbox(id,notice_id,user_id,topic,title,next_at) VALUES (?,?,?,?,?,?)',
                  (uid(), nid, user['id'], topic, '后台推送测试', timestamp))
    nudge_worker()
    return {'ok': True}


@app.get('/api/webpush')
def webpush_status(user=Depends(current_user)):
    with connect() as c:
        count = c.execute('SELECT count(*) FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchone()[0]
    return {'public_key': webpush_service.public_key(), 'devices': count}


@app.put('/api/webpush/subscription')
def save_webpush_subscription(body: BrowserPushInput, user=Depends(current_user)):
    try:
        subscription = webpush_service.validate_subscription(body.model_dump())
    except ValueError as exc:
        raise HTTPException(422, str(exc)) from exc
    endpoint_digest = webpush_service.endpoint_hash(subscription['endpoint'])
    sealed = webpush_service.seal_subscription(subscription)
    with connect() as c:
        old = c.execute('SELECT id,user_id FROM webpush_subscriptions WHERE endpoint_hash=?', (endpoint_digest,)).fetchone()
        if old and old['user_id'] != user['id']:
            # A browser endpoint belongs to one signed-in account at a time.
            c.execute('DELETE FROM webpush_subscriptions WHERE id=?', (old['id'],))
            old = None
        if old:
            c.execute('UPDATE webpush_subscriptions SET payload=?,updated=? WHERE id=?',
                      (sealed, now(), old['id']))
        else:
            c.execute('INSERT INTO webpush_subscriptions(id,user_id,endpoint_hash,payload,created,updated) VALUES (?,?,?,?,?,?)',
                      (uid(), user['id'], endpoint_digest, sealed, now(), now()))
        count = c.execute('SELECT count(*) FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchone()[0]
    return {'ok': True, 'devices': count}


@app.post('/api/webpush/unsubscribe')
def remove_webpush_subscription(body: BrowserPushEndpoint, user=Depends(current_user)):
    endpoint_digest = webpush_service.endpoint_hash(body.endpoint)
    with connect() as c:
        c.execute('DELETE FROM webpush_subscriptions WHERE user_id=? AND endpoint_hash=?',
                  (user['id'], endpoint_digest))
        count = c.execute('SELECT count(*) FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchone()[0]
    return {'ok': True, 'devices': count}


@app.post('/api/webpush/test')
def test_webpush(user=Depends(current_user)):
    with connect() as c:
        subscriptions = c.execute('SELECT id FROM webpush_subscriptions WHERE user_id=?', (user['id'],)).fetchall()
        if not subscriptions:
            raise HTTPException(409, '请先在当前设备开启浏览器通知')
        nid = uid()
        c.execute('INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)',
                  (nid, user['id'], 'test', '恋爱空间测试通知', None, now(), None))
        for subscription in subscriptions:
            c.execute('INSERT INTO webpush_outbox(id,notice_id,subscription_id,user_id,next_at) VALUES (?,?,?,?,?)',
                      (uid(), nid, subscription['id'], user['id'], now()))
    nudge_worker()
    return {'ok': True}


CHANNEL_KINDS = {'smtp', 'bark', 'serverchan', 'pushplus', 'wecom', 'webhook', 'telegram', 'dingtalk', 'feishu', 'ntfy'}
EVENTS = {'chat', 'comment', 'note', 'activity', 'anniversary', 'wish', 'surprise', 'habit',
          'backup', 'storage', 'system', 'period', 'peer_alert'}


class ChannelInput(BaseModel):
    kind: str
    name: str = Field(min_length=1, max_length=60)
    config: dict = Field(default_factory=dict)
    events: list[str] = Field(default_factory=lambda: ['chat', 'comment', 'anniversary', 'surprise'])
    enabled: bool = True
    quiet_start: int = Field(default=22, ge=0, le=23)
    quiet_end: int = Field(default=8, ge=0, le=23)
    interval: int = Field(default=300, ge=0, le=86400)


@app.get('/api/channels')
def channels(user=Depends(current_user)):
    with connect() as c:
        result = []
        for row in c.execute('SELECT * FROM channels WHERE owner=?', (user['id'],)):
            item = dict(row)
            item.pop('config')
            item['events'] = json.loads(item['events'])
            result.append(item)
    return result


@app.post('/api/channels')
def add_channel(body: ChannelInput, user=Depends(current_user)):
    from .notifications import validate_config
    if body.kind not in CHANNEL_KINDS or not set(body.events).issubset(EVENTS):
        raise HTTPException(422, '通知类型不正确')
    try:
        validate_config(body.kind, body.config)
    except ValueError as e:
        raise HTTPException(422, str(e))
    with connect() as c:
        cid = uid()
        c.execute('INSERT INTO channels VALUES (?,?,?,?,?,?,?,?,?,?)',
                  (cid, user['id'], body.kind, body.name, cipher(PURPOSE_CHANNEL_CONFIG).encrypt(dumps(body.config).encode()).decode(),
                   dumps(body.events), body.enabled, body.quiet_start, body.quiet_end, body.interval))
    return {'id': cid}


@app.delete('/api/channels/{cid}')
def delete_channel(cid: str, user=Depends(current_user)):
    with connect() as c:
        c.execute('DELETE FROM channels WHERE id=? AND owner=?', (cid, user['id']))
    return {'ok': True}


@app.post('/api/channels/{cid}/test')
def test_channel(cid: str, user=Depends(current_user)):
    with connect() as c:
        channel = c.execute('SELECT * FROM channels WHERE id=? AND owner=?', (cid, user['id'])).fetchone()
        if not channel:
            raise HTTPException(404, '渠道不存在')
        nid = uid()
        c.execute('INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)', (nid, user['id'], 'test', '恋爱空间测试通知', None, now(), None))
        c.execute('INSERT INTO deliveries(id,notice_id,channel_id,next_at) VALUES (?,?,?,?)', (uid(), nid, cid, now()))
    nudge_worker()
    return {'ok': True}


@app.get('/api/deliveries')
def deliveries(user=Depends(current_user)):
    with connect() as c:
        return [dict(r) for r in c.execute('''SELECT d.id,d.status,d.attempts,d.error,d.sent_at,n.title,c.name
          FROM deliveries d JOIN channels c ON c.id=d.channel_id JOIN notices n ON n.id=d.notice_id
          WHERE c.owner=? ORDER BY n.created DESC LIMIT 100''', (user['id'],))]


@app.post('/api/deliveries/{did}/retry')
def retry_delivery(did: str, user=Depends(current_user)):
    with connect() as c:
        c.execute("UPDATE deliveries SET status='pending',attempts=0,next_at=?,error=NULL WHERE id=? AND status='failed' AND channel_id IN (SELECT id FROM channels WHERE owner=?)", (now(), did, user['id']))
    return {'ok': True}


@app.get('/api/export')
def export(request: Request, user=Depends(current_user)):
    # 导出要打包全部可见记录与附件，比普通请求重得多，别让它被当成廉价接口反复打
    rate_limit(request, 'export', 10, 300)
    from .backups import user_export
    path = user_export(user['id'])
    from starlette.background import BackgroundTask
    return FileResponse(path, filename='我们的回忆.zip', media_type='application/zip', background=BackgroundTask(path.unlink, missing_ok=True))


@app.get('/api/export/markdown')
def export_markdown(request: Request, user=Depends(current_user)):
    """导出 Markdown 知识库（"恋爱第二大脑"）。与 JSON 导出共用限流档位。"""
    rate_limit(request, 'export', 10, 300)
    from .markdown_export import build_markdown_archive
    path = build_markdown_archive(user['id'])
    from starlette.background import BackgroundTask
    stamp = __import__('datetime').datetime.now().strftime('%Y%m%d')
    return FileResponse(path, filename=f'恋爱空间-第二大脑-{stamp}.zip',
                        media_type='application/zip', background=BackgroundTask(path.unlink, missing_ok=True))


@app.get('/api/export/ics')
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
    tz = ZoneInfo((space or {}).get('timezone', 'Asia/Shanghai'))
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


@app.post('/api/backups')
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


@app.post('/api/music-drop/scan')
def music_drop_scan(user=Depends(current_user)):
    """手动扫投放夹（2.4.12 条目四）：登录态任一方可调。"""
    from .music_drop import scan_once
    try:
        return scan_once()
    except Exception:
        logging.getLogger('love').exception('手动投放夹扫描失败')
        raise HTTPException(500, '扫描失败，请检查投放文件夹权限')


@app.get('/api/storage')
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
    backups_size = sum(p.stat().st_size for p in (db.DATA / 'backups').glob('*.zip')) if (db.DATA / 'backups').is_dir() else 0
    with connect() as c:
        record_count = c.execute('SELECT count(*) FROM records WHERE deleted IS NULL').fetchone()[0] + period.count_active()
        media_count = c.execute('SELECT count(*) FROM media').fetchone()[0]
    return {'total': sum(by_kind.values()) + db_size + wal_size + pdb_size + pwal_size + backups_size,
            'media_by_kind': by_kind, 'media_by_zone': by_zone,
            'partial_uploads': _partial_usage(),
            'media_by_month': dict(sorted(by_month.items())[-12:]),
            'db': db_size + wal_size + pdb_size + pwal_size, 'backups': backups_size,
            'disk_free': usage.free, 'disk_total': usage.total,
            'record_count': record_count, 'media_count': media_count}


@app.get('/api/backups')
def backups(user=Depends(current_user)):
    if not user['admin']:
        raise HTTPException(403, '需要管理员账号')
    return [{'name': p.name, 'size': p.stat().st_size, 'created': p.stat().st_mtime,
             'encrypted': p.suffix == '.enc'}
            for p in sorted((db.DATA / 'backups').glob('backup-*'), reverse=True)]


@app.get('/api/backups/{name}')
def download_backup(name: str, user=Depends(current_user)):
    if not user['admin'] or not re.fullmatch(r'backup-[\w-]+\.zip(\.enc)?', name):
        raise HTTPException(403, '无权访问')
    path = db.DATA / 'backups' / name
    if not path.is_file():
        raise HTTPException(404, '备份不存在')
    return FileResponse(path, filename=name, media_type='application/zip')


# ── 聊天记录导入（微信 / QQ / 抖音）──────────────────────────

IMPORT_PLATFORMS = {'auto', 'wechat', 'qq', 'douyin'}


def read_import_file(file: UploadFile) -> bytes:
    limit = int(os.getenv('MAX_IMPORT_MB', '50')) * 1024 * 1024
    raw = file.file.read(limit + 1)
    if not raw:
        raise HTTPException(422, '文件为空')
    if len(raw) > limit:
        raise HTTPException(413, f'文件超过 {limit // 1024 // 1024}MB，请拆分后导入')
    return raw


def parse_import_file(filename, raw):
    """统一入口：zip 走带媒体解析，其余走文本解析。返回 (messages, title_hint)。"""
    if (filename or '').lower().endswith('.zip'):
        return importers.parse_zip(raw)
    return importers.parse_file(filename, raw)


def parse_import_or_fail(filename, raw):
    """解析导入文件：已知的约束违规直接给用户可操作提示，其余记录日志后给通用提示。

    不要在这里用  except Exception: 一律吞掉  ——  那样用户永远只能看到一句
    「无法识别」，而真实原因（ZIP 损坏 / 条目超限 / 编码异常）只存在于服务器的记忆里。
    """
    generic = '无法识别这个文件，请确认是微信、QQ 或抖音导出的 txt / csv / json / zip'
    try:
        return parse_import_file(filename, raw)
    except HTTPException:
        raise
    except ValueError as exc:
        message = str(exc).strip()
        if message.startswith('ZIP '):
            raise HTTPException(422, message + '，请拆分或压缩后再导入')
        raise HTTPException(422, generic)
    except zipfile.BadZipFile:
        raise HTTPException(422, 'ZIP 文件已损坏，或实际上不是压缩包，请重新导出后再试')
    except Exception:
        logging.getLogger('love.space').exception('聊天记录解析失败：%s', filename)
        raise HTTPException(422, generic)


def save_import_media(user_id, name, data: bytes):
    """把导入 zip 里的图片保存为正式媒体文件（attached=1，避免被孤儿清理）。"""
    suffix = Path(name).suffix.lower()
    mime_map = {'.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
                '.gif': 'image/gif', '.webp': 'image/webp', '.bmp': 'image/bmp'}
    mime = mime_map.get(suffix)
    if not mime:
        return None
    from PIL import Image as PILImage
    try:
        with PILImage.open(io.BytesIO(data)) as im:
            im.verify()
    except Exception:
        return None
    mid = uid()
    folder = db.media_dir('chat', mime, now())   # 导入聊天媒体定区 chat
    folder.mkdir(parents=True, exist_ok=True)
    (folder / (mid + suffix)).write_bytes(data)
    with connect() as c:
        c.execute('INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone) VALUES (?,?,?,?,?,?,?,?,?)',
                  (mid, user_id, Path(name).name[:200], mime, len(data), suffix, now(), 1, 'chat'))
        # 共享 revision 不用在这里推：imports 的 INSERT 触发器已经推过了
        # （见 db.py 的 revision_imports_insert），对端会收到 refresh 并拉到这些图
    return mid


@app.post('/api/imports/preview')
def import_preview(request: Request, file: UploadFile = File(...), user=Depends(current_user)):
    rate_limit(request, 'import', 30, 300)
    raw = read_import_file(file)
    messages, title_hint = parse_import_or_fail(file.filename, raw)
    if not messages:
        raise HTTPException(422, '没有解析到聊天记录，请确认文件里是微信、QQ 或抖音导出的对话内容')
    summary = importers.summarize(messages)
    media_count = sum(1 for m in messages if m.get('media_bytes'))
    sample = [{k: v for k, v in m.items() if not k.endswith('_bytes')} for m in messages[:5]]
    return {**summary, 'title_hint': title_hint, 'sample': sample, 'media_count': media_count}


@app.post('/api/imports')
def import_create(request: Request, file: UploadFile = File(...), platform: str = Form('auto'),
                  title: str = Form(''), me: str = Form(''), user=Depends(current_user)):
    rate_limit(request, 'import', 30, 300)
    platform = platform.strip().lower()
    if platform not in IMPORT_PLATFORMS:
        raise HTTPException(422, '不支持的平台')
    raw = read_import_file(file)
    messages, title_hint = parse_import_or_fail(file.filename, raw)
    if not messages:
        raise HTTPException(422, '没有解析到聊天记录，请确认文件里是微信、QQ 或抖音导出的对话内容')
    media_count = 0
    for m in messages:
        data = m.pop('media_bytes', None)
        if data is None:
            continue
        mid = save_import_media(user['id'], m.get('media_name', 'image.jpg'), data)
        if mid:
            m['media_id'] = mid
            media_count += 1
    summary = importers.summarize(messages)
    if platform == 'auto':
        platform = 'wechat'  # 自动识别时按微信样式展示
    title = (title.strip() or title_hint or (file.filename or '聊天记录').rsplit('.', 1)[0])[:60]
    me = me.strip()[:50]
    iid = uid()
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        # 消息按日分组须用空间时区：容器系统时区多为 UTC，直接 fromtimestamp 会把
        # 中国用户晚上 8 点前的消息归到前一天
        tz = ZoneInfo((db.setting(c, 'space') or {}).get('timezone', 'Asia/Shanghai'))
        c.execute('INSERT INTO imports VALUES (?,?,?,?,?,?,?,?,?,?)',
                  (iid, platform, title, user['id'], dumps(summary['participants']), me,
                   summary['count'], summary['start_at'], summary['end_at'], now()))
        c.executemany('INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id) VALUES (?,?,?,?,?,?,?,?)',
                      [(iid, m['sender'], m['content'], m['kind'], m['sent_at'],
                        dt.datetime.fromtimestamp(m['sent_at'], tz).date().isoformat() if m['sent_at'] else '',
                        1 if me and m['sender'] == me else 0, m.get('media_id', '')) for m in messages])
        # 对方可能正停在别的页面，靠 SSE 只能刷新出数据、说不清发生了什么，
        # 所以额外留一条提醒，让 TA 知道这份记录是谁放进去的
        db.notice(c, 'activity', f'对方导入了一份聊天记录：{title}', actor=user['id'])
    return {'id': iid, 'title': title, 'media_count': media_count, **summary}


def get_import(c, iid):
    """只校验存在性，不校验归属——聊天记录是两人共享的，另一半也必须能打开。

    author 字段保留下来只是用于在列表上显示「由谁导入」。
    """
    row = c.execute('SELECT * FROM imports WHERE id=?', (iid,)).fetchone()
    if not row:
        raise HTTPException(404, '聊天记录不存在')
    return row


@app.get('/api/imports')
def import_list(user=Depends(current_user)):
    """共享列表：不做 author 过滤，两人看到的是同一份。

    「最后一条消息」原来在 Python 里逐行查，有多少个导入批次就多打多少次库；
    现在交给相关子查询，走 import_messages(import_id, id) 索引，一次往返取全。
    """
    with connect() as c:
        return [dict(r) for r in c.execute(
            "SELECT i.*, COALESCE((SELECT m.content FROM import_messages m "
            "WHERE m.import_id=i.id ORDER BY m.id DESC LIMIT 1), '') AS last "
            "FROM imports i ORDER BY i.created DESC")]


@app.get('/api/imports/{iid}/messages')
def import_messages(iid: str, cursor: int = 0, direction: str = 'before', limit: int = 100,
                    q: str = '', day: str = '', user=Depends(current_user)):
    limit = min(max(limit, 1), 500)
    with connect() as c:
        get_import(c, iid)
        filters, params = ['import_id=?'], [iid]
        if q:
            filters.append('content LIKE ?')
            params.append(f'%{q[:100]}%')
        if day and re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
            filters.append('day=?')
            params.append(day)
        where = ' AND '.join(filters)
        if direction == 'after':
            rows = c.execute(f'SELECT * FROM import_messages WHERE {where} AND id>? ORDER BY id LIMIT ?',
                             (*params, cursor, limit + 1)).fetchall()
        elif cursor:
            rows = c.execute(f'SELECT * FROM import_messages WHERE {where} AND id<? ORDER BY id DESC LIMIT ?',
                             (*params, cursor, limit + 1)).fetchall()
            rows.reverse()
        else:
            rows = c.execute(f'SELECT * FROM import_messages WHERE {where} ORDER BY id DESC LIMIT ?',
                             (*params, limit + 1)).fetchall()
            rows.reverse()
        total = c.execute(f'SELECT count(*) FROM import_messages WHERE {where}', params).fetchone()[0]
    has_more = len(rows) > limit
    rows = rows[:limit]
    return {'messages': [dict(r) for r in rows], 'total': total, 'has_more': has_more,
            'earliest': rows[0]['id'] if rows else None, 'latest': rows[-1]['id'] if rows else None}


@app.delete('/api/imports/{iid}')
def import_delete(iid: str, user=Depends(current_user)):
    """两人共享同一份聊天记录，所以不区分是谁导入的——谁都能删。

    消息行靠 import_messages.import_id 的外键 ON DELETE CASCADE 一起清掉。
    zip 里带进来的图片会留着：它们在 media 表里是 attached=1，删掉会让对方
    刚看过的图突然 404，而孤儿清理任务也不会动它们，代价只是一点磁盘。
    """
    with connect() as c:
        get_import(c, iid)
        c.execute('DELETE FROM imports WHERE id=?', (iid,))
    return {'ok': True}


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
