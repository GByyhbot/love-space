import { h } from 'vue'
import { markup, title } from './ui'
export default function calendarPage(props) {
  const { state, today, calDetailHTML } = props.models.calendarPage()

  if (!state.calMonth) {
    const d = new Date()
    state.calMonth = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0')
  }
  const [y, m] = state.calMonth.split('-').map(Number)
  const first = new Date(y, m - 1, 1),
    start = first.getDay(),
    daysInMonth = new Date(y, m, 0).getDate()
  const cells = []
  for (let i = 0; i < start; i++) cells.push('')
  for (let d = 1; d <= daysInMonth; d++) cells.push(String(d).padStart(2, '0'))
  const days = state.calDays || {}
  const selected = state.calSelected
  const t = today(),
    todayDay = t.startsWith(`${y}-${String(m).padStart(2, '0')}`) ? String(Number(t.slice(8))) : ''
  /* 四种标记四种颜色，图例和格子里的小圆点共用这一份，改色只改这里 */
  const DOT_KINDS = [
    ['anniversaries', 'var(--primary)', '纪念日'],
    ['posts', 'var(--primary-dark)', '动态'],
    ['moods', 'var(--green)', '心情'],
    ['checks', 'var(--amber)', '打卡'],
  ]
  const activeDays = Object.keys(days).filter((k) => {
    const info = days[k]
    return info && DOT_KINDS.some(([key]) => info[key] && info[key].length)
  }).length
  const weekHtml = (ws) =>
    ws.map((w, i) => `<span class="cal-week${i === 0 || i === 6 ? ' is-end' : ''}">${w}</span>`).join('')
  const cellsHtml = cells
    .map((d) => {
      if (!d) return '<span class="cal-blank"></span>'
      const info = days[d],
        wd = (start + Number(d) - 1) % 7
      const dots = info
        ? DOT_KINDS.filter(([k]) => info[k]?.length)
            .map(([k, c, label]) => `<i class="cal-dot" style="background:${c}" title="${label}"></i>`)
            .join('')
        : ''
      return `<button type="button" class="cal-day${selected === d ? ' selected' : ''}${info ? ' has-events' : ''}${String(Number(d)) === todayDay ? ' is-today' : ''}${wd === 0 || wd === 6 ? ' is-end' : ''}" data-action="cal-day" data-id="${d}" aria-label="${m} 月 ${Number(d)} 日${info ? '，有记录' : ''}"><span class="cal-num">${Number(d)}</span><span class="cal-dots">${dots}</span></button>`
    })
    .join('')
  return [
    h('div', { class: 'calendar-page' }, [
      title('共同年历', '重要的日子，一眼看清。', ''),
      h('div', { class: 'cal-bar' }, [
        h('div', { class: 'cal-bar-title' }, [
          h('strong', {}, [markup(m), ' 月']),
          h('span', {}, [markup(y), ' 年 · ', markup(activeDays ? `记了 ${activeDays} 天` : '还空着')]),
        ]),
        h('div', { class: 'cal-bar-nav' }, [
          h(
            'button',
            { type: 'button', class: 'cal-nav', 'data-action': 'cal-prev', 'aria-label': '上个月' },
            ['‹'],
          ),
          h('button', { type: 'button', class: 'cal-today', 'data-action': 'cal-today' }, ['今天']),
          h(
            'button',
            { type: 'button', class: 'cal-nav', 'data-action': 'cal-next', 'aria-label': '下个月' },
            ['›'],
          ),
        ]),
      ]),
      h('div', { class: 'cal-board' }, [
        h('div', { class: 'cal-weekrow' }, [markup(weekHtml(['日', '一', '二', '三', '四', '五', '六']))]),
        h('div', { class: 'calendar-grid' }, [markup(cellsHtml)]),
      ]),
      h('p', { class: 'cal-legend' }, [
        markup(
          DOT_KINDS.map(
            ([, c, label]) => `<span class="cal-legend-item"><i style="background:${c}"></i>${label}</span>`,
          ).join(''),
        ),
        h('span', { class: 'cal-legend-hint' }, ['点一格看看那天']),
      ]),
      h('div', { id: 'cal-detail' }, [markup(calDetailHTML())]),
    ]),
  ]
}
