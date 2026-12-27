import PeerDock from './PeerDock.vue'
import { h } from 'vue'
import { markup } from './ui'
export default function peerHubPage(props) {
  const {
    currentPeerTab,
    P,
    today,
    esc,
    renderToday,
    renderTrack,
    renderPhone,
    renderPreview,
    renderSensitive,
    renderSettings,
    sideToggle,
    dateBar,
  } = props.models.peerHubPage()

  const tab = currentPeerTab()
  if (!P.date) P.date = today()
  let body = ''
  if (P.unpaired)
    body =
      '<section class="card"><h3>等待另一半加入</h3><p class="meta">两人加入空间后就能互相报备。</p><button class="button primary" data-action="invite">发送邀请</button></section>'
  else if (P.error)
    body = `<section class="card"><h3>读取失败</h3><p class="meta">${esc(P.error)}</p><div class="inline-actions"><button type="button" class="button soft small" data-action="peer-reload">重试</button></div></section>`
  else if (tab === 'today') body = renderToday()
  else if (tab === 'track') body = renderTrack()
  else if (tab === 'phone') body = renderPhone()
  else if (tab === 'preview') body = renderPreview()
  else if (tab === 'sensitive') body = renderSensitive()
  else body = renderSettings()

  const showBar = ['today', 'track', 'phone'].includes(tab)
  return [
    h('div', { class: 'peer-hub-page' }, [
      h('div', { class: 'subpage-bar' }, [
        h('div', {}, [
          h('h1', {}, ['报备中心']),
          h('p', { class: 'meta' }, [
            markup(
              tab === 'settings'
                ? '共享策略、常用地点与审计日志'
                : tab === 'preview'
                  ? '对方视角实时裁剪预览'
                  : tab === 'sensitive'
                    ? '敏感软件过滤'
                    : '实时状态、轨迹足迹与手机使用',
            ),
          ]),
        ]),
        markup(showBar ? sideToggle() : ''),
      ]),
      markup(['today', 'track', 'phone'].includes(tab) ? dateBar() : ''),
      markup(body),
      h(PeerDock, { tab: showBar ? tab : 'settings', compose: showBar }),
    ]),
  ]
}
