import AlbumToolbar from './AlbumToolbar.vue'
import PhotoGrid from './PhotoGrid.vue'
import AlbumMore from './AlbumMore.vue'
import { h } from 'vue'
import { markup, title } from './ui'
export default function albumsPage(props) {
  const {
    state,
    recordsOf,
    isAlbumLocked,
    esc,
    button,
    albumLockGateHtml,
    loadAlbumPhotos,
    empty,
    monthKeyOf,
  } = props.models.albumsPage()

  const selected = state.album || '',
    view = state.tab === 'map' ? 'map' : state.albumView || 'album'
  const albums = recordsOf('album')
  const list = state.albumPhotos
  const anyUnlocked = Boolean(state.unlockedAlbumScopes?.shared || state.unlockedAlbumScopes?.personal)
  const selectedLocked = isAlbumLocked(selected)
  const views = h(AlbumToolbar, {
    view,
    cols: state.albumCols,
    unlocked: anyUnlocked,
    albums,
    selected,
    total: list ? state.albumTotal || list.length : state.photos.length,
  })
  const editRow = selected
    ? `<div class="inline-actions" style="margin:0 0 18px">${button('编辑相册', 'edit-record', 'small secondary', 'edit', `data-id="${selected}"`)}${button('删除相册分类', 'delete-record', 'small secondary', 'trash', `data-id="${selected}"`)}${recordsOf('album').find((a) => a.id === selected)?.body?.lock_mode ? button('管理密码', 'album-lock-setup', 'small soft', 'lock', `data-scope="${recordsOf('album').find((a) => a.id === selected).body.lock_mode}"`) : ''}</div>`
    : ''
  if (selectedLocked)
    return [title('我们的相册', '一起看走过的地方，留下的瞬间。'), views, markup(albumLockGateHtml(selected))]
  if (view === 'map') {
    const showTrips = state.routeParam === 'trips' || !!state.mapShowTrips
    return [
      title('我们的相册', '一起看走过的地方，留下的瞬间。', 'upload-album', '上传照片', 'photo'),
      views,
      h('div', { class: 'inline-actions', style: 'margin:0 0 10px' }, [
        markup(
          `<button type="button" class="chip-btn${showTrips ? ' active' : ''}" data-action="album-trips-toggle">${showTrips ? '✓ 已叠加共同旅行足迹' : '叠加共同旅行足迹'}</button>`,
        ),
      ]),
      h('div', { class: 'photo-map-wrap' }, [
        h('button', { class: 'photo-map-back', 'data-action': 'album-view', 'data-view': 'album' }, [
          '← 回相册',
        ]),
        h('span', { id: 'photo-map-count', class: 'photo-map-count' }),
        h('div', { id: 'photo-map', onVnodeBeforeUnmount: () => window.PhotoMap?.close() }),
        h('div', { id: 'photo-map-drawer', class: 'photo-map-drawer', hidden: '' }),
      ]),
    ]
  }
  const grid = (items) => h(PhotoGrid, { items, compact: state.albumCols === 4 })
  let body
  if (!list) {
    body = h(
      'div',
      {
        class: 'album-loading',
        role: 'status',
        key: selected + view,
        onVnodeMounted: () => loadAlbumPhotos(true),
      },
      '正在整理照片…',
    )
  } else if (!list.length) {
    body = markup(
      empty(
        '每一张，都是喜欢你的证据',
        '直接上传，或在发布动态时添加照片，都会收藏在这里。',
        'upload-album',
        '上传第一张照片',
        'photo',
      ),
    )
  } else if (view === 'date') {
    const groups = {}
    list.forEach((p) => {
      const stamp = p.taken_at || 0
      const key = stamp > 0 ? monthKeyOf(stamp) : ''
      ;(groups[key] = groups[key] || []).push(p)
    })
    body = Object.keys(groups)
      .sort((a, b) => {
        if (!a) return 1
        if (!b) return -1
        return b.localeCompare(a)
      })
      .map((key) => {
        const title = key ? `${key.slice(0, 4)} 年 ${Number(key.slice(5))} 月` : '无拍摄时间'
        return h('section', { class: 'album-group', key, 'data-month-key': key || 'none' }, [
          h('h3', { class: 'album-group-head' }, [title, h('small', groups[key].length + ' 张')]),
          grid(groups[key]),
        ])
      })
  } else body = grid(list)
  const more =
    list?.length && state.albumHasMore
      ? h(AlbumMore, { key: state.albumNextCursor, load: loadAlbumPhotos })
      : null
  return [
    title('我们的相册', '一起看走过的地方，留下的瞬间。', 'upload-album', '上传照片', 'photo'),
    views,
    markup(editRow),
    body,
    more,
  ]
}
