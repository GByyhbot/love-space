import { h } from 'vue'
import { markup } from './ui'
export default function watchBrowseMarkup(props) {
  const { W, esc } = props.models.watchBrowseMarkup()

  const services = W.dramaSources?.services || []
  const hppNotice =
    W.hppEnabled === false
      ? '<div class="platform-note">服务端未启用 HPP JS 插件扩展（WATCH_SERVER_HPP=0），当前可用「空间视频」与「Happy Capy 剧集源」。</div>'
      : ''
  return [
    h('div', { class: 'subpage-bar' }, [
      h('div', {}, [
        h('h1', {}, ['选片源']),
        h('p', { class: 'meta' }, ['选择空间视频或在线剧集源同步播放']),
      ]),
      h('div', { class: 'inline-actions', style: 'margin:0' }, [
        h('button', { type: 'button', class: 'chip-btn', 'data-action': 'watch-nav', 'data-id': 'room' }, [
          '← 回房间',
        ]),
        h('button', { type: 'button', class: 'chip-btn', 'data-action': 'watch-nav', 'data-id': 'plugins' }, [
          '来源管理',
        ]),
      ]),
    ]),
    markup(hppNotice),
    h('section', { class: 'card' }, [
      h('div', { class: 'section-heading' }, [h('h2', {}, ['空间视频（', markup(W.videos.length), '）'])]),
      markup(
        W.videos.length
          ? `<div class="grid-auto">${W.videos
              .map(
                (v) => `<div class="kv-card">
          <strong>${esc(v.name || '未命名视频')}</strong>
          <small>${v.status === 'ready' ? '可播放' : esc(v.status || '')}</small>
          <div class="inline-actions"><button type="button" class="button primary small" data-action="watch-pick-media" data-id="${esc(v.id)}" data-title="${esc(v.name || '空间视频')}">一起看</button></div>
        </div>`,
              )
              .join('')}</div>`
          : '<p class="meta">空间里还没有上传视频，可在聊天或时光中上传视频。</p>',
      ),
    ]),
    h('section', { class: 'card' }, [
      h('div', { class: 'section-heading' }, [h('h2', {}, ['Happy Capy 剧集源'])]),
      ...services.map((service) => {
        const available = (service.providers || []).filter((p) => p.enabled !== false && p.usable !== false)
        return h('div', { key: service.id }, [
          h('strong', service.name || service.id),
          h(
            'div',
            { class: 'chip-row' },
            available.length
              ? available.map((provider) =>
                  h(
                    'button',
                    {
                      type: 'button',
                      key: provider.id,
                      class: 'chip-btn',
                      'data-action': 'watch-capy-browse',
                      'data-sid': service.id,
                      'data-pid': provider.id,
                    },
                    provider.title || provider.name || provider.id,
                  ),
                )
              : h(
                  'span',
                  { class: 'meta' },
                  service.online === false ? '服务暂时无法连接，请检查来源设置。' : '暂无可用片源',
                ),
          ),
        ])
      }),
      !services.length &&
        h('p', { class: 'meta' }, W.dramaSources?.unavailable ? '片源列表加载失败。' : '尚未配置剧集源。'),
      (!services.length || services.some((s) => s.online === false)) &&
        h('div', { class: 'inline-actions' }, [
          h(
            'button',
            { type: 'button', class: 'button soft small', 'data-action': 'watch-retry-sources' },
            '重新加载片源',
          ),
          h(
            'button',
            { type: 'button', class: 'chip-btn', 'data-action': 'watch-nav', 'data-id': 'plugins' },
            '来源管理',
          ),
        ]),
    ]),
    markup(
      W.browseItems.length
        ? `<section class="card"><div class="section-heading"><h2>剧集列表</h2></div><div class="grid-auto">${W.browseItems.map((it) => `<div class="kv-card"><strong>${esc(it.title || it.name || it.id)}</strong><div class="inline-actions"><button type="button" class="button soft small" data-action="watch-capy-detail" data-id="${esc(it.id)}" data-title="${esc(it.title || '')}">选集播放</button></div></div>`).join('')}</div></section>`
        : '',
    ),
  ]
}
