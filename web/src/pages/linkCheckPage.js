import { h } from 'vue'
import { markup, title } from './ui'
export default function linkCheckPage(props) {
  const { state, isNativeApp, empty, esc, linkTone, linkText, icon } = props.models.linkCheckPage()

  const rows = state.linkRoutes,
    native = isNativeApp()
  const body = !rows
    ? empty('还没有检测结果', '点上面的「开始检测」，会依次测一遍每条线路的响应速度。')
    : `<div class="link-list">${rows
        .map(
          (r) => `<div class="link-row${r.current ? ' is-current' : ''}">
      <div class="link-row-main"><strong>${esc(r.name)}</strong><small class="meta">${esc(
        String(r.url || '')
          .replace(/^https?:\/\//, '')
          .replace(/\/$/, ''),
      )}</small></div>
      <span class="link-ms" style="color:${linkTone(r.ms)}">${linkText(r.ms)}</span>
      ${r.current ? '<span class="status-pill sent">当前</span>' : r.best ? '<span class="status-pill">最快</span>' : ''}
      ${r.current || !native ? '' : `<button class="link-use" data-action="link-use" data-id="${esc(r.url)}">切换</button>`}
    </div>`,
        )
        .join('')}</div>`
  return [
    title('链路检测', '看看现在哪条线路最快，也可以手动切换。'),
    h('div', { class: 'inline-actions', style: 'margin:-6px 0 14px' }, [
      markup(
        `<button class="button primary" data-action="link-probe" ${state.linkProbing ? 'disabled' : ''}>${icon('gear')} ${state.linkProbing ? '检测中…' : '开始检测'}</button>`,
      ),
    ]),
    h('section', { class: 'card' }, [markup(body)]),
    h('p', { class: 'hint' }, [
      markup(
        native
          ? '检测在手机本地直接发起，不经过服务器；数值是访问 /api/status 的往返耗时。在这里切换后，下次打开 App 会直接走这条线路。平时不会自动切换——只有当页面超过 6 秒还加载不出来、或这条线路连不上时，才会自动择优换一条。'
          : '当前在浏览器里，只能测到「跨域是否连得上」，数值仅供参考；完整检测与线路切换请在 App 内操作。',
      ),
    ]),
  ]
}
