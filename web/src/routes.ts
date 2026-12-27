export const tabs = [
  ['home','home','首页'], ['timeline','book','时光'], ['albums','photo','相册'],
  ['together','heart','我们'], ['personal','lock','角落']
] as const
export const navOrder: readonly string[] = tabs.map(([id]) => id)
const titles = new Map<string,string>([
  ...tabs.map(([id,,title]): [string,string] => [id,title]),
  ['messages','私聊'], ['settings','设置'], ['notices','通知'], ['channels','通知渠道'],
  ['backups','备份与存储'], ['imports','聊天导入'], ['importdetail','记录详情'],
  ['dashboard','数据看板'], ['weekly','回忆周报'], ['figure','摆拍参考'], ['linkcheck','链路检测'],
  ['on-this-day','历史上的今天'], ['yearbook','年度回忆'], ['memories','我们的回忆'],
  ['watch','一起看'], ['profile','账号资料']
])
const subTitles = new Map([
  ['together/peer-report','报备中心'], ['together/period','生理期'],
  ['together/period-analysis','周期分析'], ['together/ledger','共同账本'],
  ['together/music','音乐'], ['albums/map','照片地图'], ['watch/browse','选片源'],
  ['watch/plugins','来源管理'], ['memories/stories','回忆故事'], ['memories/annual','年度回忆']
])

export interface Route { page: string; tab: string; param: string }

export function describe({page,tab,param}: Route) {
  const title = page === 'together' && tab === 'trips'
    ? (param ? '旅记详情' : '双人旅记')
    : subTitles.get(page+'/'+tab) ?? titles.get(page) ?? '恋爱空间'
  const secondary = !navOrder.includes(page) && page !== 'messages'
  const back = secondary || (page === 'together' && !!tab) || (page === 'albums' && tab === 'map')
  const active = navOrder.includes(page) ? page : page === 'profile' ? 'personal'
    : ['on-this-day','yearbook','messages'].includes(page) ? 'home' : 'together'
  return {title, back, active}
}

function route(page = 'home', tab = '', param = ''): Route {
  return {page, tab, param}
}

export function parseHashRoute(raw: string): Route {
  const [path,query] = raw.replace(/^#/, '').trim().split('?')
  const [page,tab,param] = path.split('/').filter(Boolean)
  if ((page === 'album' || page === 'albums') && tab === 'map')
    return route('albums','map',new URLSearchParams(query).get('trips') === '1' ? 'trips' : '')
  if (page === 'together') {
    if (tab === 'dashboard' || tab === 'weekly') return route(tab)
    if (tab === 'peer-report') return route(page,tab,param || 'today')
    if (tab === 'trips') {
      try { return route(page,tab,decodeURIComponent(param || '')) }
      catch { return route(page,tab) }
    }
  }
  if (page === 'settings' && tab === 'peer-share') return route('together','peer-report',param || 'settings')
  if (page === 'watch') return route(page,tab || 'room',param)
  if (page === 'memories') return route(page,tab || 'list',param)
  if (page === 'period') return route('together',tab === 'analysis' ? 'period-analysis' : 'period')
  if (page === 'personal' && tab === 'wish-form') return route(page,'personal-wish','new')
  if (page === 'personal' && tab === 'wish-unlock') return route(page,'personal-wish',param)
  return titles.has(page) ? route(page,tab,param) : route()
}

export function formatHashRoute(page: string, tab = '', param = '') {
  if (page === 'together' && tab === 'peer-report' && param === 'today') param = ''
  if (page === 'together' && tab === 'trips' && param) param = encodeURIComponent(param)
  if (page === 'albums' && tab === 'map') return '#albums/map' + (param ? '?trips=1' : '')
  return '#' + [page,tab,param].filter(Boolean).join('/')
}
