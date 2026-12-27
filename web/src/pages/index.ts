import { h, type FunctionalComponent } from 'vue'
import type { Route } from '../routes'
import home from './homePage'
import albums from './albumsPage'
import timeline from './timelinePage'
import messages from './messagesPage'
import together from './togetherPage'
import personal from './personalPage'
import settings from './settingsPage'
import channels from './channelsPage'
import backups from './backupsPage'
import imports from './importsPage'
import importDetail from './importDetailPage'
import dashboard from './dashboardPage'
import weekly from './weeklyPage'
import figure from './figurePage'
import linkCheck from './linkCheckPage'
import onThisDay from './onThisDayPage'
import yearbook from './yearbookPage'
import memories from './memoriesPage'
import watch from './watchPage'
import peerHub from './peerHubPage'
import trips from './tripsPage'
import calendar from './calendarPage'
import personalWish from './personalWishPage'
import quest from './questPage'
import ledger from './ledgerPage'
import period from './periodPage'
import periodAnalysis from './periodAnalysisPage'
import music from './musicPage'

export type Models = Record<string, () => object>
type View = FunctionalComponent<{ models: Models }>
const pages = new Map<string, View>([
  ['home', home],
  ['albums', albums],
  ['timeline', timeline],
  ['messages', messages],
  ['together', together],
  ['personal', personal],
  ['settings', settings],
  ['channels', channels],
  ['backups', backups],
  ['imports', imports],
  ['importdetail', importDetail],
  ['dashboard', dashboard],
  ['weekly', weekly],
  ['figure', figure],
  ['linkcheck', linkCheck],
  ['on-this-day', onThisDay],
  ['yearbook', yearbook],
  ['memories', memories],
  ['watch', watch],
])
const tools = new Map<string, View>([
  ['peer-report', peerHub],
  ['trips', trips],
  ['calendar', calendar],
  ['personal-wish', personalWish],
  ['quest', quest],
  ['ledger', ledger],
  ['period', period],
  ['period-analysis', periodAnalysis],
  ['music', music],
])

export function businessView(route: Route, models: Models) {
  const view =
    route.page === 'together' ? (tools.get(route.tab) ?? together) : (pages.get(route.page) ?? home)
  return h(view, { models, key: JSON.stringify([route.page, route.tab, route.param]) })
}
