import { describe } from './routes'
import { businessView, type Models } from './pages'
import type { Route } from './routes'
import { defineComponent, h, provide, render, type VNode } from 'vue'
import Auth from './Auth.vue'
import Shell from './Shell.vue'
import Profile from './Profile.vue'
import Notices from './Notices.vue'
import type { AuthProps, ShellState, User, Notice } from './model'
export { actions } from './model'
export { parseHashRoute, formatHashRoute } from './routes'
export { createNavigation, destination } from './navigation'
export { loadPageData } from './loaders'

export function connect(root: HTMLElement, paths: Record<string, string>) {
  const Host = defineComponent({
    setup(_, { slots }) {
      provide('paths', paths)
      return () => slots.default!()
    },
  })
  function mount(element: HTMLElement, node: VNode) {
    render(h(Host, null, { default: () => node }), element)
  }
  let outlet: HTMLElement | null = null
  function clearPage() {
    if (outlet) render(null, outlet)
    outlet = null
  }
  function reset() {
    clearPage()
    render(null, root)
    root.replaceChildren()
  }
  let signedIn = false
  return {
    reset() {
      reset()
      signedIn = false
    },
    auth(props: AuthProps) {
      signedIn = false
      reset()
      mount(root, h(Auth, props))
    },
    shell(state: ShellState) {
      if (!signedIn) reset()
      signedIn = true
      mount(root, h(Shell, { state }))
    },
    status(element: HTMLElement, route: Route, status: { error?: string; retry?: () => void }) {
      if (outlet !== element) {
        clearPage()
        outlet = element
      }
      element.dataset.page = route.page
      element.dataset.tab = route.tab
      mount(
        element,
        h('section', { class: 'page-status', role: status.error ? 'alert' : 'status' }, [
          h('h1', describe(route).title),
          ...(status.error
            ? [
                h('p', status.error),
                h('button', { class: 'button primary', onClick: status.retry }, '重新加载'),
              ]
            : [h('p', '正在加载…'), h('div', { class: 'pending-row' }), h('div', { class: 'pending-row' })]),
        ]),
      )
    },
    page(
      element: HTMLElement,
      route: Route,
      data: {
        models: Models
        user: User
        paired: boolean
        notices: Notice[]
        eventLabel: (event: string) => string
        dateLabel: (created: number) => string
      },
    ) {
      const { page, tab } = route
      element.dataset.page = page
      element.dataset.tab = tab || ''
      if (outlet !== element) {
        clearPage()
        element.replaceChildren()
        outlet = element
      }
      mount(
        element,
        page === 'profile'
          ? h(Profile, { user: data.user, paired: data.paired })
          : page === 'notices'
            ? h(Notices, {
                notices: data.notices.slice(),
                eventLabel: data.eventLabel,
                dateLabel: data.dateLabel,
              })
            : businessView(route, data.models),
      )
    },
  }
}
