import { h } from 'vue'
import { markup, title } from './ui'
export default function yearbookPage(props) {
  const { state, yearbookBody } = props.models.yearbookPage()

  const d = state.yearbookData
  return [
    title('年度回忆报告', '把这一年的点点滴滴，整理成一本小年报。'),
    h('div', { class: 'inline-actions', style: 'margin:-6px 0 14px' }, [
      h('button', { type: 'button', class: 'button soft small', 'data-nav': 'memories/annual' }, [
        '查看双人年度回忆',
      ]),
    ]),
    h('section', { class: 'card' }, [markup(d ? yearbookBody(d) : '<p class="meta">正在整理年度回忆…</p>')]),
  ]
}
