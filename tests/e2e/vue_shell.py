"""Use an isolated, empty DATA_DIR. Exercise the real login and navigation UI."""
from urllib.parse import urlencode

from playwright.sync_api import expect, sync_playwright

from parity_392 import HEADERS, ORIGIN, PASSWORD, launch_browser, wait_ready


def submit(page, username, name=None, password=PASSWORD):
    form = page.locator('#auth-form')
    if name:
        form.locator('[name=name]').fill(name)
    form.locator('[name=username]').fill(username)
    form.locator('[name=password]').fill(password)
    form.locator('[type=submit]').click()


def main():
    assert wait_ready(), 'server unavailable'
    with sync_playwright() as pw:
        browser = launch_browser(pw)
        errors = []
        page = browser.new_page(viewport={'width': 1280, 'height': 860}, reduced_motion='reduce')
        page.on('pageerror', lambda error: errors.append(str(error)))
        page.goto(ORIGIN + '/api/status')
        page.evaluate("async () => { await caches.open('love-space-v311') }")
        page.goto(ORIGIN)
        page.wait_for_function("""async () => {
          const bundle = document.querySelector('script[src*="/static/shell.js"]')
          if (!bundle || !navigator.serviceWorker.controller) return false
          const key = new URL(bundle.src).searchParams.get('v')
          const names = await caches.keys()
          if (!names.includes('love-space-v'+key) || names.includes('love-space-v311')) return false
          return !!(await (await caches.open('love-space-v'+key)).match(bundle.src))
        }""", timeout=15000)
        submit(page, 'test_vue', '测试用户')
        expect(page.locator('.nav [aria-current=page]')).to_have_text('首页')
        invite = page.request.post(ORIGIN + '/api/invite', headers=HEADERS).json()['token']
        page.locator('.profile-btn').click()
        expect(page.locator('#page [data-action=invite]')).to_be_visible()
        page.locator('#page [data-action=logout]').click()
        expect(page.locator('#auth-form')).to_be_visible()
        expect(page.locator('.shell')).to_have_count(0)
        submit(page, 'test_vue', password='wrong-password')
        expect(page.locator('.form-error')).not_to_be_empty()
        submit(page, 'test_vue')
        expect(page.locator('.shell')).to_be_visible()

        mobile = browser.new_page(viewport={'width': 390, 'height': 844})
        mobile.on('pageerror', lambda error: errors.append(str(error)))
        mobile.goto(ORIGIN + '/?' + urlencode({'invite': invite}))
        submit(mobile, 'test_partner', '另一半')
        expect(mobile.locator('.shell')).to_be_visible()
        assert 'invite=' not in mobile.url
        mobile.locator('.mobile-profile').click()
        mobile.locator('.account-menu [data-nav=profile]').click()
        expect(mobile.locator('#page h1')).to_have_text('账号资料')
        expect(mobile.locator('#page [data-action=invite]')).to_have_count(0)
        mobile.locator('.topbar-back').click()
        expect(mobile.locator('.nav [aria-current=page]')).to_have_text('首页')

        # A delayed dashboard response must not rebuild the subsequent page.
        page.evaluate("""() => {
          window.savedShell = document.querySelector('.shell');
          const original = window.fetch;
          window.fetch = (input, opts) => input === '/api/dashboard'
            ? new Promise(resolve => { window.finishSlow = () => resolve(Response.json({})); })
            : original(input, opts);
          window.slow = navigate('dashboard');
        }""")
        page.wait_for_function('() => !!window.finishSlow')
        page.evaluate("() => navigate('personal')")
        page.evaluate("""async () => {
          const first = document.querySelector('#page').firstElementChild;
          window.finishSlow();
          await window.slow;
          if (first !== document.querySelector('#page').firstElementChild) throw Error('stale page remounted');
          if (window.savedShell !== document.querySelector('.shell')) throw Error('shell remounted');
        }""")
        page.locator('.topbar [data-nav=notices]').click()
        expect(page.locator('#page h1')).to_have_text('小小的提醒')
        page.evaluate("""() => {
          state.notices = [
            {id:'1',event:'__proto__',title:'<b>测试</b>',created:1700000000,seen:false},
            {id:'2',event:'chat',title:'私聊',created:1700000000,seen:false}
          ];
          renderPage();
        }""")
        expect(page.locator('.notice p')).to_have_text('<b>测试</b>')
        expect(page.locator('.notice b')).to_have_count(0)
        expect(page.locator('.notice')).to_have_count(1)
        page.go_back()
        expect(page.locator('.nav [aria-current=page]')).to_have_text('角落')
        page.go_forward()
        expect(page.locator('#page h1')).to_have_text('小小的提醒')
        assert not errors, errors
        browser.close()
    print('PASS Vue shell, setup, login, join, logout, history, stale navigation and notices')


if __name__ == '__main__':
    main()
