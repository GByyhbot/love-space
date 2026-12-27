import { h } from 'vue'
import { markup, title } from './ui'
export default function timelinePage(props) {
  const { state, esc, person, recordCard, timelineSkeletonCards, empty, icon, button } =
    props.models.timelinePage()

  const f = state.filters || {},
    posts = state.timelinePosts || []
  const active =
    [
      ['author', '作者'],
      ['date', '日期'],
      ['media', '类型'],
    ].filter(([k]) => f[k]).length + (f.q ? 1 : 0)
  const chips = [
    f.q ? `<span class="filter-chip">“${esc(f.q)}”</span>` : '',
    f.author ? `<span class="filter-chip">${esc(person(f.author).name)}</span>` : '',
    f.date ? `<span class="filter-chip">${esc(f.date)}</span>` : '',
    f.media
      ? `<span class="filter-chip">${{ image: '照片', video: '视频', audio: '语音' }[f.media]}</span>`
      : '',
  ].join('')
  const listHtml = posts.length
    ? ''
    : state.timelineSkeleton
      ? timelineSkeletonCards()
      : empty(
          f.q || active ? '没有符合条件的记录' : '这一页，留给新的故事',
          f.q || active ? '换个条件，或清除筛选再试试。' : '可以发照片、文字、视频，或者留下一段声音。',
          'compose',
        )
  return [
    title('时光', '那些一起走过的日子，都在这里。', 'compose', '记录此刻', 'edit'),
    h(
      'nav',
      { class: 'memory-links', 'aria-label': '回忆入口' },
      [
        ['memories', '我们的回忆'],
        ['on-this-day', '历史上的今天'],
        ['yearbook', '年度回忆'],
      ].map(([id, label]) => h('button', { type: 'button', class: 'chip-btn', 'data-nav': id }, label)),
    ),
    h('div', { class: 'filters' }, [
      h('input', {
        id: 'filter-q',
        placeholder: '搜索我们的故事…',
        value: f.q || '',
        'aria-label': '搜索动态',
      }),
      markup(
        `<details class="filter-box" ${['author', 'date', 'media'].some((k) => f[k]) ? 'open' : ''}><summary>${icon('calendar')} 筛选${active ? `<span class="filter-chip">${active}</span>` : ''}</summary><div class="filter-body">${chips}<select id="filter-author" aria-label="按作者筛选"><option value="">两个人的时光</option>${state.me.users.map((u) => `<option value="${u.id}" ${f.author === u.id ? 'selected' : ''}>${esc(u.name)}</option>`).join('')}</select><input id="filter-date" type="date" value="${esc(f.date || '')}" aria-label="按日期筛选"><select id="filter-media" aria-label="按类型筛选"><option value="">所有记录</option>${[
          ['image', '照片'],
          ['video', '视频'],
          ['audio', '语音'],
        ]
          .map(([id, label]) => `<option value="${id}" ${f.media === id ? 'selected' : ''}>${label}</option>`)
          .join(
            '',
          )}</select>${active ? button('清除筛选', 'clear-filters', 'small secondary') : ''}</div></details>`,
      ),
    ]),
    h('div', { id: 'timeline-list' }, [
      posts.length ? posts.map((post) => markup(recordCard(post), post.id)) : markup(listHtml),
    ]),
    h(
      'div',
      { id: 'timeline-sentinel', class: 'timeline-sentinel', 'aria-hidden': 'true', key: 'sentinel' },
      [h('span', { class: 'dot' }), h('span', { class: 'dot' }), h('span', { class: 'dot' })],
    ),
  ]
}
