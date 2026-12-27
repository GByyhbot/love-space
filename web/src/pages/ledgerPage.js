import { h } from 'vue'
import { markup, title } from './ui'
export default function ledgerPage(props) {
  const { state, recordsOf, today, icon, money, esc, recordCard, empty } = props.models.ledgerPage()

  const scope = state.ledgerScope === 'mine' ? 'mine' : 'shared'
  const rawItems = recordsOf('ledger')
    .slice()
    .sort((a, b) => String(b.body.date || '').localeCompare(String(a.body.date || '')))
  const items =
    scope === 'mine'
      ? rawItems.filter((r) => r.body.scope === 'mine' && r.author === state.me.user.id)
      : rawItems.filter((r) => r.body.scope !== 'mine')
  const nowMonth = today().slice(0, 7)
  const month = state.ledgerMonth || nowMonth
  const inMonth = items.filter((r) => String(r.body.date || '').slice(0, 7) === month)
  const sum = (rows) => rows.reduce((s, r) => s + Number(r.body.amount || 0), 0)
  const monthTotal = sum(inMonth),
    allTotal = sum(items)
  const byUser = state.me.users.map((u) => ({ u, v: sum(inMonth.filter((r) => r.author === u.id)) }))
  const allByUser = state.me.users.map((u) => ({ u, v: sum(items.filter((r) => r.author === u.id)) }))
  const byCat = {}
  inMonth.forEach((r) => {
    const k = r.body.category || '其他'
    byCat[k] = (byCat[k] || 0) + Number(r.body.amount || 0)
  })
  const cats = Object.entries(byCat).sort((a, b) => b[1] - a[1])
  const catPeak = Math.max(1, ...cats.map((c) => c[1]))
  const trend = []
  for (let i = 5; i >= 0; i--) {
    const d = new Date(month + '-01T00:00:00')
    d.setMonth(d.getMonth() - i)
    const key = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0')
    trend.push({
      key,
      label: d.getMonth() + 1 + '月',
      total: sum(items.filter((r) => String(r.body.date || '').slice(0, 7) === key)),
    })
  }
  const trendPeak = Math.max(1, ...trend.map((t) => t.total))
  const [yy, mm] = month.split('-')
  const monthLabel = `${yy} 年 ${Number(mm)} 月`
  const switcher = `<div class="ledger-month-switch"><button class="icon-btn" data-action="ledger-month" data-delta="-1" aria-label="上个月">${icon('back')}</button><strong>${monthLabel}${month === nowMonth ? ' · 本月' : ''}</strong><button class="icon-btn" data-action="ledger-month" data-delta="1" aria-label="下个月"${month >= nowMonth ? ' disabled' : ''}>${icon('arrow')}</button></div>`
  const scopeBar = `<div class="subpage-bar"><div class="seg-toggle"><button type="button" class="${scope === 'shared' ? 'active' : ''}" data-action="ledger-scope" data-id="shared">共同账单</button><button type="button" class="${scope === 'mine' ? 'active' : ''}" data-action="ledger-scope" data-id="mine">我的账单</button></div><button type="button" class="button soft small" data-action="ledger-auto-parse">自动记账解析</button></div>`
  const summary = items.length
    ? `<section class="card"><div class="section-heading"><h2>💰 ${scope === 'mine' ? '我的账单' : '共同账本'}</h2>${switcher}</div><div class="stats-hero" style="grid-template-columns:repeat(2,minmax(0,1fr));margin:0 0 6px"><div class="stat-card"><span>${month === nowMonth ? '本月' : Number(mm) + ' 月'}花了</span><strong>${money(monthTotal)}</strong></div><div class="stat-card"><span>累计记录</span><strong>${money(allTotal)}</strong></div></div><div class="ledger-meta">这个月 ${inMonth.length} 笔${inMonth.length ? '' : '，还没记过'}</div>${scope === 'shared' ? byUser.map((x) => `<div class="stat-row"><span>${esc(x.u.name)}</span><div class="stat-bar"><i style="width:${monthTotal ? Math.round((x.v / monthTotal) * 100) : 0}%"></i></div><b>${money(x.v)}</b></div>`).join('') + '<p class="small-note">这个月谁付的；合计 ' + money(monthTotal) + '。</p>' : ''}<div class="section-heading" style="margin-top:14px"><h2>最近六个月</h2></div><div class="ledger-trend">${trend.map((t) => `<div class="ledger-trend-col${t.key === month ? ' active' : ''}"><span class="lt-amount">${t.total ? '¥' + Math.round(t.total) : ''}</span><div class="lt-bar"><i style="height:${Math.max(t.total ? 6 : 2, Math.round((t.total / trendPeak) * 100))}%"></i></div><span class="lt-label">${t.label}</span></div>`).join('')}</div>${scope === 'shared' ? `<div class="section-heading" style="margin-top:14px"><h2>累计谁花得多</h2></div>${allByUser.map((x) => `<div class="stat-row"><span>${esc(x.u.name)}</span><div class="stat-bar"><i style="width:${allTotal ? Math.round((x.v / allTotal) * 100) : 0}%"></i></div><b>${money(x.v)}</b></div>`).join('')}` : ''}${cats.length ? `<div class="section-heading" style="margin-top:14px"><h2>花在哪</h2></div>${cats.map(([k, v]) => `<div class="stat-row"><span>${esc(k)}</span><div class="stat-bar"><i style="width:${Math.round((v / catPeak) * 100)}%"></i></div><b>${money(v)}</b></div>`).join('')}` : ''}</section>`
    : ''
  return [
    title('共同账本', '一起花的钱，也是共同生活的一部分。', 'new-ledger', '记一笔', 'book'),
    markup(scopeBar),
    markup(summary),
    markup(
      items.length
        ? items.map(recordCard).join('')
        : empty('账本还是空的', '可以手动记一笔，或粘贴支付文本自动解析。', 'new-ledger', '记第一笔'),
    ),
  ]
}
