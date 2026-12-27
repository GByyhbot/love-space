import { h } from 'vue'
import { markup, title } from './ui'
export default function periodPage(props) {
  const {
    periodData,
    state,
    today,
    cycleHero,
    dayStr,
    phaseBar,
    periodDayRows,
    periodTopCard,
    periodLogCard,
    esc,
    dayNum,
    avatar,
    person,
    icon,
    periodWarnings,
  } = props.models.periodPage()

  const d = periodData(),
    day = state.periodDay || today()
  /* 生理期不分「我的 / 她的」：两个人共同维护同一条周期，页面长得一样，谁记的都算数。 */
  const hero = d.items.length
    ? `<section class="card period-hero">${cycleHero(d, state.me.user.name)}<p class="meta">下次预计 ${Number(dayStr(d.nextStart).slice(5, 7))} 月 ${Number(dayStr(d.nextStart).slice(8))} 日${d.estimated ? '（参考值）' : ''} · ${d.untilNext >= 0 ? `还有 ${d.untilNext} 天` : `已推迟 ${-d.untilNext} 天`}</p>${d.pending ? `<div class="period-pending"><span class="pp-txt">经期第 ${d.pending.days} 天（待确认）</span><span class="plog-seg"><button type="button" class="seg-btn outline" data-action="period-end" data-day="${today()}">月经走了</button><button type="button" class="seg-btn" data-action="period-more" data-day="${today()}">月经又来了</button></span></div>` : ''}${phaseBar(d)}<div class="stats-hero" style="grid-template-columns:repeat(3,minmax(0,1fr));margin:14px 0 0"><div class="stat-card"><span>平均周期</span><strong>${d.cycle}<em>天</em></strong></div><div class="stat-card"><span>平均经期</span><strong>${d.length}<em>天</em></strong></div><div class="stat-card"><span>记录天数</span><strong>${periodDayRows().length}<em>天</em></strong></div></div></section>`
    : `<section class="card"><div class="section-heading"><h2>🌸 开始记录</h2></div><p class="meta">点下面「月经来了 · 是」，把这次的第一天记下来；之后每天顺手记一点，周期会越来越准。谁记都行，两个人看到的是同一份。</p></section>`
  /* 顺序：主视觉卡 → 整月日历 → 当天记录。日历只留这一份，下面不再重复 */
  const top = `<section class="card period-top-card">${periodTopCard(d)}</section>`
  const log = periodLogCard(day)
  const spread = d.gaps.length > 1 ? Math.max(...d.gaps) - Math.min(...d.gaps) : 0
  const symCount = {}
  periodDayRows().forEach((r) =>
    (r.body.symptoms || []).forEach((s) => {
      if (s !== '没有症状') symCount[s] = (symCount[s] || 0) + 1
    }),
  )
  d.items.forEach((r) =>
    (r.body.symptoms || []).forEach((s) => {
      if (s !== '没有症状') symCount[s] = (symCount[s] || 0) + 1
    }),
  )
  const syms = Object.entries(symCount)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 6)
  const total = Math.max(1, periodDayRows().length + d.episodes.length)
  const symBlock = syms.length
    ? `<section class="card"><div class="section-heading"><h2>常出现的症状</h2></div>${syms.map(([s, n]) => `<div class="stat-row"><span>${esc(s)}</span><div class="stat-bar"><i style="width:${Math.round((n / total) * 100)}%"></i></div><b>${n} 次</b></div>`).join('')}<p class="small-note">${spread > 7 ? `周期波动 ${spread} 天，波动大的时候多留一点休息的时间。` : '周期还算规律，保持记录会更准。'}</p></section>`
    : ''
  /* 一次月经一张卡：碎片行在统计上已经合并，列表里再拆成两三条只会让人以为记错了。
   「编辑 / 删除」对整次生效——删除会把这次的所有碎片行一起删掉。 */
  const hist = d.episodes
    .slice()
    .reverse()
    .map((e) => {
      const startIso = dayStr(e.start),
        endIso = dayStr(e.end),
        len = e.length
      const logs = periodDayRows().filter((x) => {
        const n = dayNum(x.body.date)
        return n >= e.start && n <= e.end
      }).length
      const author = e.frags[0].author
      const symsAll = [...new Set(e.frags.flatMap((r) => r.body.symptoms || []))]
      const words = e.frags
        .map((r) => r.body.content)
        .filter(Boolean)
        .join('\n')
      const ids = e.frags.map((r) => r.id).join(',')
      return `<article class="card"><div class="card-header">${avatar(author)}<div><strong>${esc(startIso.slice(5, 7))} 月 ${esc(startIso.slice(8))} 日开始</strong><small>共 ${len} 天 · ${endIso.slice(5)} 结束${logs ? ` · 记了 ${logs} 天细节` : ''}${e.frags.length > 1 ? ` · 分 ${e.frags.length} 段记的` : ''} · ${esc(person(author).name)} 记录</small></div><div class="card-menu"><details class="more-menu"><summary aria-label="更多操作" title="更多操作">⋯</summary><div class="menu-pop"><button data-action="edit-record" data-id="${e.frags[0].id}">${icon('edit')} 编辑</button><button data-action="period-del-episode" data-ids="${ids}" class="danger">${icon('trash')} 删除这次</button></div></details></div></div>${symsAll.length ? `<div class="tabs" style="flex-wrap:wrap;margin:8px 0 0">${symsAll.map((s) => `<span class="filter-chip">${esc(s)}</span>`).join('')}</div>` : ''}${words ? `<p class="card-text">${esc(words)}</p>` : ''}</article>`
    })
    .join('')
  /* 右上角不再放「记录经期」：记经期已经由下面记录卡的「月经来了 / 月经走了」接管，
    一个动作两个入口只会让人点错。这里换成进入数据分析页的入口。 */
  const headBar = title('生理期', '记下周期，把照顾提前一点。', '')
  // 踩线才提示：正常的时候这块根本不存在，不占地方
  const warns = periodWarnings(d)
  const warnBlock = warns.length
    ? `<section class="card period-warn"><strong>有几点需要留意</strong><ul>${warns.map((w) => `<li>${esc(w)}</li>`).join('')}</ul><small>按记录推算的提示，身体不舒服还是去看医生。</small></section>`
    : ''
  const entry = `<button type="button" class="card analysis-entry" data-action="period-analysis"><span class="ae-ico">📊</span><span class="ae-copy"><strong>数据分析</strong><small>周期、流量、痛经、体温的变化</small></span><span class="ae-go">${icon('arrow')}</span></button>`
  return [
    headBar,
    markup(hero),
    markup(warnBlock),
    markup(entry),
    markup(top),
    markup(log),
    markup(symBlock),
    markup(hist),
  ]
}
