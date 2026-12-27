import { h } from 'vue'
import { markup } from './ui'
export default function watchRoomMarkup(props) {
  const { W, currentStreamUrl, recordsOf, esc, fmtClock, person } = props.models.watchRoomMarkup()

  const r = W.room || {}
  const src = currentStreamUrl(r)
  const chats = recordsOf('chat').slice(-30)
  return [
    h('div', { class: 'subpage-bar' }, [
      h('div', {}, [
        h('h1', {}, ['一起看']),
        h('p', { class: 'meta' }, [
          markup(r.title ? '正在播放：' + esc(r.title) : '选一段视频，和 TA 同步看吧'),
        ]),
      ]),
      h('div', { class: 'inline-actions', style: 'margin:0' }, [
        h('button', { type: 'button', class: 'chip-btn', 'data-action': 'watch-invite' }, ['邀请 TA']),
        h('button', { type: 'button', class: 'chip-btn', 'data-action': 'watch-nav', 'data-id': 'browse' }, [
          '选片源',
        ]),
        h('button', { type: 'button', class: 'chip-btn', 'data-action': 'watch-nav', 'data-id': 'plugins' }, [
          '来源管理',
        ]),
      ]),
    ]),
    h('section', { class: 'card watch-stage-card' }, [
      h('div', { class: 'watch-stage' }, [
        src
          ? h('video', {
              id: 'watch-video',
              key: src,
              src,
              controls: true,
              playsinline: true,
              preload: 'metadata',
            })
          : markup(
              '<div class="watch-empty"><p>还没有选择影片</p><button type="button" class="button primary small" data-action="watch-nav" data-id="browse">去选片源</button></div>',
            ),
      ]),
      h('div', { class: 'watch-controls' }, [
        h('span', { class: 'meta' }, [
          '进度 ',
          markup(fmtClock(r.position)),
          markup(r.duration ? ' / ' + fmtClock(r.duration) : ''),
          ' · ',
          markup(r.playing ? '播放中' : '已暂停'),
        ]),
        h('div', { class: 'inline-actions', style: 'margin:0' }, [
          h('button', { type: 'button', class: 'button soft small', 'data-action': 'watch-sync-pull' }, [
            '对齐进度',
          ]),
          h('button', { type: 'button', class: 'button primary small', 'data-action': 'watch-sync-push' }, [
            '推送我的进度',
          ]),
        ]),
      ]),
    ]),
    h('section', { class: 'card' }, [
      h('div', { class: 'section-heading' }, [h('h2', {}, ['边看边聊'])]),
      h('div', { class: 'watch-chat-log' }, [
        markup(
          chats
            .map(
              (c) =>
                `<div class="watch-chat-line"><strong>${esc(person(c.author).name)}：</strong><span>${esc(c.body.content || (c.body.media?.length ? '[附件]' : ''))}</span></div>`,
            )
            .join('') || '<p class="meta">暂无对话</p>',
        ),
      ]),
      h('form', { id: 'watch-chat-form', class: 'quest-input-row', style: 'margin-top:10px' }, [
        h('input', { id: 'watch-chat-input', placeholder: '边看边说…', maxlength: '500', required: '' }),
        h('button', { type: 'submit', class: 'button primary small' }, ['发送']),
      ]),
    ]),
  ]
}
