import { h } from 'vue'
import { markup, title } from './ui'
export default function onThisDayPage(props) {
  const { state, today, esc, kindLabel, empty } = props.models.onThisDayPage()

  const day = state.otdDate || today().slice(5)
  const groups = state.otdData || []
  return [
    title('历史上的今天', '翻开往年的这一天，看看那时我们在做什么。'),
    h('div', { class: 'subpage-bar' }, [
      markup(
        `<input type="date" id="otd-date-input" value="${today().slice(0, 4)}-${day}" style="width:auto;min-height:38px">`,
      ),
      h('button', { type: 'button', class: 'chip-btn', 'data-action': 'otd-today' }, ['回到今天']),
    ]),
    markup(
      groups.length
        ? groups
            .map(
              (g) =>
                `<section class="card"><h3>${g.is_today ? '今天' : esc(g.year + ' 年')}</h3>${(g.items || []).map((it) => `<button type="button" class="otd-item" data-action="otd-detail" data-id="${it.id}"><span class="otd-year">${esc(kindLabel[it.kind] || '记录')}</span><span class="otd-snippet">${esc(it.body?.title || it.body?.content || '查看详情')}</span></button>`).join('')}</section>`,
            )
            .join('')
        : `<section class="card">${empty('这一天还没有回忆', '换一个日期看看，或今天写下一条新故事。')}</section>`,
    ),
  ]
}
