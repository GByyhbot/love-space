"""Exercise Vue business routes on an isolated web instance with an empty DATA_DIR."""
from pathlib import Path

import httpx
from playwright.sync_api import sync_playwright

from parity_392 import HEADERS, ORIGIN, PASSWORD, launch_browser, session_cookie, wait_ready


ROUTES = """
home timeline albums albums/map albums/map?trips=1 messages together personal profile notices channels backups imports importdetail
dashboard weekly figure linkcheck on-this-day yearbook memories memories/stories memories/annual
watch watch/browse watch/plugins personal/diary personal/draft personal/surprise personal/trash personal/personal-wish
settings settings/space settings/theme settings/notify settings/export settings/invite settings/cover
settings/chat-wallpaper settings/chat-bubble settings/links
together/calendar together/anniversary together/wish together/mood together/note together/question
together/habit together/personal-wish together/quest together/ledger together/music together/period
together/period-analysis together/trips together/peer-report together/peer-report/track
together/peer-report/phone together/peer-report/settings together/peer-report/sensitive together/peer-report/preview
""".split()

CHECK = """async hash => {
  const route = LoveWeb.parseHashRoute(hash)
  await navigate(route.page,route.tab,route.param)
  await new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)))
  const outlet = document.querySelector('#page')
  if (!outlet || outlet.dataset.page !== route.page || outlet.dataset.tab !== route.tab ||
      outlet.querySelector('.page-status') || !outlet.innerText.trim()) throw Error('route did not mount: '+hash+' '+outlet?.innerText.slice(0,80))
  const first=outlet.firstElementChild
  renderPage()
  if (outlet.firstElementChild!==first) throw Error('root replaced '+hash)
  const over=document.documentElement.scrollWidth-innerWidth
  if(over>2) return [over,Array.from(outlet.querySelectorAll('*')).filter(n=>n.getBoundingClientRect().right>innerWidth+2).slice(0,4).map(n=>n.className)]
  return null
}"""


