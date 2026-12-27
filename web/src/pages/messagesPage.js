import { h } from 'vue'
import { markup } from './ui'
export default function messagesPage(props) {
  const { state, chatBgIsPhoto, myChatBg, chatSkinAttrs, recordsOf, esc, icon, chatWallpaper, avatar } =
    props.models.messagesPage()

  const partner = state.me.users.find((u) => u.id !== state.me.user.id)
  const immersive = chatBgIsPhoto(),
    bgOn = !!myChatBg().bg,
    skinAttrs = chatSkinAttrs()
  /* 置顶条只显示最新的一条，点开跳过去；多条时给个总数，不挤占聊天区 */
  const pinned = recordsOf('chat')
    .filter((r) => r.body.pinned && !r.body.recalled)
    .sort((a, b) => b.created - a.created)
  const pinnedBar = pinned.length
    ? `<button type="button" class="chat-pinned" data-action="chat-jump" data-id="${pinned[0].id}"><span class="cp-tag">📌 置顶</span><span class="cp-text">${esc((pinned[0].body.content || '一条附件').slice(0, 42))}</span>${pinned.length > 1 ? `<i>共 ${pinned.length} 条</i>` : ''}</button>`
    : ''
  const searchBar = state.chatSearch
    ? `<div class="chat-search-bar"><span>筛选「${esc(state.chatSearch)}」</span><button type="button" data-action="chat-search-clear">清除</button></div>`
    : ''
  const replyBar = state.chatReply
    ? `<div class="chat-reply-bar"><i class="crb-mark" aria-hidden="true">↩</i><span>引用：${esc(state.chatReply.text || '一条消息')}</span><button type="button" class="icon-btn" data-action="chat-reply-cancel" aria-label="取消引用">${icon('close')}</button></div>`
    : ''
  /* ── 输入栏：中间胶囊输入框，右侧语音 / 表情 / 更多 ──────────
    有文字时语音按钮让位给发送按钮（form.has-text 控制）。 */
  const composeBar = `<form id="chat-form" class="chat-compose">
  <div class="compose-field"><textarea id="chat-text" name="content" placeholder="发消息" rows="1" maxlength="20000" aria-label="聊天内容" autocomplete="off" enterkeyhint="send"></textarea></div>
  <button type="button" class="compose-ib compose-mic" data-action="chat-voice" aria-label="发语音" title="发语音">${icon('mic')}</button>
  <button type="button" class="compose-ib compose-emoji" data-action="sticker-panel" aria-label="表情" title="表情">${icon('smile')}</button>
  <button type="button" class="compose-ib compose-plus" data-action="chat-fn" aria-label="更多" title="更多" aria-expanded="false">${icon('plus')}${icon('close')}</button>
  <button class="compose-send" type="submit" aria-label="发送消息" title="发送">${icon('send')}</button>
 </form>`
  /* 面板只有网格：上方输入栏已经有一模一样的语音/表情/关闭，再加一行头就是重复。
     点 ⊕ 再点一次即可收起，选完任一项也会自动收起。
     16 个格子（4 行 × 4 个）按「发什么 → 分享什么 → 一起记什么 → 更多」四段分组，
     每行语义一致，手指形成肌肉记忆后不用找。标签一律 ≤4 字且不换行（见 style.css
     的 .fn-tile b），换行会让某一排比别的排高、四行总高跟着抖。
     ⚠️ 加格子必须同步改 chat.js 的 fnHeight()：面板高度是按 .fn-grid 的实测高度算的，
     内容一多，高度自动跟着长，不用手写数字 —— 但也别再加到 5 行，会高过键盘。 */
  const fnPanel = `<div id="chat-fn" class="fn-panel" hidden>
  <div class="fn-grid">
   <button type="button" class="fn-tile" data-action="chat-pick" data-id="media"><span class="fn-ico">${icon('image')}</span><b>相册</b></button>
   <button type="button" class="fn-tile" data-action="chat-pick" data-id="camera"><span class="fn-ico">${icon('camera')}</span><b>拍摄</b></button>
   <button type="button" class="fn-tile" data-action="chat-voice"><span class="fn-ico">${icon('mic')}</span><b>语音</b></button>
   <button type="button" class="fn-tile" data-action="sticker-panel"><span class="fn-ico">${icon('smile')}</span><b>表情</b></button>
   <button type="button" class="fn-tile" data-action="chat-locate"><span class="fn-ico">${icon('location')}</span><b>位置</b></button>
   <button type="button" class="fn-tile" data-action="chat-song"><span class="fn-ico">${icon('music')}</span><b>音乐</b></button>
   <button type="button" class="fn-tile" data-action="chat-search"><span class="fn-ico">${icon('search')}</span><b>搜消息</b></button>
   <button type="button" class="fn-tile" data-action="chat-bg"><span class="fn-ico">${icon('photo')}</span><b>聊天背景</b></button>
   <button type="button" class="fn-tile" data-action="tool-calendar"><span class="fn-ico">${icon('calendar')}</span><b>共同年历</b></button>
   <button type="button" class="fn-tile" data-action="tool-quest"><span class="fn-ico">${icon('check')}</span><b>恋爱清单</b></button>
   <button type="button" class="fn-tile" data-action="tool-wish"><span class="fn-ico">${icon('star')}</span><b>共同愿望</b></button>
   <button type="button" class="fn-tile" data-action="tool-ledger"><span class="fn-ico">${icon('book')}</span><b>共同账本</b></button>
   <button type="button" class="fn-tile" data-action="tool-period"><span class="fn-ico">${icon('heart')}</span><b>生理期</b></button>
   <button type="button" class="fn-tile" data-action="peer-go" data-id="today"><span class="fn-ico">${icon('location')}</span><b>报备中心</b></button>
   <button type="button" class="fn-tile" data-action="tool-trips"><span class="fn-ico">${icon('calendar')}</span><b>双人旅记</b></button>
   <button type="button" class="fn-tile" data-nav="watch"><span class="fn-ico">${icon('film')}</span><b>一起看</b></button>
  </div>
 </div>`
  return [
    h(
      'section',
      { class: ['chat-panel', { 'has-wallpaper': bgOn, immersive }, skinAttrs.cls], style: skinAttrs.style },
      [
        markup(chatWallpaper()),
        h('header', { class: 'chat-header' }, [
          h('button', { class: 'icon-btn', 'data-action': 'chat-back', 'aria-label': '返回' }, [
            markup(icon('back')),
          ]),
          markup(partner ? avatar(partner.id) : '<span class="avatar">♡</span>'),
          h('div', {}, [
            h('h3', {}, [markup(partner ? esc(partner.name) : '等待另一半加入')]),
            h('small', { id: 'chat-peer-sub' }, ['仅彼此可见']),
          ]),
          h(
            'button',
            {
              class: 'icon-btn',
              'data-action': 'chat-search',
              'aria-label': '搜索消息',
              title: '搜索消息',
              style: 'margin-left:auto',
            },
            [markup(icon('search'))],
          ),
          h(
            'button',
            { class: 'icon-btn', 'data-action': 'chat-bg', 'aria-label': '聊天背景', title: '聊天背景' },
            [markup(icon('photo'))],
          ),
          h('button', { class: 'icon-btn', 'data-nav': 'imports', 'aria-label': '聊天记录' }, [
            markup(icon('book')),
          ]),
        ]),
        h('div', { class: 'chat-body' }, [
          markup(pinnedBar),
          markup(searchBar),
          h('div', { id: 'chat-log', class: 'chat-log', 'aria-live': 'polite' }),
        ]),
        h('div', { id: 'sticker-dock', class: 'sticker-dock', hidden: '' }),
        markup(replyBar),
        markup(composeBar),
        markup(fnPanel),
        h('input', { id: 'chat-file', type: 'file', accept: 'image/*,video/*', multiple: '', hidden: '' }),
        h('input', { id: 'chat-shot', type: 'file', accept: 'image/*', capture: 'environment', hidden: '' }),
      ],
    ),
  ]
}
