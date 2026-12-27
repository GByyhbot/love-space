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

export function connect(root: HTMLElement, paths: Record<string,string>) {
  const Host = defineComponent({
    setup(_, { slots }) {
      provide('paths', paths)
      return () => slots.default!()
    }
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
    reset() { reset(); signedIn = false },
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
    page(element: HTMLElement, page: string, data: {
      user: User
      paired: boolean
      notices: Notice[]
      eventLabel: (event: string) => string
      dateLabel: (created: number) => string
    }) {
      // Only one renderer owns the outlet at a time. The old views still use DOM events.
      if (page !== 'profile' && page !== 'notices') {
        clearPage()
        return false
      }
      if (outlet !== element) {
        clearPage()
        element.replaceChildren()
        outlet = element
      }
      mount(element, page === 'profile'
        ? h(Profile, {user: data.user, paired: data.paired})
        : h(Notices, {notices: data.notices.slice(), eventLabel: data.eventLabel, dateLabel: data.dateLabel}))
      return true
    }
  }
}