def main():
    assert wait_ready()
    out = Path('test-results/views')
    out.mkdir(parents=True, exist_ok=True)
    failures = []
    with httpx.Client(base_url=ORIGIN, headers=HEADERS) as a, sync_playwright() as pw:
        result = a.post('/api/setup', json={'username':'view_a','name':'小兔','password':PASSWORD})
        result.raise_for_status()
        cookie = session_cookie(a, result)
        browser = launch_browser(pw)
        ctx = browser.new_context(viewport={'width':360,'height':800}, reduced_motion='reduce')
        ctx.add_cookies([cookie])
        page = ctx.new_page()
        page.on('pageerror', lambda e: failures.append(str(e)))
        page.on('response', lambda r: failures.append((r.status,r.url)) if r.status >= 500 else None)
        page.goto(ORIGIN)
        page.wait_for_selector('#page .hero')
        page.evaluate(CHECK, 'together/peer-report')
        assert page.locator('#page [data-action=invite]').count()
        token = a.post('/api/invite').json()['token']
        httpx.post(ORIGIN+'/api/join',headers=HEADERS,json={
            'username':'view_b','name':'小熊','password':PASSWORD,'token':token
        }).raise_for_status()
        a.post('/api/records',json={'kind':'post','body':{'content':'测试 <b> 时光'},'client_id':'view-test'}).raise_for_status()
        imported=a.post('/api/imports',files={'file':('wechat.txt','小兔 2023-05-20 12:30:45\n一起散步吧\n\n小熊 2023-05-20 12:31:02\n好呀'.encode(),'text/plain')},
                        data={'platform':'wechat','title':'聊天测试','me':'小兔'})
        imported.raise_for_status()
        page.goto(ORIGIN+'/?paired=1#home')
        page.wait_for_function('() => state.me?.users.length === 2')
        page.wait_for_selector('#page .hero')
        page.evaluate('(id)=>{state.importId=id}',imported.json()['id'])
        for width,height in [(360,800),(1280,880)]:
            page.set_viewport_size({'width':width,'height':height})
            page.evaluate('(dark)=>document.documentElement.classList.toggle("dark",dark)',width>640)
            for path in ROUTES:
                try:
                    issue = page.evaluate(CHECK,path)
                    if issue:
                        failures.append((width,path,issue))
                        print('OVERFLOW',width,path,issue,flush=True)
                    if path == 'importdetail':
                        page.locator('#import-log').get_by_text('一起散步吧',exact=False).first.wait_for(timeout=5000)
                    if path == 'messages':
                        page.fill('#chat-text','切页草稿')
                        assert page.evaluate("""()=>{const t=document.querySelector('#chat-text');renderPage();
                          return t===document.activeElement && t.value==='切页草稿'}""")
                    if path == 'watch':
                        page.fill('#watch-chat-input','一起看草稿')
                        page.evaluate('()=>renderPage()')
                        assert page.input_value('#watch-chat-input') == '一起看草稿'
                    if path in {'timeline','home','albums','messages','together','together/ledger','together/peer-report','personal','settings','together/calendar','watch'}:
                        page.screenshot(path=out/f"{width}-{path.replace('/','-')}.png",timeout=5000)
                except Exception as e:
                    failures.append((width,path,str(e)[:250]))
                    print('FAIL',failures[-1],flush=True)
            print(width,len(ROUTES),'routes exercised',flush=True)
        page.evaluate("""async ()=>{
          await navigate('home')
          const original=window.fetch
          window.fetch=(url,opts)=>url==='/api/dashboard'?new Promise(resolve=>{
            window.releaseDashboard=()=>resolve(Response.json({}))
          }):original(url,opts)
          window.delayed=navigate('dashboard')
          window.fetch=original
        }""")
        page.wait_for_selector('#page .page-status',timeout=4000)
        page.evaluate("""async ()=>{
          await navigate('messages')
          const input=document.querySelector('#chat-text')
          input.focus()
          window.releaseDashboard()
          await window.delayed
          if(document.activeElement!==input)throw Error('delayed response replaced input')
        }""")
        # Force deterministic races without depending on a third-party media provider.
        page.evaluate("""async ()=>{
          await navigate('timeline')
          const input=document.querySelector('#filter-q')
          input.focus()
          input.value='旧值'
          const original=window.fetch
          let resolveOld
          window.fetch=(url,opts)=>String(url).startsWith('/api/records?kind=post')
            ? (String(url).includes(encodeURIComponent('旧值'))
              ? new Promise(resolve=>{resolveOld=()=>resolve(Response.json([{id:'old'}]))})
              : Promise.resolve(Response.json([])))
            :original(url,opts)
          state.filters={q:'旧值'}
          const old=updateTimelineFilters()
          input.value='新值'
          state.filters={q:'新值'}
          await updateTimelineFilters()
          resolveOld()
          await old
          window.fetch=original
          if(state.timelinePosts.length || input!==document.activeElement || input.value!=='新值')
            throw Error('search reverted or lost focus')
          state.filters={}
          await navigate('albums')
        }""")
        page.wait_for_function('()=>Array.isArray(state.albumPhotos) && !state.albumLoading')
        page.route('**/media/check*',lambda route:route.fulfill(status=200,content_type='image/svg+xml',
                   body='<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"/>'))
        page.evaluate("""async ()=>{
          const original=window.fetch
          state.albumPhotos=[{id:'check1',name:'photo one'}]
          state.albumNextCursor='next'
          state.albumHasMore=true
          window.fetch=(url,opts)=>String(url).startsWith('/api/photos?')
            ?Promise.resolve(Response.json({items:[{id:'check2',name:'photo two'}],has_more:false,total:2}))
            :original(url,opts)
          renderPage()
          const first=document.querySelector('.photo-item img')
          document.querySelector('[data-album-more]').click()
          window.checkFirst=first
          window.restore=()=>{window.fetch=original}
        }""")
        page.wait_for_function("()=>document.querySelectorAll('.photo-item').length===2",timeout=5000)
        assert page.evaluate("""()=>{window.restore();return window.checkFirst===document.querySelector('.photo-item img')}""")
        page.evaluate("""async ()=>{
          await navigate('watch')
          const {W}=watchRoomMarkupModel()
          W.room={media:'check-video',title:'test'}
          renderPage()
          const video=document.getElementById('watch-video')
          W.room.position=13
          renderPage()
          if(!video||video!==document.getElementById('watch-video'))throw Error('video replaced')
          const original=window.fetch
          window.fetch=(url,opts)=>url==='/api/dashboard'?Promise.reject(new Error('offline')):original(url,opts)
          await navigate('dashboard')
          window.fetch=original
        }""")
        page.locator('#page .page-status button').click(timeout=5000)
        page.wait_for_selector('#page .stats-hero',timeout=5000)
        browser.close()
    assert not failures, failures
    print('PASS business views and pending navigation')


if __name__ == '__main__':
    main()
