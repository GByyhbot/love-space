import { h } from 'vue'
import { markup, title } from './ui'
import linkCheckPage from './linkCheckPage'
export default function settingsSubpageMarkup(props, tab) {
  const { state, icon, esc, themeMeta } = props.models.settingsSubpageMarkup()

  const s = state.me.space || {}
  if (tab === 'notify') {
    const perm = 'Notification' in window ? Notification.permission : 'unsupported'
    const permText =
      { granted: '已允许', denied: '已拒绝', default: '尚未询问', unsupported: '浏览器不支持' }[perm] || perm
    return [
      title('消息通知', '管理浏览器通知权限与 Web Push 提醒。'),
      h('div', { class: 'platform-note' }, [
        markup(icon('info')),
        h('span', {}, [
          'Android 原生前台保活、小米/HyperOS 后台放行引导仅适用于原生 App；网页端使用浏览器通知与 Web Push。',
        ]),
      ]),
      h('section', { class: 'card' }, [
        h('div', { class: 'section-heading' }, [
          h('h2', {}, ['浏览器通知权限']),
          markup(`<span class="status-pill ${perm === 'granted' ? 'sent' : 'pending'}">${permText}</span>`),
        ]),
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-nav': 'channels' }, [
            '管理 Web Push 与外部渠道',
          ]),
        ]),
      ]),
    ]
  }
  if (tab === 'export') {
    return [
      title('数据导出', '打包下载你有权查看的记录、媒体与日历。'),
      h('div', { class: 'apple-group' }, [
        h('a', { class: 'apple-row', href: '/api/export', download: '' }, [
          h('span', { class: 'apple-row-icon tone-blue' }, [markup(icon('download'))]),
          h('span', { class: 'apple-row-body' }, [
            h('strong', {}, ['记录与媒体包（ZIP）']),
            h('small', {}, ['导出可见记录与原始附件']),
          ]),
        ]),
        h('a', { class: 'apple-row', href: '/api/export/markdown', download: '' }, [
          h('span', { class: 'apple-row-icon tone-purple' }, [markup(icon('book'))]),
          h('span', { class: 'apple-row-body' }, [
            h('strong', {}, ['Markdown 知识库（第二大脑）']),
            h('small', {}, ['适合导入 Obsidian / Logseq']),
          ]),
        ]),
        h('a', { class: 'apple-row', href: '/api/export/ics', download: '' }, [
          h('span', { class: 'apple-row-icon tone-emerald' }, [markup(icon('calendar'))]),
          h('span', { class: 'apple-row-body' }, [
            h('strong', {}, ['日历订阅（.ics）']),
            h('small', {}, ['纪念日与计划可导入系统日历']),
          ]),
        ]),
      ]),
    ]
  }
  if (tab === 'invite') {
    return [
      title('邀请另一半入住', '生成 24 小时一次性邀请链接。'),
      h('section', { class: 'card' }, [
        h('p', { class: 'meta' }, ['仅在空间未满两人时可生成邀请链接。']),
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'invite' }, [
            '生成邀请链接',
          ]),
        ]),
      ]),
    ]
  }
  if (tab === 'space')
    return [
      title('空间信息', '空间名称与相恋起始日期。'),
      h('section', { class: 'card' }, [
        h('p', { class: 'meta' }, [
          '当前名称：',
          h('strong', {}, [markup(esc(s.name || ''))]),
          ' · 相恋日期：',
          h('strong', {}, [markup(esc(s.since || '未设置'))]),
        ]),
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'space' }, [
            '修改空间信息',
          ]),
        ]),
      ]),
    ]
  if (tab === 'theme')
    return [
      title('主题与外观', '7 套内置主题、自定义色、深浅色、字号与减弱动画。'),
      h('section', { class: 'card' }, [
        h('p', { class: 'meta' }, [
          '当前主题：',
          h('strong', {}, [markup(esc(themeMeta(s.theme, s.custom_color).name))]),
        ]),
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'theme-form' }, [
            '打开主题设置',
          ]),
        ]),
      ]),
    ]
  if (tab === 'cover')
    return [
      title('主页背景', '默认海岸手账插画或自定义合照封面与构图。'),
      h('section', { class: 'card' }, [
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'home-bg' }, [
            '更换主页背景',
          ]),
          h('button', { type: 'button', class: 'button soft small', 'data-action': 'cover-crop' }, [
            '调整构图',
          ]),
        ]),
      ]),
    ]
  if (tab === 'chat-wallpaper')
    return [
      title('聊天背景', '选择内置壁纸或自定义照片并调节暗度。'),
      h('section', { class: 'card' }, [
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'chat-bg' }, [
            '设置聊天背景',
          ]),
        ]),
      ]),
    ]
  if (tab === 'chat-bubble')
    return [
      title('聊天气泡', '挑选聊天气泡皮肤与字色镜像。'),
      h('section', { class: 'card' }, [
        h('div', { class: 'inline-actions' }, [
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'chat-bubble' }, [
            '选择气泡皮肤',
          ]),
        ]),
      ]),
    ]
  if (tab === 'links') return linkCheckPage(props)
  return ''
}
