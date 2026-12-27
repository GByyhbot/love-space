import { h } from 'vue'
import { markup } from './ui'
export default function tripDetailPage(props, id) {
  const { findTrip, empty, T, state, esc, yuan, tripEnd } = props.models.tripDetailPage()

  const rec = findTrip(id)
  if (!rec)
    return [
      markup(empty('没找到这趟旅记', '可能已被删除或尚未同步。')),
      h('div', { class: 'inline-actions', style: 'justify-content:center' }, [
        h('button', { type: 'button', class: 'button primary', 'data-action': 'trip-back' }, [
          '返回旅记列表',
        ]),
      ]),
    ]
  const b = rec.body
  const days = Math.max(1, Number(b.days || 1))
  if (T.day > days) T.day = 1
  const entries = b.entries || []
  const dayStops = entries
    .filter((e) => e.type === 'stop' && Number(e.day) === T.day)
    .sort(
      (x, y) => (x.rank ?? 999) - (y.rank ?? 999) || String(x.time || '').localeCompare(String(y.time || '')),
    )
  const costs = entries.filter((e) => e.type === 'cost')
  const packs = entries.filter((e) => e.type === 'pack')
  const totalSpent = costs.reduce((s, e) => s + Number(e.cents || 0) - Number(e.refund || 0), 0)
  const confirmed = b.confirmed || []
  const iConfirmed = confirmed.includes(state.me.user.id)

  const dayTabs = `<div class="sub-tabs">${Array.from({ length: days }, (_, i) => `<button type="button" class="${T.day === i + 1 ? 'active' : ''}" data-action="trip-day" data-id="${i + 1}">第 ${i + 1} 天</button>`).join('')}</div>`
  const subTabs = `<div class="sub-tabs">
      ${[
        ['stop', '行程'],
        ['map', '地图'],
        ['cost', '花费'],
        ['pack', '行李'],
        ['memory', '回忆'],
      ]
        .map(
          ([k, l]) =>
            `<button type="button" class="${T.sub === k ? 'active' : ''}" data-action="trip-sub" data-id="${k}">${l}</button>`,
        )
        .join('')}
    </div>`

  let body = ''
  if (T.sub === 'stop') {
    body = `<div class="inline-actions" style="margin:0 0 12px">
          <button type="button" class="button primary small" data-action="trip-add-stop" data-id="${rec.id}">＋ 添加站点</button>
          <button type="button" class="button soft small" data-action="trip-postpone" data-id="${rec.id}">顺延预览</button>
        </div>
        ${
          dayStops.length
            ? dayStops
                .map(
                  (s, idx) => `<article class="card trip-entry">
          <div class="section-heading">
            <strong>${s.time ? esc(s.time) + ' · ' : ''}${esc(s.name)}</strong>
            <span class="status-pill">${esc(s.visit?.kind || '地点')}</span>
          </div>
          ${s.note ? `<p class="meta">${esc(s.note)}</p>` : ''}
          ${s.visit?.booking && s.visit.booking !== '无' ? `<p class="meta">预订：${esc(s.visit.booking)}${s.visit.deadline ? ' · 截止 ' + esc(s.visit.deadline) : ''}</p>` : ''}
          ${s.diary ? `<p class="answer-box">${esc(s.diary)}</p>` : ''}
          ${s.photo ? `<img class="trip-photo-thumb" loading="lazy" src="/media/${encodeURIComponent(s.photo)}?preview=true" alt="${esc(s.name)}">` : ''}
          <div class="inline-actions">
            ${idx > 0 ? `<button type="button" class="chip-btn" data-action="trip-move-stop" data-id="${rec.id}" data-uid="${esc(s.uid)}" data-dir="-1">↑</button>` : ''}
            ${idx < dayStops.length - 1 ? `<button type="button" class="chip-btn" data-action="trip-move-stop" data-id="${rec.id}" data-uid="${esc(s.uid)}" data-dir="1">↓</button>` : ''}
            <button type="button" class="link-btn" data-action="trip-edit-stop" data-id="${rec.id}" data-uid="${esc(s.uid)}">编辑</button>
            <button type="button" class="link-btn" data-action="trip-del-entry" data-id="${rec.id}" data-uid="${esc(s.uid)}">删除</button>
          </div>
        </article>`,
                )
                .join('')
            : empty('这一天还没有安排', '点击上方「添加站点」开始规划。')
        }`
  } else if (T.sub === 'map') {
    body = `<section class="card">
        <div class="section-heading"><h2>第 ${T.day} 天路线地图</h2><button type="button" class="button soft small" data-action="trip-calc-road" data-id="${rec.id}">规划路线</button></div>
        <div id="trip-map-canvas" class="peer-track-map"></div>
        <p class="meta" id="trip-road-summary" style="margin-top:8px">${esc(T.roadSummary || '需为站点填写经纬度后即可绘制与计算道路距离。')}</p>
      </section>`
  } else if (T.sub === 'cost') {
    const byPayer = {}
    costs.forEach((c) => {
      const k = c.payer || '共同'
      byPayer[k] = (byPayer[k] || 0) + Number(c.cents || 0) - Number(c.refund || 0)
    })
    body = `<section class="card">
          <div class="section-heading"><h2>花费总览</h2><button type="button" class="button primary small" data-action="trip-add-cost" data-id="${rec.id}">＋ 记一笔</button></div>
          <div class="kv-grid">
            <div class="kv-card"><small>净支出</small><strong>${yuan(totalSpent)}</strong></div>
            <div class="kv-card"><small>预算剩余</small><strong>${b.budget ? yuan(b.budget - totalSpent) : '未设预算'}</strong></div>
          </div>
          ${Object.entries(byPayer)
            .map(([p, v]) => `<p class="meta" style="margin-top:6px">${esc(p)}：${yuan(v)}</p>`)
            .join('')}
        </section>
        ${
          costs.length
            ? costs
                .map(
                  (c) => `<article class="card">
          <div class="section-heading"><strong>${esc(c.name)}</strong><b>${yuan(c.cents - (c.refund || 0))}</b></div>
          <p class="meta">第 ${c.day} 天 · ${esc(c.category || '其他')}${c.payer ? ' · ' + esc(c.payer) : ''}${c.refund ? ' · 退款 ' + yuan(c.refund) : ''}${c.settled === false ? ' · 未结清' : ''}</p>
          ${c.note ? `<p class="meta">${esc(c.note)}</p>` : ''}
          ${c.receipt ? `<img class="trip-photo-thumb" loading="lazy" src="/media/${encodeURIComponent(c.receipt)}?preview=true" alt="小票">` : ''}
          <div class="inline-actions"><button type="button" class="link-btn" data-action="trip-del-entry" data-id="${rec.id}" data-uid="${esc(c.uid)}">删除</button></div>
        </article>`,
                )
                .join('')
            : empty('还没有花费记录', '记录交通、门票和美食开支，自动汇总。')
        }`
  } else if (T.sub === 'pack') {
    body = `<div class="inline-actions" style="margin:0 0 12px"><button type="button" class="button primary small" data-action="trip-add-pack" data-id="${rec.id}">＋ 添加物品/待办</button></div>
        <section class="card">${
          packs.length
            ? packs
                .map(
                  (p) => `<div class="trip-pack-row">
          <button type="button" class="wish-line${p.done ? ' done' : ''}" data-action="trip-toggle-pack" data-id="${rec.id}" data-uid="${esc(p.uid)}"><span class="check-circle"></span><span>${p.task ? '[待办] ' : ''}${esc(p.name)}${p.note ? ' · ' + esc(p.note) : ''}</span></button>
          <button type="button" class="link-btn" data-action="trip-del-entry" data-id="${rec.id}" data-uid="${esc(p.uid)}">删</button>
        </div>`,
                )
                .join('')
            : '<p class="meta">行李清单还是空的。</p>'
        }</section>`
  } else {
    const memories = entries.filter((e) => e.type === 'stop' && (e.photo || e.diary))
    body = memories.length
      ? memories
          .map(
            (m) =>
              `<article class="card"><h3>第 ${m.day} 天 · ${esc(m.name)}</h3>${m.diary ? `<p class="card-text">${esc(m.diary)}</p>` : ''}${m.photo ? `<img class="trip-photo-thumb" loading="lazy" src="/media/${encodeURIComponent(m.photo)}?preview=true" alt="${esc(m.name)}">` : ''}</article>`,
          )
          .join('')
      : empty('还没有旅途回忆', '在行程站点中写下日记或添加照片后，会自动汇集在这里。')
  }

  return [
    h('div', { class: 'subpage-bar' }, [
      h('div', {}, [
        h('h1', {}, [String(b.title ?? '')]),
        h('p', { class: 'meta' }, [
          String(b.date ?? ''),
          ' – ',
          markup(tripEnd(b)),
          ' · ',
          markup(b.days),
          ' 天 · 修订 v',
          markup(b.revision || 0),
        ]),
      ]),
      h('div', { class: 'inline-actions', style: 'margin:0' }, [
        markup(
          `<button type="button" class="chip-btn" data-action="trip-plan-prefs" data-id="${rec.id}">双人偏好</button>`,
        ),
        markup(
          `<button type="button" class="chip-btn${iConfirmed ? ' active' : ''}" data-action="trip-confirm" data-id="${rec.id}">${iConfirmed ? '已确认行程' : '确认行程'}</button>`,
        ),
        markup(
          `<button type="button" class="chip-btn" data-action="trip-export" data-id="${rec.id}">导出</button>`,
        ),
      ]),
    ]),
    markup(subTabs),
    markup(['stop', 'map'].includes(T.sub) ? dayTabs : ''),
    markup(body),
  ]
}
