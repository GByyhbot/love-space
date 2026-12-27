import { h } from 'vue'
import { markup, title } from './ui'
export default function weeklyPage(props) {
  const { state, kindLabel, esc, icon, recordCard, empty, button } = props.models.weeklyPage()

  const w = state.weekly
  const back = ''
  if (!w)
    return [
      title('回忆周报', '把这一周，收进一封小小的信。'),
      markup(back),
      h('p', { class: 'hint' }, ['正在整理这一周…']),
    ]
  const off = w.offset || 0,
    short = (d) => d.slice(5).replace('-', '.')
  const delta =
    w.delta > 0
      ? `比上一周多写了 ${w.delta} 条`
      : w.delta < 0
        ? `比上一周少了 ${-w.delta} 条`
        : '和上一周一样多'
  const streakLine =
    w.streak > 0
      ? `🔥 已连续记录 ${w.streak} 天`
      : w.last_record_days_ago != null
        ? `上次记录在 ${w.last_record_days_ago} 天前`
        : '还没有开始记录'
  const kinds = Object.entries(w.by_kind || {})
      .filter(([k]) => kindLabel[k])
      .sort((a, b) => b[1] - a[1]),
    total = Math.max(1, w.total || 0)
  const kindRows = kinds.length
    ? kinds
        .map(
          ([k, n]) =>
            `<div class="stat-row"><span>${kindLabel[k]}</span><div class="stat-bar"><i style="width:${Math.round((n / total) * 100)}%"></i></div><b>${n}</b></div>`,
        )
        .join('')
    : '<p class="meta">这一周还没有记录。</p>'
  const moods = Object.entries(w.moods || {}).sort((a, b) => b[1] - a[1]),
    peak = Math.max(1, ...moods.map((x) => x[1]))
  const moodRows = moods.length
    ? moods
        .map(
          ([e, n]) =>
            `<div class="mood-stat"><span class="mood-emoji">${esc(e)}</span><div class="stat-bar"><i style="width:${Math.round((n / peak) * 100)}%"></i></div><b>${n}</b></div>`,
        )
        .join('')
    : '<p class="meta">这一周还没有心情记录。</p>'
  return [
    title('回忆周报', '把这一周，收进一封小小的信。'),
    markup(back),
    h('div', { class: 'tabs week-switch' }, [
      h('button', { 'data-action': 'week-prev' }, ['← 上一周']),
      h('span', { class: 'week-range' }, [
        markup(w.start.slice(0, 4)),
        ' 年 · ',
        markup(short(w.start)),
        ' – ',
        markup(short(w.end)),
      ]),
      markup(`<button data-action="week-next" ${off >= 0 ? 'disabled' : ''}>下一周 →</button>`),
    ]),
    h('section', { class: 'card week-hero' }, [
      h('h2', {}, [String(w.message ?? '')]),
      h('p', { class: 'meta' }, [
        String(delta ?? ''),
        markup(w.top_mood ? ` · 这周最常见的心情是 ${esc(w.top_mood)}` : ''),
        h('br', {}),
        h('strong', { style: 'color:var(--accent)' }, [String(streakLine ?? '')]),
      ]),
    ]),
    h('div', { class: 'stats-hero' }, [
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['记录']),
        h('strong', {}, [markup(w.total), h('em', {}, ['条'])]),
      ]),
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['有记录的天数']),
        h('strong', {}, [markup(w.days_active), h('em', {}, ['天'])]),
      ]),
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['照片']),
        h('strong', {}, [markup(w.photos), h('em', {}, ['张'])]),
      ]),
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['互动']),
        h('strong', {}, [markup((w.likes || 0) + (w.comments || 0)), h('em', {}, ['次'])]),
      ]),
    ]),
    h('div', { class: 'grid-2' }, [
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [h('h2', {}, ['这一周写了什么'])]),
        markup(kindRows),
      ]),
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [h('h2', {}, ['心情分布'])]),
        markup(moodRows),
      ]),
    ]),
    markup(
      w.highlights.length
        ? `<div class="section-heading"><h2>${icon('heart')} 本周精选</h2></div>${w.highlights.map(recordCard).join('')}`
        : empty('这一周的信封还是空的', '写下一点什么，下一封周报就会有了。', 'compose', '记录此刻'),
    ),
    h('div', { class: 'inline-actions', style: 'margin-top:16px' }, [
      markup(button('复制文字版', 'week-copy', 'small soft', 'download')),
    ]),
  ]
}
