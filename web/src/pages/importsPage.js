import { markup, title } from './ui'
export default function importsPage(props) {
  const { state, platformLabel, esc, dateShort, person, empty } = props.models.importsPage()

  const list = state.imports || []
  return [
    title(
      '收藏我们的聊天记录',
      '把微信、QQ、抖音里的回忆，也安放在这里。',
      'import-chat',
      '导入聊天记录',
      'download',
    ),
    markup(
      list.length
        ? list
            .map(
              (i) =>
                `<button class="card import-card" data-action="open-import" data-id="${i.id}"><div class="import-head"><span class="import-platform">${platformLabel[i.platform] || '聊天'}</span><strong>${esc(i.title)}</strong></div><p class="meta">${i.message_count} 条记录${i.start_at ? ` · ${dateShort(i.start_at)}${i.end_at ? ' ~ ' + dateShort(i.end_at) : ''}` : ''}</p>${i.last ? `<p class="import-last">${esc(i.last.slice(0, 60))}</p>` : ''}<small class="meta">两人共享 · 由 ${esc(person(i.author).name)} 导入</small></button>`,
            )
            .join('')
        : empty(
            '这里还空着',
            '支持微信、QQ、抖音导出的 txt / csv / json / zip 文件，导入后两人都能看到。',
            'import-chat',
            '导入第一份聊天记录',
          ),
    ),
  ]
}
