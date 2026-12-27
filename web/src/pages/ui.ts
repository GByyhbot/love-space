import { createTextVNode, createStaticVNode, h, type VNode } from 'vue'
import Icon from '../Icon.vue'

// Only for fragments produced by the app's escaping HTML helpers. Never pass raw user data.
// Keep the fragment boundary stable when the HTML changes or produces multiple roots.
function HtmlFragment({ source }: { source: string }) {
  const node = createStaticVNode(source, 1)
  node.key = source
  return node
}

export function markup(value: string | number, key?: string): VNode | null {
  if (value == null || value === '') return null
  if (!/[<&]/.test(String(value))) return createTextVNode(String(value))
  return h(HtmlFragment, { source: String(value), key })
}

export function title(
  text: string,
  subtitle: string,
  action = '',
  label = '写点什么',
  icon = 'plus',
  extraClass = '',
) {
  return h('div', { class: ['page-heading', extraClass] }, [
    h('div', [h('h1', text), h('p', subtitle)]),
    action &&
      h('button', { type: 'button', class: 'button primary', 'data-action': action }, [
        h(Icon, { name: icon }),
        label,
      ]),
  ])
}
