"""恋爱空间 · Web 3.9.2 全功能同步端到端回归（双账号 + 截图 + 性能 + PWA 升级与退出清理）"""
import io
import json
import os
import sys
import time
from pathlib import Path

import httpx
from PIL import Image

ORIGIN = os.getenv('E2E_ORIGIN', 'http://127.0.0.1:8323')
PASSWORD = 'love-space-e2e-123'
HEADERS = {'X-Love-Space': '1'}
OUT = Path('test-results/parity-392')

_results = []


def check(passed, label, detail=''):
    _results.append((bool(passed), label))
    print(f"{'PASS' if passed else 'FAIL'}  {label}" + (f'  {detail}' if detail else ''), flush=True)


def wait_ready(timeout=45):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if httpx.get(ORIGIN + '/api/status', timeout=2).status_code == 200:
                return True
        except httpx.HTTPError:
            pass
        time.sleep(0.5)
    return False


def session_cookie(client, resp):
    val = resp.cookies.get('love_session') or client.cookies.get('love_session')
    if not val:
        raise RuntimeError('missing love_session cookie')
    return {'name': 'love_session', 'value': val, 'domain': '127.0.0.1', 'path': '/'}


def launch_browser(pw):
    from playwright.sync_api import Error as BrowserError
    for ch in (None, 'msedge', 'chrome'):
        try:
            return pw.chromium.launch(channel=ch)
        except BrowserError:
            if ch == 'chrome':
                raise


