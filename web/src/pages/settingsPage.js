import { h } from 'vue'
import { markup, title } from './ui'
import settingsSubpageMarkup from './settingsSubpageMarkup'
export default function settingsPage(props) {
  const { state, icon, esc } = props.models.settingsPage()

  if (state.tab) {
    const sub = settingsSubpageMarkup(props, state.tab)
    if (sub) return sub
  }
  const v = state.appVersion || {}
  const st = state.storage
  const fmtSize = (b) =>
    b >= 1073741824 ? (b / 1073741824).toFixed(2) + ' GB' : (b / 1048576).toFixed(1) + ' MB'
  const isAdmin = !!state.me.user.admin
  const row = (attr, tone, ico, title, sub) =>
    `<button type="button" class="apple-row" ${attr}><span class="apple-row-icon ${tone}">${icon(ico)}</span><span class="apple-row-body"><strong>${title}</strong>${sub ? `<small>${sub}</small>` : ''}</span>${icon('arrow').replace('class="icon"', 'class="apple-row-arrow"')}</button>`
  const storageStrip =
    isAdmin && st
      ? `<button class="storage-strip" data-nav="backups"><span class="storage-strip-icon">${icon('gear')}</span><span class="storage-strip-body"><strong>已用 ${fmtSize(st.total || 0)}</strong><small>可用 ${fmtSize(st.disk_free || 0)} · ${st.record_count || 0} 条记录 · ${st.media_count || 0} 个媒体文件</small></span><span class="storage-strip-more">备份与存储 ${icon('arrow')}</span></button>`
      : ''
  return [
    title('设置', '管理外观、连接、隐私与数据。'),
    h('h2', { class: 'apple-group-title' }, ['外观']),
    h('div', { class: 'apple-group' }, [
      markup(row('data-nav="settings/space"', 'tone-rose', 'home', '空间信息', '名称与相恋日期')),
      markup(
        row(
          'data-nav="settings/theme"',
          'tone-purple',
          'sun',
          '主题与外观',
          '7 套配色、自定义色、深浅色与字号',
        ),
      ),
      markup(
        row('data-nav="settings/cover"', 'tone-amber', 'image', '主页背景', '海岸手账默认图或合照封面构图'),
      ),
      markup(row('data-nav="settings/chat-wallpaper"', 'tone-sky', 'photo', '聊天背景', '聊天壁纸与暗度')),
      markup(row('data-nav="settings/chat-bubble"', 'tone-pink', 'chat', '聊天气泡', '气泡皮肤与字色镜像')),
    ]),
    h('h2', { class: 'apple-group-title' }, ['连接与提醒']),
    h('div', { class: 'apple-group' }, [
      markup(row('data-nav="channels"', 'tone-coral', 'bell', '提醒渠道', '10 种外部渠道与发送日志')),
      markup(row('data-nav="settings/notify"', 'tone-amber', 'bell', '消息通知', '浏览器通知与 Web Push')),
      markup(row('data-nav="settings/links"', 'tone-blue', 'transfer', '线路与连接', '多线路测速与连接状态')),
      markup(
        row('data-action="tool-music"', 'tone-sky', 'music', '在线音乐设置', '在音乐页管理接口、登录与修复'),
      ),
    ]),
    h('h2', { class: 'apple-group-title' }, ['定位与陪伴']),
    h('div', { class: 'apple-group' }, [
      markup(
        row(
          'data-action="peer-go" data-id="settings"',
          'tone-teal',
          'location',
          '报备设置',
          '共享档位、常用地点、预设与审计',
        ),
      ),
    ]),
    h('h2', { class: 'apple-group-title' }, ['数据与账号']),
    markup(storageStrip),
    h('div', { class: 'apple-group' }, [
      markup(
        row(
          'data-nav="settings/export"',
          'tone-emerald',
          'download',
          '数据导出',
          'ZIP / Markdown / ICS 下载',
        ),
      ),
      markup(
        isAdmin
          ? row(
              'data-nav="backups"',
              'tone-slate',
              'gear',
              '备份与存储',
              '仅管理员可见 · 备份与清理未完成上传',
            )
          : '',
      ),
      markup(
        state.me.users.length < 2
          ? row(
              'data-nav="settings/invite"',
              'tone-rose',
              'heart',
              '邀请另一半入住',
              '生成 24 小时一次性邀请链接',
            )
          : '',
      ),
      markup(row('data-nav="profile"', 'tone-indigo', 'edit', '我的账号', '头像、昵称、密码与退出')),
    ]),
    h('h2', { class: 'apple-group-title' }, ['关于']),
    h('div', { class: 'apple-group' }, [
      h('div', { class: 'apple-row' }, [
        h('span', { class: 'apple-row-icon tone-rose' }, [markup(icon('heart'))]),
        h('span', { class: 'apple-row-body' }, [
          h('strong', {}, ['恋爱空间 Web']),
          h('small', {}, [
            markup(
              v.version
                ? '网页 v' + esc(v.version) + (state.apkVersion ? ' · APK v' + esc(state.apkVersion) : '')
                : '加载中…',
            ),
          ]),
        ]),
      ]),
      markup(row('data-action="check-update"', 'tone-blue', 'info', '检查更新', '查看服务端版本与 APK 信息')),
      markup(
        row(
          'data-action="copy-apk-link"',
          'tone-teal',
          'download',
          '复制 App 下载链接',
          '发给对方或手机浏览器打开',
        ),
      ),
      markup(
        row('data-action="kb-diag"', 'tone-slate', 'gear', '复制键盘诊断数据', '排查移动端输入法高度问题'),
      ),
    ]),
  ]
}
