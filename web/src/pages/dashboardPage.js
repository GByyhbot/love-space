import { h } from 'vue'
import { markup, title } from './ui'
export default function dashboardPage(props) {
  const { state, esc, kindLabel, icon } = props.models.dashboardPage()

  const d = state.dashboard
  const back = ''
  if (!d)
    return [
      title('数据看板', '我们的点点滴滴，都在这里。'),
      markup(back),
      h('p', { class: 'hint' }, ['正在整理数据…']),
    ]
  const months = d.months || [],
    peak = Math.max(1, ...months.map((m) => m.count))
  const bars = months.length
    ? months
        .map(
          (m) =>
            `<div class="bar" title="${esc(m.month)} · ${m.count} 条"><i style="height:${Math.max(4, Math.round((m.count / peak) * 100))}%"></i><span>${Number(m.month.slice(5))}月</span></div>`,
        )
        .join('')
    : '<p class="meta">还没有记录，写下第一条就会出现在这里。</p>'
  const total = Math.max(1, d.total || 0)
  const kinds = Object.entries(d.by_kind || {})
    .filter(([k]) => kindLabel[k])
    .sort((a, b) => b[1] - a[1])
  const kindRows = kinds.length
    ? kinds
        .map(
          ([k, n]) =>
            `<div class="stat-row"><span>${kindLabel[k]}</span><div class="stat-bar"><i style="width:${Math.round((n / total) * 100)}%"></i></div><b>${n}</b></div>`,
        )
        .join('')
    : '<p class="meta">还没有记录。</p>'
  const moods = Object.entries(d.moods || {}).sort((a, b) => b[1] - a[1]),
    peakMood = Math.max(1, ...moods.map((x) => x[1]))
  const moodRows = moods.length
    ? moods
        .map(
          ([e, n]) =>
            `<div class="mood-stat"><span class="mood-emoji">${esc(e)}</span><div class="stat-bar"><i style="width:${Math.round((n / peakMood) * 100)}%"></i></div><b>${n}</b></div>`,
        )
        .join('')
    : '<p class="meta">还没有心情记录。</p>'
  const wn = d.wishes_total || 0,
    wd = d.wishes_done || 0,
    wp = wn ? Math.round((wd / wn) * 100) : 0
  return [
    title('数据看板', '把日子过成数据，也过成回忆。'),
    markup(back),
    h('div', { class: 'stats-hero' }, [
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['在一起']),
        h('strong', {}, [markup(d.days_together == null ? '—' : d.days_together), h('em', {}, ['天'])]),
      ]),
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['共同记录']),
        h('strong', {}, [markup(d.total), h('em', {}, ['条'])]),
      ]),
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['照片']),
        h('strong', {}, [markup(d.photos), h('em', {}, ['张'])]),
      ]),
      h('div', { class: 'stat-card' }, [
        h('span', {}, ['互动']),
        h('strong', {}, [markup((d.likes || 0) + (d.comments || 0)), h('em', {}, ['次'])]),
      ]),
    ]),
    h('div', { class: 'grid-2' }, [
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [h('h2', {}, [markup(icon('book')), ' 最近一年'])]),
        h('div', { class: 'bars' }, [markup(bars)]),
        h('p', { class: 'small-note' }, ['每个月写下的记录条数']),
      ]),
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [h('h2', {}, [markup(icon('heart')), ' 愿望进度'])]),
        markup(
          wn
            ? `<p class="meta">已实现 <strong>${wd}</strong> / ${wn} 个共同愿望</p><div class="stat-bar big"><i style="width:${wp}%"></i></div><p class="small-note">完成度 ${wp}%</p>`
            : '<p class="meta">还没有共同愿望，去许一个吧。</p>',
        ),
      ]),
    ]),
    h('div', { class: 'grid-2' }, [
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [h('h2', {}, ['记录构成'])]),
        markup(kindRows),
      ]),
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [h('h2', {}, ['心情分布'])]),
        markup(moodRows),
      ]),
    ]),
    h('section', { class: 'card' }, [
      h('div', { class: 'section-heading' }, [h('h2', {}, [markup(icon('chat')), ' 互动小结'])]),
      h('div', { class: 'stats-hero', style: 'grid-template-columns:repeat(2,minmax(0,1fr));margin:0' }, [
        h('div', { class: 'stat-card' }, [
          h('span', {}, ['喜欢']),
          h('strong', {}, [markup(d.likes || 0), h('em', {}, ['次'])]),
        ]),
        h('div', { class: 'stat-card' }, [
          h('span', {}, ['留言与评论']),
          h('strong', {}, [markup(d.comments || 0), h('em', {}, ['条'])]),
        ]),
      ]),
      h('p', { class: 'small-note' }, [
        '私密日记、草稿与定时惊喜只统计你自己的，另一半看不到；这里的数字只包含你能看到的内容。',
      ]),
    ]),
  ]
}
