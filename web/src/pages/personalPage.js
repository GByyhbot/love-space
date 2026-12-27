import { h } from 'vue'
import { markup, title } from './ui'
import personalWishPage from './personalWishPage'
import settingsPage from './settingsPage'
export default function personalPage(props) {
  const { state, esc, kindLabel, dateLabel, button, empty, icon, recordsOf, recordCard } =
    props.models.personalPage()

  const tab = state.tab || 'diary',
    tabs = [
      ['diary', '私密日记'],
      ['draft', '草稿箱'],
      ['surprise', '定时惊喜'],
      ['trash', '回收站'],
      ['personal-wish', '个人心愿'],
    ]
  let content = ''
  if (tab === 'settings') return settingsPage(props)
  if (tab === 'personal-wish') content = personalWishPage(props)
  else if (tab === 'trash')
    content = `<p class="hint">回收站里的内容不会自动删除，你可以随时恢复自己的记录。</p>${(state.trash || []).length ? state.trash.map((r) => `<article class="card"><h3>${esc(r.body.title || r.body.content || kindLabel[r.kind])}</h3><p class="meta">${kindLabel[r.kind]} · ${dateLabel(r.deleted)} 删除</p><div class="inline-actions">${button('恢复这份回忆', 'restore', 'soft small', 'clock', `data-id="${r.id}"`)}${button('彻底删除', 'purge', 'danger small', 'trash', `data-id="${r.id}"`)}</div></article>`).join('') : empty('回收站是空的', '你的回忆都在好好保存。')}`
  else
    content = `<p class="hint">${icon('lock')} ${tab === 'surprise' ? '到约定的时间，惊喜才会被另一半看见。' : '这个角落只有你能看见。草稿主动发布后，才会进入共同空间。'}</p>${
      recordsOf(tab).length
        ? recordsOf(tab)
            .map((r) =>
              tab === 'draft'
                ? `<article class="card"><h3>${esc(r.body.title || r.body.content || '未命名草稿')}</h3><p class="meta">${dateLabel(r.created)}</p><div class="inline-actions">${button('继续编辑', 'edit-record', 'soft small', 'edit', `data-id="${r.id}"`)}${button('发布到时光', 'draft-publish', 'primary small', 'send', `data-id="${r.id}"`)}${button('删除', 'delete-record', 'danger small', 'trash', `data-id="${r.id}"`)}</div></article>`
                : recordCard(r),
            )
            .join('')
        : empty(
            tab === 'diary'
              ? '给自己，留一点心里话'
              : tab === 'draft'
                ? '还没写完的故事，在这里等你'
                : '提前准备一份温柔的惊喜',
            '慢慢写，不着急。',
            tab === 'draft' ? 'compose' : 'new-' + tab,
            tab === 'draft' ? '写一份草稿' : '开始记录',
          )
    }`
  return [
    title(
      '我的小角落',
      '有些心事留给自己，有些惊喜留给未来。',
      ['diary', 'surprise'].includes(tab) ? 'new-' + tab : '',
      tab === 'surprise' ? '准备惊喜' : '写日记',
    ),
    h(
      'div',
      { class: 'tabs', role: 'group', 'aria-label': '个人记录' },
      tabs.map(([id, label]) =>
        h(
          'button',
          {
            key: id,
            'data-action': 'personal-tab',
            'data-id': id,
            'aria-pressed': tab === id,
            class: { active: tab === id },
          },
          label,
        ),
      ),
    ),
    Array.isArray(content) ? content : markup(content),
  ]
}
