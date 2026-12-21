"""入口请求校验及响应策略。由 main 按原有顺序注册，不依赖应用实例。"""
import os
from urllib.parse import urlparse

from fastapi.responses import JSONResponse, RedirectResponse

from .config import route_origins
from .request_context import ProxyDenied, access


def ntfy_server_url():
    configured = os.getenv('NTFY_SERVER', 'https://ntfy.350921.xyz').rstrip('/')
    try:
        parsed = urlparse(configured)
        if parsed.scheme == 'https' and parsed.hostname and not parsed.username and not parsed.password and parsed.port in (None, 443):
            return configured
    except ValueError:
        pass
    return 'https://ntfy.350921.xyz'


async def protection(request, call_next):
    public_url = os.getenv('PUBLIC_URL', '').rstrip('/')
    try:
        ctx = access(request)
        # 在进入下游处理和任何外部请求之前去除代理专用凭据。
        if 'x-love-proxy-token' in request.headers:
            raw = request.scope['headers']
            raw[:] = [(k, v) for k, v in raw if k.lower() != b'x-love-proxy-token']
        origins = request.headers.getlist('origin')
        valid_origin = not origins or (len(origins) == 1 and ctx.allows_origin(origins[0]))
    except ProxyDenied:
        return JSONResponse({'detail': '代理认证失败'}, status_code=403, headers={'Cache-Control': 'no-store'})
    except ValueError:
        return JSONResponse({'detail': '请求头或代理配置无效'}, status_code=400)
    if not ctx.https and not ctx.lan_http and request.scope['path'] != '/health':
        if public_url.startswith('https://') and request.method in {'GET', 'HEAD'}:
            suffix = request.url.path + (('?' + request.url.query) if request.url.query else '')
            return RedirectResponse(public_url + suffix, status_code=308)
        return JSONResponse({'detail': '请通过 HTTPS 域名访问恋爱空间'}, status_code=403)
    if request.method in {'POST', 'PUT', 'PATCH', 'DELETE'}:
        # /api/proxy 由内置图库的「AI 合成台」调用，那份第三方前端不认识我们自加的
        # X-Love-Space 头；该端点自身要求登录 + 公网目标校验（跨站 JSON POST 会先被
        # CORS 预检拦下，拿不到响应），所以这里不靠这个头给它做防护。
        if request.headers.get('X-Love-Space') != '1' and request.url.path != '/api/proxy':
            return JSONResponse({'detail': '请求校验失败，请刷新页面'}, status_code=403)
        if not valid_origin:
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
    if ctx.https:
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
