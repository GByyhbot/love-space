import { h } from 'vue'
import { markup, title } from './ui'
export default function channelsPage(props) {
  const {
    isNativeApp,
    browserPushSupported,
    icon,
    state,
    button,
    esc,
    channelNames,
    eventLabel,
    empty,
    dateLabel,
  } = props.models.channelsPage()

  const native = isNativeApp(),
    supported = browserPushSupported()
  const webpushCard = native
    ? ''
    : `<section class="card webpush-card"><div class="section-heading"><h2>${icon('bell')} 浏览器系统通知</h2><span class="status-pill ${state.webpush?.local ? 'sent' : 'pending'}">${state.webpush?.local ? '本设备已开启' : state.webpush?.devices ? `已绑定 ${state.webpush.devices} 台设备` : '尚未开启'}</span></div><p class="meta">网页关闭或切到后台时，也可由系统送达提醒。锁屏通知只显示通用提示，不包含聊天或心愿内容。${/iphone|ipad|ipod/i.test(navigator.userAgent) ? ' iPhone/iPad 请先将恋爱空间添加到主屏幕，再开启通知。' : ''}</p>${!supported ? '<p class="small-note">当前浏览器不支持网页系统通知，请使用支持通知的浏览器或配置其他通知渠道。</p>' : state.webpush?.local ? `<div class="inline-actions">${button('发送测试通知', 'test-webpush', 'small soft', 'bell')}${button('关闭本设备通知', 'disable-webpush', 'small secondary')}</div>` : button('开启本设备通知', 'enable-webpush', 'small primary', 'bell')}</section>`
  return [
    title('不错过，每一份在意', '让想念与提醒，抵达你喜欢的地方。', 'new-channel', '添加渠道', 'bell'),
    markup(webpushCard),
    h('p', { class: 'hint' }, [
      '可同时启用多个渠道，各自设置事件和免打扰时间。外部通知只发送提醒摘要，详情请登录空间查看。测试发送会跳过免打扰。',
    ]),
    h('div', { class: 'channel-list' }, [
      markup(
        state.channels.length
          ? state.channels
              .map(
                (c) =>
                  `<div class="card"><span class="stat-icon">${icon('bell')}</span><div><h3>${esc(c.name)}</h3><p class="meta">${channelNames[c.kind]} · ${c.quiet_start === c.quiet_end ? '全天接收' : c.quiet_start + ':00–' + c.quiet_end + ':00 免打扰'}<br>${c.events.map((x) => eventLabel(x)).join('、')}</p></div><div class="inline-actions">${button('测试', 'test-channel', 'small soft', '', `data-id="${c.id}"`)}${button('移除', 'delete-channel', 'small secondary', '', `data-id="${c.id}"`)}</div></div>`,
              )
              .join('')
          : empty(
              '选择你的提醒方式',
              '支持邮件、Bark、Server酱、PushPlus、企业微信、Telegram、钉钉、飞书、ntfy 和 Webhook。',
              'new-channel',
              '添加第一个渠道',
            ),
      ),
    ]),
    h('section', { class: 'card' }, [
      h('div', { class: 'section-heading' }, [
        h('h2', {}, ['最近发送记录']),
        markup(button('刷新', 'refresh', 'small secondary')),
      ]),
      markup(
        state.deliveries.length
          ? state.deliveries
              .map(
                (d) =>
                  `<div class="delivery"><div><p>${esc(d.title)} · ${esc(d.name)}</p><small class="meta">${d.error ? esc(d.error) : d.sent_at ? dateLabel(d.sent_at) : '等待发送'} · 尝试 ${d.attempts} 次</small></div><span class="status-pill ${d.status}">${{ sent: '已发送', pending: '待发送', sending: '发送中', failed: '失败', merged: '已合并', skipped: '已跳过' }[d.status]}</span>${d.status === 'failed' ? button('重试', 'retry-delivery', 'small secondary', '', `data-id="${d.id}"`) : ''}</div>`,
              )
              .join('')
          : '<p class="meta">配置好渠道后，点击测试即可验证能否收到通知。</p>',
      ),
    ]),
  ]
}
