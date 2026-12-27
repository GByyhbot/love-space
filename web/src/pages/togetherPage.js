import { h } from 'vue'
import { markup, title } from './ui'
export default function togetherPage(props) {
  const { state, toolsList, recordsOf, recordCard, empty, icon } = props.models.togetherPage()

  if (state.tab) {
    const meta = toolsList.find((x) => x[0] === state.tab)
    if (meta)
      return [
        title(
          meta[2],
          meta[3],
          'new-' + state.tab,
          '添加' +
            {
              anniversary: '纪念日',
              wish: '愿望',
              mood: '心情',
              note: '留言',
              question: '问题',
              habit: '目标',
            }[state.tab],
        ),
        markup(
          state.tab === 'question'
            ? '<p class="hint">可以写下自己的问题，也可以从内置题目里挑一个。双方回答后才揭晓彼此的答案。</p>'
            : '',
        ),
        markup(
          recordsOf(state.tab).length
            ? recordsOf(state.tab).map(recordCard).join('')
            : empty('给我们，多一点小小的仪式感', meta[3], 'new-' + state.tab, '现在开始'),
        ),
      ]
  }
  const row = (attr, tone, ico, title, sub) =>
    `<button type="button" class="apple-row" ${attr}><span class="apple-row-icon ${tone}">${icon(ico)}</span><span class="apple-row-body"><strong>${title}</strong><small>${sub}</small></span>${icon('arrow').replace('class="icon"', 'class="apple-row-arrow"')}</button>`
  return [
    title('关于我们', '把喜欢落在实处，把日子过成纪念。'),
    h('div', { class: 'tools-grid', style: 'margin-bottom:12px' }, [
      h('button', { type: 'button', class: 'tool-card tool-card-wide', 'data-action': 'tool-period' }, [
        h('span', { class: 'tool-emoji' }, ['🌸']),
        h('span', { class: 'tool-wide-copy' }, [
          h('h3', {}, ['生理期']),
          h('p', {}, ['记下周期与分析，把照顾提前一点']),
        ]),
        h('span', { class: 'tool-wide-go' }, [markup(icon('arrow'))]),
      ]),
      h(
        'button',
        { type: 'button', class: 'tool-card tool-card-wide', 'data-action': 'peer-go', 'data-id': 'today' },
        [
          h('span', { class: 'tool-emoji' }, ['📍']),
          h('span', { class: 'tool-wide-copy' }, [
            h('h3', {}, ['报备中心']),
            h('p', {}, ['今日状态、轨迹足迹、手机使用与隐私设置']),
          ]),
          h('span', { class: 'tool-wide-go' }, [markup(icon('arrow'))]),
        ],
      ),
    ]),
    h('h2', { class: 'apple-group-title' }, ['日常互动']),
    h('div', { class: 'apple-group' }, [
      markup(
        row(
          'data-action="tool-anniversary"',
          'tone-rose',
          'calendar',
          '纪念日',
          '每个重要的日子，都认真对待',
        ),
      ),
      markup(
        row('data-action="tool-calendar"', 'tone-coral', 'calendar', '共同年历', '重要的日子，一眼看清'),
      ),
      markup(row('data-action="tool-mood"', 'tone-amber', 'smile', '心情手记', '晴天雨天，都想陪着你')),
      markup(row('data-action="tool-note"', 'tone-pink', 'chat', '悄悄留言', '有些喜欢，值得慢慢读')),
      markup(row('data-action="tool-wish"', 'tone-purple', 'star', '共同愿望', '把一起想做的事，一件件实现')),
      markup(row('data-action="tool-question"', 'tone-indigo', 'info', '情侣问答', '每天再多了解彼此一点')),
      markup(
        row('data-action="tool-habit"', 'tone-emerald', 'check', '共同打卡', '和你一起，成为更好的我们'),
      ),
    ]),
    h('h2', { class: 'apple-group-title' }, ['计划与回忆']),
    h('div', { class: 'apple-group' }, [
      markup(
        row('data-action="tool-quest"', 'tone-rose', 'heart', '恋爱清单', '一起做完这些小事，就是我们的故事'),
      ),
      markup(
        row('data-action="tool-trips"', 'tone-teal', 'location', '双人旅记', '路线、地图、花费、行李与回忆'),
      ),
      markup(
        row(
          'data-action="tool-ledger"',
          'tone-emerald',
          'transfer',
          '共同账本',
          '共同/个人范围切换与账单文本解析',
        ),
      ),
      markup(row('data-action="tool-music"', 'tone-sky', 'music', '音乐', '歌单、歌词、收藏与在线设置')),
      markup(row('data-nav="watch"', 'tone-indigo', 'film', '一起看', '房间同步播放、片源与来源管理')),
      markup(row('data-nav="dashboard"', 'tone-blue', 'grid', '数据看板', '我们的点滴，都在这里')),
      markup(row('data-nav="weekly"', 'tone-amber', 'clock', '回忆周报', '把这一周，收进一封信')),
    ]),
    h('h2', { class: 'apple-group-title' }, ['回忆与扩展（含网页独有）']),
    h('div', { class: 'apple-group' }, [
      markup(row('data-nav="memories"', 'tone-pink', 'star', '我们的回忆', '共同回忆、故事辑与年度回顾')),
      markup(
        row(
          'data-nav="imports"',
          'tone-slate',
          'book',
          '聊天记录导入（Web 独有）',
          '导入微信 / QQ / 抖音聊天记录',
        ),
      ),
      markup(row('data-nav="figure"', 'tone-purple', 'camera', '情侣摆拍参考', '照着姿势参考，拍一张')),
    ]),
  ]
}
