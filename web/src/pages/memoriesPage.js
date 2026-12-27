import { markup, title } from './ui'
export default function memoriesPage(props) {
  const { state, esc, icon, empty } = props.models.memoriesPage()

  const tab = state.tab || 'list'
  const data = state.memoriesData || {}
  const items = data.items || data.stories || data.records || []
  const tabs = `<div class="sub-tabs">
  <button type="button" class="${tab === 'list' ? 'active' : ''}" data-nav="memories">全部回忆</button>
  <button type="button" class="${tab === 'stories' ? 'active' : ''}" data-nav="memories/stories">回忆故事</button>
  <button type="button" class="${tab === 'annual' ? 'active' : ''}" data-nav="memories/annual">年度回忆</button>
 </div>`
  return [
    title('我们的回忆', '跨年月翻看共同走过的温暖片段。'),
    markup(tabs),
    markup(
      items.length
        ? `<div class="grid-auto">${items.map((it) => `<article class="card"><h3>${esc(it.title || it.body?.title || it.label || it.date || '回忆片段')}</h3><p class="meta">${esc(it.date || it.subtitle || it.month || '')}</p>${it.snippet || it.content || it.body?.content ? `<p class="card-text">${esc(it.snippet || it.content || it.body?.content)}</p>` : ''}${it.id ? `<div class="inline-actions"><button type="button" class="link-btn" data-action="otd-detail" data-id="${esc(it.id)}">查看详情 ${icon('arrow')}</button></div>` : ''}</article>`).join('')}</div>`
        : `<section class="card">${empty('暂时没有可展示的回忆片段', '多记录动态、照片与旅行，回忆辑会自动长出来。')}</section>`,
    ),
  ]
}
