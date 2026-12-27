import { h } from 'vue'
import { markup, title } from './ui'
export default function backupsPage(props) {
  const { state, icon, esc, dateLabel, empty } = props.models.backupsPage()

  const s = state.storage || {}
  const fmt = (b) =>
    b >= 1073741824 ? (b / 1073741824).toFixed(2) + ' GB' : (b / 1048576).toFixed(1) + ' MB'
  const pct = s.disk_total ? Math.round((1 - s.disk_free / s.disk_total) * 100) : 0
  const kindTotal = s.media_by_kind ? Object.values(s.media_by_kind).reduce((a, b) => a + b, 0) : 0
  const kindBars = [
    ['image', '照片'],
    ['video', '视频'],
    ['audio', '语音'],
  ]
    .map(([k, l]) => {
      const v = s.media_by_kind?.[k] || 0
      return `<div class="storage-bar"><span>${l}</span><div class="bar-track"><div class="bar-fill" style="width:${kindTotal ? Math.round((v / kindTotal) * 100) : 0}%"></div></div><span class="meta">${fmt(v)}</span></div>`
    })
    .join('')
  return [
    title('让回忆，有一个安心的家', '完整备份、迁移和恢复。', 'backup', '立即备份', 'download'),
    h('section', { class: 'card storage-panel' }, [
      h('div', { class: 'section-heading' }, [
        h('h2', {}, [markup(icon('gear')), ' 存储占用']),
        h('button', { type: 'button', class: 'button soft small', 'data-action': 'clear-partials' }, [
          '清理未完成的上传',
        ]),
      ]),
      h('div', { class: 'storage-overview' }, [
        h('div', { class: 'storage-stat' }, [
          h('strong', {}, [markup(fmt(s.total || 0))]),
          h('small', {}, ['已使用']),
        ]),
        h('div', { class: 'storage-stat' }, [
          h('strong', {}, [markup(fmt(s.disk_free || 0))]),
          h('small', {}, ['可用空间']),
        ]),
        h('div', { class: 'storage-stat' }, [
          h('strong', {}, [markup(pct), '%']),
          h('small', {}, ['磁盘占用率']),
        ]),
      ]),
      markup(kindBars),
      h('div', { class: 'storage-meta' }, [
        h('p', { class: 'meta' }, [
          '数据库 ',
          markup(fmt(s.db || 0)),
          ' · 备份 ',
          markup(fmt(s.backups || 0)),
          ' · 未完成分片 ',
          markup(fmt(s.partial_uploads || 0)),
          ' · ',
          markup(s.record_count || 0),
          ' 条记录 · ',
          markup(s.media_count || 0),
          ' 个媒体文件',
        ]),
      ]),
    ]),
    h('p', { class: 'hint' }, [
      '每天自动备份，保留最近七份成功备份。完整备份包含双方数据与渠道密钥，仅供服务器管理员妥善保管。恢复操作通过服务器命令进行，并恢复到新的空目录。',
    ]),
    h('section', { class: 'card' }, [
      markup(
        (state.backups || []).length
          ? state.backups
              .map(
                (b) =>
                  `<div class="delivery"><div class="backup-name"><p>${esc(b.name)}${b.encrypted ? ' <span class="status-pill sent">🔒 已加密</span>' : ''}</p><small class="meta">${dateLabel(b.created)} · ${(b.size / 1024 / 1024).toFixed(2)} MB</small></div><a class="button secondary small" href="/api/backups/${encodeURIComponent(b.name)}" download>${icon('download')} 下载</a></div>`,
              )
              .join('')
          : empty('备份还未生成', '可以现在创建第一份完整备份。'),
      ),
    ]),
  ]
}