def run():
    from playwright.sync_api import sync_playwright
    OUT.mkdir(parents=True, exist_ok=True)
    page_errors, console_errors = [], []
    metrics = {}

    with httpx.Client(base_url=ORIGIN, headers=HEADERS, timeout=30) as a:
        r = a.post('/api/setup', json={'username': 'p392a', 'password': PASSWORD, 'name': '小兔'})
        r.raise_for_status()
        cookie_a = session_cookie(a, r)
        invite = a.post('/api/invite').json()['token']

        with httpx.Client(base_url=ORIGIN, headers=HEADERS, timeout=30) as b:
            r2 = b.post('/api/join', json={'username': 'p392b', 'password': PASSWORD, 'name': '小熊', 'token': invite})
            r2.raise_for_status()
            cookie_b = session_cookie(b, r2)

            # ---- API 双账号安全与业务契约验证 ----
            # 1. 报备：A 发送主动报备 -> A 自己回应返回 400 -> B 回应成功 -> A 停用后上报位置返回 422
            rep = a.post('/api/peer/report', json={'scene': 'home', 'summary': '到家了', 'note': '煮好汤啦', 'client_id': 'rep-392-1'})
            check(rep.status_code == 200, 'A 发送主动报备 200')
            ev_id = rep.json()['event']['id']
            own_ack = a.post(f'/api/peer/events/{ev_id}/ack', json={'emoji': '❤️'})
            check(own_ack.status_code == 400, 'A 不能回应自己的报备 (400)', f'status={own_ack.status_code}')
            b_ack = b.post(f'/api/peer/events/{ev_id}/ack', json={'emoji': '❤️'})
            check(b_ack.status_code == 200 and (b_ack.json()['event'].get('ack') or {}).get('emoji') == '❤️', 'B 回应 A 报备成功', str(b_ack.json().get('event', {}).get('ack')))

            # 2. 相册锁：A 设置 personal 密码并建私密相册，B 访问被服务端彻底隔离
            pw_set = a.post('/api/album-lock/password', json={'scope': 'personal', 'password': '1234'})
            check(pw_set.status_code == 200, 'A 设置个人相册锁密码')
            alb = a.post('/api/records', json={'kind': 'album', 'body': {'title': '小兔私密', 'lock_mode': 'personal'}, 'client_id': 'alb-p-1'})
            check(alb.status_code == 200, 'A 创建个人加密相册')
            aid = alb.json()['id']
            buf = io.BytesIO()
            Image.new('RGB', (80, 80), (240, 180, 190)).save(buf, 'PNG')
            mid = a.post('/api/media', files={'file': ('secret.png', buf.getvalue(), 'image/png')}).json()['id']
            a.post('/api/records', json={'kind': 'post', 'body': {'content': '私密图', 'album': aid, 'media': [mid]}, 'client_id': 'p-sec-1'})
            b_photos = b.get(f'/api/photos?album={aid}')
            check(b_photos.status_code == 200 and b_photos.json() == [], 'B 访问 A 个人加密相册返回空列表')
            v_bad = a.post('/api/album-lock/verify', json={'scope': 'personal', 'password': '9999'})
            v_ok = a.post('/api/album-lock/verify', json={'scope': 'personal', 'password': '1234'})
            check(v_bad.json().get('ok') is False and v_ok.json().get('ok') is True, '相册锁错密拒绝且正密通过')

            # 3. 旅记：创建 + 乐观锁 409 校验
            trip_body = {'title': '青岛看海', 'date': '2026-12-28', 'days': 3, 'budget': 200000, 'revision': 0, 'entries': [{'uid': 'stop01', 'type': 'stop', 'name': '栈桥', 'day': 1, 'time': '09:30', 'note': '喂海鸥', 'done': False, 'photo': '', 'lat': 36.061, 'lng': 120.313, 'cents': 0}], 'media': []}
            tr = a.post('/api/records', json={'kind': 'trip', 'body': trip_body, 'client_id': 'trip-392-1'})
            check(tr.status_code == 200, 'A 创建双人旅记', f'status={tr.status_code}')
            tid = tr.json()['id']
            stale_put = b.put(f'/api/records/{tid}', json={'kind': 'trip', 'body': {**trip_body, 'revision': 0, 'title': '过期覆盖'}})
            check(stale_put.status_code == 409, '旅记乐观锁过期修订被 409 拦截')

            # 4. 个人心愿：A 创建加密心愿 -> B 错密拒 -> 正密解锁
            pwish = a.post('/api/personal-wishes', json={'title': '明年想去的岛', 'content': '想去冲绳看海', 'password': '654321', 'client_id': 'pw-392-1'})
            check(pwish.status_code == 200, 'A 创建个人加密心愿')
            wid = pwish.json()['id']
            bad_u = b.post(f'/api/personal-wishes/{wid}/unlock', json={'password': '000000'})
            ok_u = b.post(f'/api/personal-wishes/{wid}/unlock', json={'password': '654321'})
            check(bad_u.status_code in (400, 403, 422) and ok_u.status_code == 200 and '冲绳' in ok_u.json()['content'], '个人心愿错密拒且正密解锁')

            # 5. 自动记账解析接口
            lp = a.post('/api/ledger/parse', json={'text': '您在星巴克消费 38.50 元'})
            check(lp.status_code == 200 and float(lp.json().get('amount') or 0) == 38.5, '自动记账文本解析正确', str(lp.json()))

            # 6. 一起看房间同步
            ws_a = a.put('/api/watch', json={'source_type': 'media', 'media': mid, 'title': '同步测试片', 'position': 12.5, 'playing': False})
            ws_b = b.get('/api/watch')
            check(ws_a.status_code == 200 and ws_b.json().get('title') == '同步测试片', '一起看状态双端同步')

            # 7. 非管理员 B 直调 /api/storage 被 403 拒绝
            check(b.get('/api/storage').status_code == 403, '非管理员访问 /api/storage 被 403 拦截')

            # ---- Playwright 浏览器全流程实测 + 截图 + 性能 + PWA ----
            with sync_playwright() as pw:
                browser = launch_browser(pw)
                try:
                    # 手机端 (390×844) · 管理员 A
                    ctx = browser.new_context(viewport={'width': 390, 'height': 844})
                    ctx.add_cookies([cookie_a])
                    page = ctx.new_page()
                    page.on('pageerror', lambda e: page_errors.append(str(e)))
                    page.on('console', lambda m: console_errors.append(m.text) if m.type == 'error' and not any(s in m.text for s in ('Failed to load resource', 'favicon', 'net::ERR_', 'autonavi')) else None)

                    t0 = time.perf_counter()
                    page.goto(ORIGIN + '/', wait_until='domcontentloaded')
                    page.wait_for_function("() => typeof state !== 'undefined' && state.me && document.querySelector('#page')", timeout=20000)
                    metrics['first_paint_ms'] = round((time.perf_counter() - t0) * 1000, 1)
                    page.wait_for_timeout(600)

                    # 海岸手账截图（手机浅色）
                    page.screenshot(path=str(OUT / 'mobile-home-light.png'))

                    # 性能与壳复用验证
                    metrics['tabs'] = {}
                    for tab in ['timeline', 'albums', 'together', 'personal', 'home']:
                        res = page.evaluate("""async (t) => {
                            const before = document.querySelector('.shell');
                            const s = performance.now();
                            await navigate(t);
                            await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
                            return { ms: +(performance.now() - s).toFixed(1), shellReused: document.querySelector('.shell') === before };
                        }""", tab)
                        metrics['tabs'][tab] = res
                        check(res['shellReused'], f'切到 {tab} 复用壳层 DOM', f"{res['ms']}ms")

                    # 手机端深色模式截图 + 防遮挡断言
                    page.evaluate("() => { localStorage.setItem('love-dark-mode','on'); applyDarkMode(); }")
                    page.wait_for_timeout(200)
                    page.screenshot(path=str(OUT / 'mobile-home-dark.png'))
                    page.evaluate("() => { window.scrollTo(0, 420); }")
                    page.wait_for_timeout(250)
                    overlap_info = page.evaluate("""() => {
                        const tb = document.querySelector('.topbar')?.getBoundingClientRect();
                        const dock = document.querySelector('.sidebar')?.getBoundingClientRect();
                        const edgeTop = document.querySelector('.shell-edge-top')?.getBoundingClientRect();
                        const edgeBot = document.querySelector('.shell-edge-bottom')?.getBoundingClientRect();
                        const bgDock = getComputedStyle(document.querySelector('.sidebar')).backgroundColor;
                        return {
                            tbH: tb?.height || 0,
                            dockH: dock?.height || 0,
                            edgeTopH: edgeTop?.height || 0,
                            edgeBotH: edgeBot?.height || 0,
                            dockTransparent: bgDock === 'rgba(0, 0, 0, 0)' || bgDock === 'transparent',
                            titleVisible: document.querySelector('.topbar-title-pill')?.classList.contains('visible'),
                        };
                    }""")
                    check(overlap_info['dockTransparent'] and overlap_info['tbH'] <= 72, '手机底栏无整条底板且顶栏单行不折行', str(overlap_info))
                    check(overlap_info['edgeTopH'] > 0 and overlap_info['edgeBotH'] > 0 and overlap_info['titleVisible'], '滚动时顶底渐隐遮挡带与折叠标题生效', str(overlap_info))
                    page.evaluate("() => { localStorage.setItem('love-dark-mode','off'); applyDarkMode(); window.scrollTo(0, 0); }")

                    # 快捷记录 6 格抽屉
                    page.click('.dock-handle-row')
                    page.wait_for_timeout(250)
                    check(page.evaluate("() => document.querySelector('.sidebar').classList.contains('drawer-open') && document.querySelectorAll('.composer-tile').length === 6"), '快捷记录 6 格抽屉展开')
                    page.keyboard.press('Escape')
                    page.wait_for_timeout(200)
                    check(page.evaluate("() => !document.querySelector('.sidebar').classList.contains('drawer-open')"), 'Escape 关闭快捷抽屉')

                    # 关键二级路由遍历与截图
                    for label, h, shot in [
                        ('报备中心·今日', '#together/peer-report', 'mobile-peer-today.png'),
                        ('报备中心·轨迹', '#together/peer-report/track', None),
                        ('报备中心·手机', '#together/peer-report/phone', None),
                        ('报备中心·设置', '#together/peer-report/settings', None),
                        ('双人旅记列表', '#together/trips', None),
                        ('双人旅记详情', f'#together/trips/{tid}', 'mobile-trip-detail.png'),
                        ('一起看房间', '#watch', 'mobile-watch.png'),
                        ('选片源', '#watch/browse', None),
                        ('来源管理', '#watch/plugins', None),
                        ('历史上的今天', '#on-this-day', None),
                        ('年度回忆', '#yearbook', None),
                        ('我们的回忆', '#memories', None),
                        ('回忆故事', '#memories/stories', None),
                        ('双人年度回忆', '#memories/annual', None),
                        ('个人角落·心愿', '#personal/personal-wish', None),
                        ('设置主页', '#settings', 'mobile-settings.png'),
                        ('设置·通知', '#settings/notify', None),
                        ('设置·导出', '#settings/export', None),
                        ('账号资料', '#profile', None),
                        ('管理员备份', '#backups', None),
                        ('聊天导入(Web独有)', '#imports', None),
                    ]:
                        before = len(page_errors)
                        page.evaluate('(h) => { location.hash = h; }', h)
                        page.wait_for_timeout(450)
                        ok_route = page.evaluate("() => document.querySelector('#page')?.innerHTML.length > 20") and len(page_errors) == before
                        check(ok_route, f'路由 {label} ({h}) 渲染无报错')
                        if shot:
                            page.screenshot(path=str(OUT / shot))

                    # 验证草稿保存与前进返回
                    page.evaluate("() => navigate('messages')")
                    page.wait_for_selector('#chat-text', timeout=10000)
                    page.fill('#chat-text', '保留草稿测试')
                    page.evaluate("() => navigate('home')")
                    page.wait_for_timeout(200)
                    page.evaluate("() => navigate('messages')")
                    page.wait_for_selector('#chat-text', timeout=10000)
                    check(page.input_value('#chat-text') == '保留草稿测试', '切页后聊天草稿保留')

                    # 验证管理员备份页含「清理未完成的上传」
                    page.evaluate("() => navigate('backups')")
                    page.wait_for_timeout(350)
                    check('清理未完成的上传' in page.inner_text('#page'), '管理员备份页包含清理未完成上传按钮')

                    # 验证 PWA SW 版本与旧缓存清理
                    sw_info = page.evaluate("""async () => {
                        if (!('serviceWorker' in navigator)) return { supported: false };
                        const reg = await Promise.race([navigator.serviceWorker.ready, new Promise((_, reject) => setTimeout(() => reject(new Error('Service Worker timeout')), 10000))]);
                        const version = new URL(document.querySelector('script[src*="/static/app.js"]').src).search;
                        reg.active?.postMessage({ type: 'CLEAR_PRIVATE_CACHE' });
                        const keys = await caches.keys();
                        return { supported: true, active: !!reg.active && new URL(reg.active.scriptURL).search === version, scriptURL: reg.active?.scriptURL || '', keys };
                    }""")
                    check(sw_info.get('supported') and sw_info.get('active'), 'Service Worker 注册可用', str(sw_info))

                    # 验证退出清理 localStorage
                    page.evaluate("() => clearUserLocalData(state.me.user.id)")
                    check(page.evaluate("() => !Object.keys(localStorage).some(k => k.startsWith('chat-text:'))"), '退出清理清除聊天草稿 localStorage')

                    # 验证停止共享后上报位置返回 422
                    a.put('/api/peer/settings', json={'policy': {'global_off': True}})
                    loc_rej = a.post('/api/peer/location', json={'points': [{'id': 'pt-rej-1', 'ts': time.time(), 'lat': 30.0, 'lng': 120.0}]})
                    check(loc_rej.status_code == 422, '停止共享后上报位置被服务端 422 拒绝')
                    a.put('/api/peer/settings', json={'policy': {'global_off': False}})

                    # 桌面端 (1280×800) 双栏截图
                    dctx = browser.new_context(viewport={'width': 1280, 'height': 800})
                    dctx.add_cookies([cookie_a])
                    dpage = dctx.new_page()
                    dpage.goto(ORIGIN + '/', wait_until='domcontentloaded')
                    dpage.wait_for_function("() => typeof state !== 'undefined' && state.me", timeout=20000)
                    dpage.wait_for_timeout(500)
                    dpage.screenshot(path=str(OUT / 'desktop-home-light.png'))
                    dpage.evaluate("() => { localStorage.setItem('love-dark-mode','on'); applyDarkMode(); }")
                    dpage.wait_for_timeout(200)
                    dpage.screenshot(path=str(OUT / 'desktop-home-dark.png'))
                    dpage.evaluate("() => navigate('together')")
                    dpage.wait_for_timeout(300)
                    dpage.screenshot(path=str(OUT / 'desktop-together-dark.png'))

                    # 非管理员 B 访问 #backups 必须重定向回 #settings 且零请求 /api/storage /api/backups
                    bctx = browser.new_context(viewport={'width': 390, 'height': 844})
                    bctx.add_cookies([cookie_b])
                    bpage = bctx.new_page()
                    forbidden_reqs = []
                    bpage.on('request', lambda req: forbidden_reqs.append(req.url) if '/api/storage' in req.url or '/api/backups' in req.url else None)
                    bpage.goto(ORIGIN + '/#backups', wait_until='domcontentloaded')
                    bpage.wait_for_function("() => typeof state !== 'undefined' && state.me", timeout=20000)
                    bpage.wait_for_timeout(450)
                    # B 直接 navigate('backups') 也应被拦截重定向到 settings
                    bpage.evaluate("() => navigate('backups')")
                    bpage.wait_for_timeout(350)
                    b_page_name = bpage.evaluate("() => state.page")
                    check(b_page_name == 'settings' and not forbidden_reqs, '非管理员访问 #backups 重定向回 #settings 且零敏感请求', f'page={b_page_name} reqs={forbidden_reqs}')

                    # 验证 B 在相册看到 A 加密相册的隐私锁门禁
                    bpage.evaluate("() => navigate('albums')")
                    bpage.wait_for_timeout(350)
                    check('小兔私密' not in bpage.inner_text('#page'), 'B 的相册列表隔离 A 的个人加密相册')

                    check(not page_errors, '无 PAGEERROR', ' / '.join(page_errors[:3]))
                    check(not console_errors, '无 console error', ' / '.join(console_errors[:3]))
                    (OUT / 'metrics.json').write_text(json.dumps(metrics, ensure_ascii=False, indent=2), encoding='utf-8')
                    print('METRICS ' + json.dumps(metrics, ensure_ascii=False), flush=True)
                finally:
                    browser.close()


def main():
    if not wait_ready():
        print(f'服务未就绪: {ORIGIN}', flush=True)
        return 1
    try:
        run()
    except Exception as exc:
        check(False, 'parity_392 异常', str(exc).splitlines()[0])
    failed = [l for ok, l in _results if not ok]
    print(f"\n{len(_results) - len(failed)}/{len(_results)} 项通过", flush=True)
    if failed:
        print('失败项：' + '、'.join(failed), flush=True)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
