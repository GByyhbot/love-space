import type { Route } from './routes.ts'
import { navOrder, formatHashRoute, parseHashRoute } from './routes.ts'

export type NavOptions = { resetScroll?: boolean; restoreScroll?: boolean; fromHash?: boolean }

export function destination(page: string, tab = '', param = '', admin = false): Route {
  if (page === 'backups' && !admin) return {page:'settings', tab:'', param:''}
  // Normalize implicit default tabs before hashchange to avoid fetching them twice.
  return parseHashRoute(formatHashRoute(page, tab, param))
}

export function createNavigation() {
  const offsets = new Map<string,number>()
  let generation = 0
  const key = (r: Route) => JSON.stringify([r.page, r.tab || '', r.param || ''])
  return {
    clear() { generation++; offsets.clear() },
    current() {
      const id = generation
      return () => id === generation
    },
    begin(previous: Route, next: Route, scrollY: number, options: NavOptions) {
      const id = ++generation
      if (previous.page !== 'messages') offsets.set(key(previous),scrollY)
      const from = navOrder.indexOf(previous.page)
      const to = navOrder.indexOf(next.page)
      const restore = options.restoreScroll || (!options.resetScroll && to >= 0 && !next.tab)
      const canAnimate = (page: string) => page !== 'messages' && page !== 'figure'
      return {
        current: () => id === generation,
        scroll: restore ? offsets.get(key(next)) ?? 0 : 0,
        transition: previous.page !== next.page && canAnimate(previous.page) && canAnimate(next.page),
        direction: from < 0 || to < 0 || from === to ? '' : to > from ? 'vt-from-right' : 'vt-from-left'
      }
    }
  }
}
