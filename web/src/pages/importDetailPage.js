import { h } from 'vue'
import { markup } from './ui'
export default function importDetailPage(props) {
  const { state, esc, platformLabel, person, button } = props.models.importDetailPage()

  const i = (state.imports || []).find((x) => x.id === state.importId) || {}
  if (!i.id)
    return [
      h('section', { class: 'card' }, [
        h('h1', '未找到这份聊天记录'),
        h('button', { class: 'button secondary', 'data-action': 'imports-back' }, '返回列表'),
      ]),
    ]
  // 聊天记录是两人共享的：谁都能看、谁都能删，所以这里不再按 author 判断权限
  return [
    h('div', { class: 'page-heading' }, [
      h('div', {}, [
        h('h1', {}, [markup(esc(i.title || '聊天记录'))]),
        h('p', {}, [
          markup(platformLabel[i.platform] || '聊天记录'),
          ' · ',
          markup(i.message_count || 0),
          ' 条记录 · 我们两人共享',
          markup(i.author ? ` · 由 ${esc(person(i.author).name)} 导入` : ''),
        ]),
      ]),
      markup(button('返回列表', 'imports-back', 'secondary', 'arrow')),
    ]),
    h('div', { class: 'filters' }, [
      h('input', { id: 'import-q', placeholder: '搜索聊天内容…', 'aria-label': '搜索聊天内容' }),
      h('input', { id: 'import-day', type: 'date', 'aria-label': '跳转到日期' }),
    ]),
    h('div', { id: 'import-log', class: 'chat-log import-log' }, [
      h('div', { class: 'loading' }, [h('span', { class: 'loading-heart' }, ['♡'])]),
    ]),
    h('div', { class: 'inline-actions', style: 'justify-content:center' }, [
      h('button', { class: 'button soft small', id: 'import-earlier' }, ['加载更早的记录']),
    ]),
    h('div', { class: 'form-actions' }, [
      markup(button('删除这份聊天记录', 'delete-import', 'secondary small', 'trash', `data-id="${i.id}"`)),
    ]),
  ]
}
