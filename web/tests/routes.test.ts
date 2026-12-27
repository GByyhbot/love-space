import {test} from 'node:test'
import assert from 'node:assert/strict'
import {describe, formatHashRoute, parseHashRoute, tabs} from '../src/routes.ts'
import {createNavigation, destination} from '../src/navigation.ts'
import {loadPageData} from '../src/loaders.ts'

test('five root tabs use the same titles, order and selected state', () => {
  assert.deepEqual(tabs.map(t => t[0]), ['home','timeline','albums','together','personal'])
  for (const [id,,title] of tabs) {
    assert.deepEqual(describe(parseHashRoute('#'+id)), {title, active:id, back:false})
  }
})

test('stored deep links and aliases open their canonical views', () => {
  for (const [hash,canonical] of [
    ['#album/map?trips=1','#albums/map?trips=1'],
    ['#settings/peer-share','#together/peer-report/settings'],
    ['#together/peer-report/today','#together/peer-report'],
    ['#together/weekly','#weekly'], ['#together/dashboard','#dashboard'],
    ['#period/analysis','#together/period-analysis'], ['#watch','#watch/room'],
    ['#personal/wish-form','#personal/personal-wish/new'],
    ['#personal/wish-unlock/12','#personal/personal-wish/12'],
    ['#memories','#memories/list'], ['#unknown','#home'], ['#constructor','#home'],
    ['#together/trips/%E0%A4','#together/trips']
  ]) {
    const {page,tab,param} = parseHashRoute(hash)
    assert.equal(formatHashRoute(page,tab,param),canonical)
  }
  const trip = '冬天/100% ?#'
  assert.equal(parseHashRoute(formatHashRoute('together','trips',trip)).param,trip)
})

test('old navigation cannot render even when the user returns to the same route', () => {
  const nav = createNavigation()
  const home = destination('home'), albums = destination('albums')
  const first = nav.begin(home, albums, 380, {})
  assert.equal(first.direction, 'vt-from-right')
  const back = nav.begin(albums,home,55,{})
  assert.equal(back.scroll,380)
  assert.equal(back.direction,'vt-from-left')
  const last = nav.begin(home,albums,300,{})
  assert.equal(first.current(),false)
  assert.equal(last.current(),true)
  assert.equal(last.scroll,55)
  nav.clear()
  assert.equal(last.current(),false)
  assert.equal(nav.begin(albums,home,0,{}).scroll,0)
})

test('non-admin backup routes cannot trigger storage or backup requests', async () => {
  assert.equal(destination('backups').page,'settings')
  assert.equal(destination('backups','','',true).page,'backups')
  const calls: string[] = []
  const read = async (url:string) => { calls.push(url); return [] }
  const ctx = {tab:'', param:'', admin:false, date:'', week:0, kinds:[]}
  for (const page of ['settings','backups']) await loadPageData({...ctx,page},read)
  assert.deepEqual(calls,[])
  await loadPageData({...ctx,page:'backups',admin:true},read)
  assert.deepEqual(calls,['/backups','/storage'])
})
