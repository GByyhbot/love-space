import { markup, title } from './ui'
export default function questPage(props) {
  const { recordsOf, QUEST_IDEAS, esc, icon, recordCard, empty } = props.models.questPage()

  const items = recordsOf('quest')
    .slice()
    .sort((a, b) => (a.body.done ? 1 : 0) - (b.body.done ? 1 : 0))
  const done = items.filter((r) => r.body.done).length,
    total = items.length,
    pct = total ? Math.round((done / total) * 100) : 0
  const back = ''
  const progress = total
    ? `<section class="card"><div class="section-heading"><h2>💫 一起完成 ${done} / ${total}</h2></div><div class="stat-bar big"><i style="width:${pct}%"></i></div><p class="meta">${pct}% · ${pct >= 100 ? '全部做完了，可以写新的清单了' : pct >= 50 ? '已经过半，继续' : '慢慢来，一件一件做'}</p></section>`
    : ''
  const ideas = QUEST_IDEAS.filter(([, t]) => !items.some((r) => r.body.title === t))
  const ideaBlock = `<details class="card"><summary style="cursor:pointer;font-weight:600">没灵感？从精选清单里挑（剩余 ${ideas.length} 条）</summary><div class="tabs" style="flex-wrap:wrap;margin-top:12px">${ideas.length ? ideas.map(([c, t]) => `<button data-action="add-quest" data-title="${esc(t)}" data-cat="${esc(c)}">＋ ${esc(t)}</button>`).join('') : '<p class="meta">精选清单已经全部添加过了。</p>'}</div></details>`
  const customBlock = `<section class="card"><div class="section-heading"><h2>写下你们自己的</h2></div><form id="quest-custom-form" class="quest-custom-form"><div class="quest-input-row"><input id="quest-custom-input" placeholder="想一起做的一件小事…" maxlength="80" required><button type="submit" class="button primary small">${icon('plus')} 加入</button></div><p class="small-note">自定义的小事会标记「自定义」，和精选清单分开展示。</p></form></section>`
  return [
    title('恋爱清单', '一件小事，也是一个故事。', 'new-quest', '添加小事', 'heart'),
    markup(back),
    markup(progress),
    markup(
      items.length
        ? items.map(recordCard).join('')
        : empty('清单还空着', '从下面挑几件，或者写下你们自己的。', 'new-quest', '添加第一件小事'),
    ),
    markup(customBlock),
    markup(ideaBlock),
  ]
}
