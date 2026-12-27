import { h } from 'vue'
import { markup, title } from './ui'
export default function tripOverviewPage(props) {
  const { tripList, esc, tripCountdown, tripEnd, yuan, empty } = props.models.tripOverviewPage()

  const list = tripList()
  return [
    title('双人旅记', '把每一段出发、风景与账单都好好收藏。', 'trip-new', '新建旅记', 'plus'),
    h('div', { class: 'inline-actions', style: 'margin:-6px 0 14px' }, [
      h('button', { type: 'button', class: 'button soft small', 'data-action': 'trip-weather-modal' }, [
        '近期天气预报',
      ]),
      h('button', { type: 'button', class: 'button soft small', 'data-action': 'trip-ai-modal' }, [
        'AI 行程规划',
      ]),
    ]),
    markup(
      list.length
        ? `<div class="grid-auto">${list
            .map((r) => {
              const b = r.body
              const spent = (b.entries || [])
                .filter((e) => e.type === 'cost')
                .reduce((s, e) => s + Number(e.cents || 0) - Number(e.refund || 0), 0)
              const stops = (b.entries || []).filter((e) => e.type === 'stop').length
              return `<article class="card trip-card">
          <div class="section-heading">
            <h3>${esc(b.title)}</h3>
            <span class="status-pill">${tripCountdown(b)}</span>
          </div>
          <p class="meta">${esc(b.date)} 至 ${tripEnd(b)} · ${b.days} 天 · ${stops} 个站点</p>
          <p class="meta" style="margin-top:4px">花费 ${yuan(spent)}${b.budget ? ` / 预算 ${yuan(b.budget)}` : ''}</p>
          <div class="inline-actions">
            <button type="button" class="button primary small" data-action="trip-open" data-id="${r.id}">打开详情</button>
            <button type="button" class="button secondary small" data-action="trip-edit" data-id="${r.id}">编辑</button>
            <button type="button" class="button soft small" data-action="trip-export" data-id="${r.id}">导出</button>
            <button type="button" class="button danger small" data-action="trip-delete" data-id="${r.id}">删除</button>
          </div>
        </article>`
            })
            .join('')}</div>`
        : empty(
            '还没有双人旅记',
            '创建下一趟旅行，一起规划每天的路线、行李与花费。',
            'trip-new',
            '新建第一趟旅记',
          ),
    ),
  ]
}
