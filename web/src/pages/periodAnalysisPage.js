import { h } from 'vue'
import { markup } from './ui'
export default function periodAnalysisPage(props) {
  const {
    periodData,
    periodAnalysis,
    button,
    esc,
    periodWarnings,
    paRound,
    periodDayRows,
    dayStr,
    DAY_MS,
    paMD,
    paVBars,
    paMean,
    paGrouped,
    PERIOD_PAIN,
    paDotRows,
    PERIOD_COLOR,
    PERIOD_MOODS,
    PA_DIS_COLORS,
    PERIOD_DISCHARGE,
    paLine,
  } = props.models.periodAnalysisPage()

  const d = periodData(),
    a = periodAnalysis(d)
  /* 返回走顶栏那个箭头（together 的子页都这样），页面里不再重复放一个 */
  const back = `<div class="page-heading"><div><h1>生理数据分析</h1><p>把这半年的记录，摊成看得懂的变化。</p></div></div>`
  if (!a.eps.length)
    return markup(
      back +
        `<section class="card"><p class="meta">还没有经期记录。回到生理期页点一次「月经来了」，这里就会开始长出图表。</p><div class="inline-actions">${button('回到生理期', 'period-back', 'primary')}</div></section>`,
    )
  const sec = (h2, body, sub = '') =>
    `<section class="card pa-card"><div class="section-heading"><h2>${h2}</h2>${sub ? `<span class="pa-sub">${esc(sub)}</span>` : ''}</div>${body}</section>`
  const legend = (items) =>
    `<p class="pa-legend">${items.map(([c, t, empty]) => `<span><i class="pa-lg-dot${empty ? ' hollow' : ''}" style="${empty ? '' : `background:${c}`}"></i>${esc(t)}</span>`).join('')}</p>`
  const warns = periodWarnings(d)

  /* ① 概览：规律度 + 数据完整度 + 三个基本盘 */
  const grade =
    a.score == null
      ? '样本还太少'
      : a.score >= 85
        ? '很规律'
        : a.score >= 70
          ? '比较规律'
          : a.score >= 55
            ? '有些波动'
            : '波动明显'
  const note =
    a.score == null
      ? '至少记满 3 个完整周期，规律度才有意义。'
      : a.score >= 85
        ? '继续保持，预测会越来越准。'
        : `周期波动 ${paRound(a.sd, 1)} 天，预测日期按前后 ±${Math.max(2, Math.round(a.sd))} 天准备更稳妥。`
  const overview = `<section class="card pa-overview">
  <div class="pa-hero-row">
   <div class="pa-ring" style="background:conic-gradient(var(--primary) ${(a.score || 0) * 3.6}deg, var(--soft) 0)"><span><b>${a.score == null ? '--' : a.score}</b><small>规律度</small></span></div>
   <div class="pa-hero-copy"><h3>${grade}</h3><p>${esc(note)}</p>
    <div class="pa-meter"><i style="width:${a.complete}%"></i></div>
    <small>完整度 ${a.complete}%　·　已记 ${a.filled}/${a.slots} 天</small></div>
  </div>
  <div class="pa-stats">
   <div><span>平均周期</span><strong>${d.cycle}<em>天</em></strong></div>
   <div><span>平均经期</span><strong>${d.length}<em>天</em></strong></div>
   <div><span>记录天数</span><strong>${periodDayRows().length}<em>天</em></strong></div>
  </div>
  ${warns.length ? `<div class="pa-warns"><strong>需要留意</strong>${warns.map((w) => `<p>${esc(w)}</p>`).join('')}<small>按记录推算，不能替代医生判断。</small></div>` : ''}
  <p class="pa-mini">受孕概率为日历推算（低 / 中 / 高），不能作为避孕依据。</p>
  </section>`

  /* ② 经期预测：一周日期条，正中那天是预测日，左右两天算"可能" */
  const pred = (() => {
    if (d.nextStart == null) return ''
    const cells = []
    for (let i = -3; i <= 3; i++) {
      const n = d.nextStart + i,
        iso = dayStr(n),
        cls = i === 0 ? ' on' : Math.abs(i) <= 2 ? ' soft' : ''
      const wd = '日一二三四五六'[new Date(n * DAY_MS).getUTCDay()]
      cells.push(`<span class="pa-day${cls}"><b>${Number(iso.slice(8))}</b><small>周${wd}</small></span>`)
    }
    const due = d.untilNext
    return sec(
      '🔮 经期预测',
      `<p class="pa-lead">预测下次经期将于 <b>${paMD(dayStr(d.nextStart))}</b> 开始，${due >= 0 ? `距离经期开始还有 <b>${due}</b> 天` : `已经推迟 <b>${-due}</b> 天`}。</p>
    <div class="pa-week">${cells.join('')}</div>
    <p class="pa-legend"><span><i class="pa-lg-dot" style="background:var(--primary)"></i>预测开始日</span><span><i class="pa-lg-dot" style="background:var(--soft-strong)"></i>可能的开始日</span></p>`,
      d.estimated ? '参考值' : '',
    )
  })()

  /* ③ 周期变化：最近一个周期 + 历史横向条 */
  const cycleSec = (() => {
    const rows = a.cycleRows
      .slice(0, 6)
      .map((r) => {
        if (r.cur)
          return `<div class="pa-row"><span class="pa-date">${paMD(dayStr(r.date))}</span><span class="pa-chip">当前第 ${r.days} 天</span><span class="pa-track"><i style="width:${Math.round((r.days / a.cycleMax) * 100)}%"></i></span><b>${r.days}天</b></div>`
        const diff = r.gap - Math.round(d.cycle)
        return `<div class="pa-row"><span class="pa-date">${paMD(dayStr(r.date))}</span><span class="pa-diff${diff < 0 ? ' early' : diff > 0 ? ' late' : ''}">${diff === 0 ? '准时' : diff < 0 ? `提前 ${-diff} 天` : `推迟 ${diff} 天`}</span><span class="pa-track"><i style="width:${Math.round((r.gap / a.cycleMax) * 100)}%"></i></span><b>${r.gap}天</b></div>`
      })
      .join('')
    const gapNow = a.eps.length > 1 ? a.eps[a.eps.length - 1].start - a.eps[a.eps.length - 2].start : null
    const diffNow = gapNow == null ? null : gapNow - Math.round(d.cycle)
    const range =
      a.eps.length > 1
        ? `${paMD(dayStr(a.eps[a.eps.length - 2].start))} – ${paMD(dayStr(a.eps[a.eps.length - 1].start - 1))}`
        : ''
    const kpi =
      gapNow == null
        ? ''
        : `<div class="pa-kpi"><div><span>最近 1 个周期</span><strong>${gapNow} 天 <em class="pa-tag${gapNow >= 21 && gapNow <= 35 ? '' : ' warn'}">${gapNow >= 21 && gapNow <= 35 ? '正常' : '需留意'}</em></strong></div>
   <div><span>比平均周期</span><strong>${diffNow === 0 ? '相同' : diffNow < 0 ? `短 ${-diffNow} 天` : `长 ${diffNow} 天`}</strong></div></div>`
    return sec(
      '🗓 周期变化',
      kpi +
        `<p class="pa-mini">近期周期天数${range ? `　·　最近一次 ${range}` : ''}</p><div class="pa-list">${rows}</div>`,
    )
  })()

  /* ④ 经期变化：本次天数 + 近期柱状 */
  const lenSec = (() => {
    const bars = a.eps.slice(-6).map((e, i, arr) => ({
      label: `${Number(dayStr(e.start).slice(5, 7))}/${Number(dayStr(e.start).slice(8))}`,
      v: e.length,
      now: i === arr.length - 1,
    }))
    const lastLen = a.last ? a.last.length : 0,
      prevLen = a.prev ? a.prev.length : null
    const diff = prevLen == null ? null : lastLen - prevLen
    return sec(
      '💧 经期变化',
      `<div class="pa-kpi"><div><span>本次经期</span><strong>${lastLen} 天 <em class="pa-tag${lastLen >= 2 && lastLen <= 7 ? '' : ' warn'}">${lastLen >= 2 && lastLen <= 7 ? '正常' : '需留意'}</em></strong></div>
     <div><span>和上个周期</span><strong>${diff == null ? '—' : diff === 0 ? '相同' : diff > 0 ? `多 ${diff} 天` : `少 ${-diff} 天`}</strong></div></div>
    <p class="pa-mini">近期经期天数</p>${paVBars(bars, { aria: '近期每次经期的天数' })}`,
    )
  })()

  /* ⑤ 流量 / ⑥ 痛经：同一套分组柱，两边的档位都是 1–5 */
  const flowRows = a.flow
  const flowText = (() => {
    const cur = flowRows.filter((r) => r.cur != null),
      his = flowRows.filter((r) => r.hist != null)
    if (!cur.length) return '这个周期还没记流量'
    if (!his.length) return '再多记一次经期，就能和近半年对比'
    const x = paMean(cur.map((r) => r.cur)),
      y = paMean(his.map((r) => r.hist)),
      dd = x - y
    return Math.abs(dd) < 0.4
      ? '和近半年差不多'
      : dd > 0
        ? `比近半年偏多一点（约高 ${paRound(dd, 1)} 档）`
        : `比近半年偏少一点（约低 ${paRound(Math.abs(dd), 1)} 档）`
  })()
  const flowSec = flowRows.length
    ? sec(
        '🩸 流量变化',
        `<p class="pa-kpi-line">本周期流量对比近半年：<b>${esc(flowText)}</b></p>${paGrouped(flowRows, { max: 5, aria: '按经期第几天对比本周期与近半年的经量档位' })}${legend(
          [
            ['var(--primary)', '本周期'],
            ['#A98BD8', '近半年'],
            ['', '未记录', 1],
          ],
        )}`,
      )
    : ''

  const painRows = a.pain
  const painText = (() => {
    const cur = painRows.filter((r) => r.cur != null)
    if (!cur.length) return '这个周期还没记痛经'
    const peak = cur.slice().sort((x, y) => (y.cur || 0) - (x.cur || 0))[0]
    if (!peak.cur) return '这个周期完全没痛，挺好的'
    const nm = (PERIOD_PAIN[peak.cur] || [])[0] || ''
    return `这个周期最痛是「${nm}」，出现在${peak.label}`
  })()
  const painSec = painRows.length
    ? sec(
        '⚡ 痛经情况',
        `<p class="pa-kpi-line">${esc(painText)}</p><div class="pa-offset">${paGrouped(painRows, { max: 5, aria: '按经期第几天对比本周期与近半年的痛经程度' })}</div>${legend(
          [
            ['var(--primary)', '本周期'],
            ['#A98BD8', '近半年'],
            ['', '未记录', 1],
          ],
        )}`,
      )
    : ''

  /* ⑦ 颜色变化：一天一个点 */
  const colBuf = a.color,
    usedColors = new Set([...colBuf.cur, ...colBuf.his].filter(Boolean))
  const colorSec = usedColors.size
    ? sec(
        '🎨 颜色变化',
        `${paDotRows([
          {
            name: '本周期',
            cells: colBuf.cur.map((v, i) => ({
              color: v ? PERIOD_COLOR[v][1] : null,
              tip: v ? `第${i + 1}天 ${PERIOD_COLOR[v][0]}` : `第${i + 1}天未记录`,
            })),
          },
          {
            name: '近半年',
            cells: colBuf.his.map((v, i) => ({
              color: v ? PERIOD_COLOR[v][1] : null,
              tip: v ? `第${i + 1}天 ${PERIOD_COLOR[v][0]}` : `第${i + 1}天未记录`,
            })),
          },
        ])}
   ${legend([...usedColors].map((v) => [PERIOD_COLOR[v][1], PERIOD_COLOR[v][0]]).concat([['', '未记录', 1]]))}`,
      )
    : ''

  /* ⑧ 症状排行：沿用工具页的 .stat-row，不另造图表 */
  const syms = Object.entries(a.symCount)
    .sort((x, y) => y[1] - x[1])
    .slice(0, 6)
  const symSec = syms.length
    ? sec(
        '💊 常出现的症状',
        syms
          .map(
            ([s, n]) =>
              `<div class="stat-row"><span>${esc(s)}</span><div class="stat-bar"><i style="width:${Math.round((n / syms[0][1]) * 100)}%"></i></div><b>${n} 次</b></div>`,
          )
          .join(''),
      )
    : ''

  /* ⑨ 心情 */
  const moods = Object.entries(a.moodCount)
    .sort((x, y) => y[1] - x[1])
    .slice(0, 8)
  const moodSec = moods.length
    ? sec(
        '😊 心情',
        `<div class="pa-chips">${moods
          .map(([id, n]) => {
            const m = PERIOD_MOODS[Number(id) - 1] || ['🙂', '心情']
            return `<span class="pa-chip-mood"><i>${m[0]}</i>${esc(m[1])}<b>${n}</b></span>`
          })
          .join('')}</div>
   <p class="pa-mini">共 ${Object.values(a.moodCount).reduce((s, n) => s + n, 0)} 次心情记录</p>`,
      )
    : ''

  /* ⑩ 白带：点阵，颜色按 5 档 */
  const disBuf = a.discharge
  const disSec =
    disBuf.cur.some(Boolean) || disBuf.his.some(Boolean)
      ? sec(
          '💧 白带变化',
          `${paDotRows([
            {
              name: '本周期',
              cells: disBuf.cur.map((v, i) => ({
                color: v ? PA_DIS_COLORS[v] : null,
                tip: v ? `第${i + 1}天 ${PERIOD_DISCHARGE[v][0]}` : `第${i + 1}天未记录`,
              })),
            },
            {
              name: '近半年',
              cells: disBuf.his.map((v, i) => ({
                color: v ? PA_DIS_COLORS[v] : null,
                tip: v ? `第${i + 1}天 ${PERIOD_DISCHARGE[v][0]}` : `第${i + 1}天未记录`,
              })),
            },
          ])}
   ${legend(
     Object.entries(PERIOD_DISCHARGE)
       .map(([v, it]) => [PA_DIS_COLORS[v], it[0]])
       .concat([['', '未记录', 1]]),
   )}`,
        )
      : ''

  /* ⑪ 爱爱 */
  const sexSec = sec(
    '💗 爱爱',
    `<p class="pa-kpi-line">本周期 <b>${a.sexThisCycle}</b> 次，累计 <b>${a.sexCount}</b> 次</p>
   <p class="pa-mini">近 6 个月</p>${paVBars(a.monthly, { aria: '近 6 个月每个月的次数' })}`,
  )

  /* ⑫ 体温 / ⑬ 体重：有两次以上记录才画线 */
  const tempSec =
    a.temp.length > 1
      ? sec(
          '🌡️ 体温',
          paLine(
            a.temp.map((p, i) => ({ ...p, i })),
            { color: '#2F9E88', fmt: (v) => v.toFixed(1) + '℃', aria: '体温记录折线' },
          ),
        )
      : ''
  const weightSec =
    a.weight.length > 1
      ? sec(
          '⚖️ 体重',
          paLine(
            a.weight.map((p, i) => ({ ...p, i })),
            { color: '#7A93C4', fmt: (v) => v.toFixed(1), aria: '体重记录折线' },
          ),
        )
      : ''

  const tips = `<p class="small-note pa-foot">图表只反映记过的那几天。想让它更准，经期每天顺手点两下就够了。</p>`
  return [
    markup(back),
    markup(overview),
    markup(pred),
    markup(cycleSec),
    markup(lenSec),
    markup(flowSec),
    markup(painSec),
    markup(colorSec),
    markup(symSec),
    markup(moodSec),
    markup(disSec),
    markup(sexSec),
    markup(tempSec),
    markup(weightSec),
    markup(tips),
  ]
}
