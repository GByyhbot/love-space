import { h } from 'vue'
import { markup, title } from './ui'
export default function musicPage(props) {
  const { state, recordsOf, musicSource, musicPanel, paintMusicProgress, esc, musicCard, empty } =
    props.models.musicPage()

  const q = (state.musicQuery || '').trim().toLowerCase(),
    favOnly = !!state.musicFavOnly
  const allItems = recordsOf('music')
    .slice()
    .sort((a, b) => b.created - a.created)
  const items = allItems.filter((r) => {
    if (favOnly && !r.body?.fav) return false
    if (
      q &&
      !`${r.body?.title || ''} ${r.body?.content || ''} ${r.body?.song?.artist || ''}`
        .toLowerCase()
        .includes(q)
    )
      return false
    return true
  })
  const player = allItems.some(musicSource)
    ? `<section class="card" data-music-library>${musicPanel()}</section>`
    : '<div data-music-library></div>'
  queueMicrotask(paintMusicProgress)
  return [
    title('音乐', '一起听歌，收藏喜欢的旋律。', 'new-music', '添加一首歌', 'heart'),
    h('div', { class: 'inline-actions', style: 'margin:-6px 0 12px' }, [
      markup(
        `<button type="button" class="chip-btn${favOnly ? ' active' : ''}" data-action="music-fav-filter">${favOnly ? '❤️ 只看收藏' : '🤍 只看收藏'}</button>`,
      ),
      h('button', { type: 'button', class: 'chip-btn', 'data-action': 'music-settings' }, ['在线音乐设置']),
      h('button', { type: 'button', class: 'chip-btn', 'data-action': 'music-login' }, ['音乐账号登录']),
      h('button', { type: 'button', class: 'chip-btn', 'data-action': 'music-drop-scan' }, ['扫描投递箱']),
    ]),
    markup(
      allItems.length
        ? `<div class="filters" style="margin-bottom:12px"><input id="music-q" placeholder="搜索歌单中的歌曲…" value="${esc(state.musicQuery || '')}" aria-label="搜索歌单"></div>`
        : '',
    ),
    markup(player),
    markup(
      items.length
        ? items.map(musicCard).join('')
        : empty(
            favOnly || q ? '没有匹配的歌曲' : '音乐库还空着',
            favOnly || q ? '试试清空筛选条件。' : '那首一听就想起对方的歌，值得放进来。',
            'new-music',
            '添加第一首',
          ),
    ),
  ]
}
