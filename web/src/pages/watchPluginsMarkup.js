import { h } from 'vue'
import { markup } from './ui'
export default function watchPluginsMarkup(props) {
  const { W, esc } = props.models.watchPluginsMarkup()

  const services = W.dramaSources?.services || []
  return [
    h('div', { class: 'subpage-bar' }, [
      h('div', {}, [
        h('h1', {}, ['来源管理']),
        h('p', { class: 'meta' }, ['管理 Happy Capy 服务与可选 HPP 扩展']),
      ]),
      h('button', { type: 'button', class: 'chip-btn', 'data-action': 'watch-nav', 'data-id': 'browse' }, [
        '← 回选片源',
      ]),
    ]),
    markup(
      W.hppEnabled === false
        ? '<div class="platform-note">服务端未启用 HPP 扩展源（WATCH_SERVER_HPP=0）；Android 端本地运行 HPP 插件。</div>'
        : '',
    ),
    h('section', { class: 'card' }, [
      h('div', { class: 'section-heading' }, [
        h('h2', {}, ['Happy Capy 服务']),
        h('div', { class: 'inline-actions', style: 'margin:0' }, [
          h('button', { type: 'button', class: 'button soft small', 'data-action': 'watch-capy-diag' }, [
            '诊断状态',
          ]),
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'watch-capy-add' }, [
            '添加服务',
          ]),
        ]),
      ]),
      markup(
        services.length
          ? services
              .map(
                (s) => `<div class="peer-usage-row">
          <div><strong>${esc(s.name || s.id)}</strong><small class="meta">${esc(s.base || '')}</small></div>
          <button type="button" class="button danger small" data-action="watch-capy-del" data-id="${esc(s.id)}">移除</button>
        </div>`,
              )
              .join('')
          : '<p class="meta">暂无已添加的 Happy Capy 服务。</p>',
      ),
    ]),
    markup(
      W.diag
        ? `<section class="card"><h2>诊断报告</h2><pre style="white-space:pre-wrap;font-size:var(--fs-xs);max-height:300px;overflow:auto">${esc(JSON.stringify(W.diag, null, 2))}</pre></section>`
        : '',
    ),
  ]
}
