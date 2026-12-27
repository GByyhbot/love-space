import { h } from 'vue'
import { markup, title } from './ui'
export default function homePage(props) {
  const {
    state,
    daysBetween,
    today,
    nextAnniversary,
    recordsOf,
    esc,
    avatar,
    icon,
    button,
    coverImg,
    peerQuickBarHtml,
    dailyQuoteBlock,
    recordCard,
    empty,
    songsCard,
  } = props.models.homePage()

  const { space, user, users } = state.me,
    partner = users.find((u) => u.id !== user.id),
    days = space.since ? Math.max(0, daysBetween(space.since, today()) + 1) : null,
    anniversary = nextAnniversary(),
    posts = recordsOf('post').slice(0, 3),
    wishes = recordsOf('wish')
  /* 今天的心情：每一行都是一颗按钮——自己的没记就去记，已记就点开改（改的仍是心情手记里那条），
    对方的点进去看心情手记。moodRows 同时用在手机上那两格和桌面右栏的心情卡。 */
  const moodRows = users
    .map((u) => {
      const m = recordsOf('mood').find((r) => r.author === u.id && r.body.date === today())
      const mine = u.id === state.me.user.id
      const act = m
        ? mine
          ? `data-action="edit-record" data-id="${m.id}"`
          : 'data-action="mood-history"'
        : mine
          ? 'data-action="mood-quick"'
          : 'data-action="mood-history"'
      const bubble = m
        ? `${esc(m.body.emoji) + ' ' + esc(m.body.content || '已记录')}`
        : mine
          ? '＋ 记一笔'
          : '等一个好心情'
      const label = `${esc(u.name)}${m ? '：' + esc(m.body.emoji || '') + ' ' + esc(m.body.content || '已记录') : mine ? '，今天还没记，点这里记一笔' : '，还没记'}`
      return `<button type="button" class="mood-row${m ? '' : ' no-mood'}" ${act} aria-label="${label}">${avatar(u.id)}<span>${esc(u.name)}</span><span class="mood-bubble${m ? '' : ' empty'}">${bubble}</span></button>`
    })
    .join('')
  const moodCell = `<div class="today-cell"><span class="tiny">${icon('sun')} 今天的心情</span><div class="mood-inline">${moodRows}</div></div>`
  /* 最近纪念日：整格可点，进纪念日页；一个都没有时保留原来的「添加纪念日」按钮 */
  const annCell = anniversary
    ? `<button type="button" class="today-cell today-cell-link" data-action="tool-anniversary" aria-label="最近纪念日：${esc(anniversary.body.title)}，${anniversary.days} 天后"><span class="tiny">${icon('calendar')} 最近纪念日<span class="tiny-go">${icon('arrow')}</span></span><div class="countdown-mini"><strong>${anniversary.days}</strong><span>天后 · ${esc(anniversary.body.title)}</span></div><p class="meta">${anniversary.due} · 别忘了给彼此一个拥抱</p></button>`
    : `<div class="today-cell"><span class="tiny">${icon('calendar')} 最近纪念日</span><div class="countdown-mini"><strong>♡</strong><span>留一个日子，给仪式感</span></div>${button('添加纪念日', 'new-anniversary', 'small secondary')}</div>`
  const todayCard = `<section class="today-card" aria-label="今天的陪伴">${moodCell}${annCell}</section>`
  /* 共同打卡：提到首页最显眼的位置。今天谁打卡了一目了然，点一下就打卡，
    不用再翻「在一起」页；两张卡都齐了就安静地收成一行「圆满」。 */
  const habits = recordsOf('habit')
  const habitCard = habits.length
    ? `<section class="habit-card" aria-label="共同打卡">${habits
        .map((r) => {
          const done = new Set((r.checks || []).filter((c) => c.day === today()).map((c) => c.author)),
            mine = done.has(state.me.user.id),
            all = done.size >= 2
          return `<div class="habit-row${all ? ' all-done' : ''}"><div class="habit-info"><b>${esc(r.body.title)}</b><span class="tiny">今天 ${done.size}/2 人${all ? ' · 圆满完成' : ''}</span></div>${all ? '<span class="habit-done" aria-label="已完成">✓</span>' : button(mine ? '今天已打卡' : '打卡', 'check', 'small soft', 'check', `data-id="${r.id}"`)}</div>`
        })
        .join('')}<p class="meta">晚上八点前还没打卡的话，会互相提个醒。</p></section>`
    : ''
  /* 主视觉：照片 + 两个人的名字 + 相恋天数。
    去掉了原来那一对 44px 头像——侧栏、顶栏、每条记录里到处都是头像，
    这里再用两个圆把画面的左上角占掉，既挡住照片又抢戏；名字之间那颗小心形
    已经把「两个人」说清楚了。 */
  const heroNames = partner
    ? `${esc(user.name)}<span class="hero-amp" aria-hidden="true">♥</span>${esc(partner.name)}`
    : '等你，把另一半邀请进来'
  const heroCopy = `<section class="hero">${space.cover ? coverImg(space.cover, space.cover_pos) : '<img class="hero-art hero-coast" src="/static/coast.png" alt="海岸手账插画">'}<div class="hero-mask"></div><button type="button" class="hero-crop" data-action="cover-pick" aria-label="${space.cover ? '更换封面照片' : '设置一张照片当封面'}" title="${space.cover ? '更换背景' : '设置背景'}">${icon('image')}<span>${space.cover ? '更换背景' : '设置背景'}</span></button><div class="hero-copy"><div class="hero-main"><span class="hero-names-text">${heroNames}</span>${partner ? '' : `<button class="link-btn" data-action="invite">发送邀请，让 TA 住进来 →</button>`}<div class="hero-days"><small>我们相恋</small><strong>${days ?? '—'}<em>天</em></strong></div><div class="hero-foot">${days === null ? `<button class="link-btn" data-action="space">设置相恋日期 →</button>` : `<span class="hero-since">${esc(space.since)} 起 · 今天也要好好相爱</span><button class="link-btn" data-action="love-card">存一张天数卡片 →</button>`}</div></div></div></section>`
  const composeCta = `<button class="compose-cta" data-action="compose">${icon('edit')} 记录此刻</button>`
  const homeHeading = title(
    '我们的每一天',
    '一半是生活，一半是你。',
    'compose',
    '记录此刻',
    'edit',
    'home-heading',
  )
  return [
    homeHeading,
    markup(heroCopy),
    markup(todayCard),
    h('div', { id: 'peer-home-slot', innerHTML: peerQuickBarHtml() }),
    markup(habitCard),
    markup(composeCta),
    markup(dailyQuoteBlock()),
    h('div', { class: 'home-grid' }, [
      h('div', { class: 'home-main' }, [
        h('section', {}, [
          h('div', { class: 'section-heading' }, [
            h('h2', {}, [markup(icon('book')), ' 最近的小美好']),
            h('button', { class: 'link-btn', 'data-nav': 'timeline' }, ['所有时光 ', markup(icon('arrow'))]),
          ]),
          markup(
            posts.length
              ? posts.map(recordCard).join('')
              : `<div class="card">${empty('故事，从这一刻开始', '一张照片、一句想说的话，都是值得收藏的小美好。', 'compose')}</div>`,
          ),
        ]),
        h('section', { class: 'on-this-day', id: 'on-this-day' }, [
          h('div', { class: 'loading-heart', style: 'font-size:var(--fs-xl)' }, ['♡']),
          h('p', { class: 'meta meta-center' }, ['正在翻看这一天的回忆…']),
        ]),
        h('section', { class: 'yearbook', id: 'yearbook' }, [
          h('h2', {}, ['📖 今年的我们']),
          h('div', { class: 'yearbook-summary' }, [
            h('p', {}, ['点开看看，这一年我们一起写下了什么。']),
            h('span', { class: 'yearbook-toggle-row' }, [
              markup(button('展开小年报', 'expand-yearbook', 'soft small', 'arrow')),
            ]),
          ]),
        ]),
      ]),
      h('aside', { class: 'home-aside' }, [
        h('div', { class: 'card mood-card' }, [
          h('div', { class: 'section-heading' }, [
            h('h2', {}, ['☀ 今天的心情']),
            h('button', { class: 'link-btn', 'data-action': 'mood-history' }, ['回顾 →']),
          ]),
          markup(moodRows),
          markup(button('分享今天的心情', 'mood', 'soft')),
        ]),
        h('div', { class: 'card anniversary-card' }, [
          markup(
            anniversary
              ? `<button type="button" class="anniversary-link" data-action="tool-anniversary" aria-label="最近纪念日：${esc(anniversary.body.title)}，${anniversary.days} 天后"><span class="tiny">${icon('calendar')} 下一个值得期待的日子<span class="tiny-go">${icon('arrow')}</span></span><h3>${esc(anniversary.body.title)}</h3><div class="countdown">${anniversary.days}<small>天后</small></div><p>${anniversary.due} · 别忘了给彼此一个拥抱</p></button>`
              : `<span class="tiny">${icon('calendar')} 下一个值得期待的日子</span><h3>留一个日子，给仪式感</h3><div class="countdown">♡</div>${button('添加纪念日', 'new-anniversary', 'small secondary')}`,
          ),
        ]),
        h('div', { class: 'card' }, [
          h('div', { class: 'section-heading' }, [
            h('h2', {}, ['✧ 我们的小心愿']),
            h('button', { class: 'link-btn', 'data-action': 'tool-wish' }, ['全部 →']),
          ]),
          markup(
            wishes.length
              ? wishes
                  .slice(0, 3)
                  .map(
                    (r) =>
                      `<button class="wish-line ${r.body.done ? 'done' : ''}" data-action="toggle-wish" data-id="${r.id}"><span class="check-circle"></span>${esc(r.body.title)}</button>`,
                  )
                  .join('')
              : empty(
                  '一起期待下一件小事',
                  '想去的地方，想做的事情，都记在这里。',
                  'new-wish',
                  '许个心愿',
                  true,
                ),
          ),
        ]),
        markup(songsCard()),
      ]),
    ]),
  ]
}
