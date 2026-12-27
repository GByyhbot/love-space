/* 恋爱空间 · 报备中心（App 3.9.2 对齐）
 * 严格遵循 app/peer_routes.py、app/report_routes.py 真实契约。
 * 浏览器不具备后台持续定位、UsageStats 应用采集与已装应用枚举能力：
 * 仅展示服务端已同步的真实数据，提供显式手动单次位置签到，不伪造任何采集数据。
 */
(function () {
  'use strict';

  const FALLBACK_PRESETS = [
    { scene: 'leave', label: '出门啦', emoji: '🚪', summary: '我出门啦', push: true },
    { scene: 'home', label: '到家了', emoji: '🏠', summary: '我平安到家啦', push: true },
    { scene: 'meal', label: '吃饭中', emoji: '🍱', summary: '正在好好吃饭', push: true },
    { scene: 'busy', label: '忙碌中', emoji: '💻', summary: '这会儿有点忙，晚点找你', push: false },
    { scene: 'sleep', label: '准备睡了', emoji: '🌙', summary: '准备休息啦，晚安', push: true },
    { scene: 'miss', label: '想你了', emoji: '💌', summary: '好想你呀', push: true },
  ];
  const POKE_QUICK = [
    ['poke', '👋 戳一下', '戳了你一下'],
    ['hug', '🫂 抱抱', '给了你一个大大的抱抱'],
    ['care', '💧 记得喝水', '提醒你记得喝水休息一下'],
    ['care', '🧥 多穿一点', '提醒你注意保暖，多穿一点'],
    ['care', '🍱 按时吃饭', '提醒你别忘了按时吃饭'],
    ['care', '🌙 早点休息', '提醒你早点休息别熬夜'],
  ];

  const P = {
    side: 'peer',         // 'peer' | 'mine'
    date: '',             // YYYY-MM-DD
    phoneSub: 'stream',   // 'stream' | 'top5' | 'net'
    selectedHour: -1,
    fullscreen: false,
    replayIdx: 0,
    replayTimer: null,
    status: null,
    events: null,
    stateDaily: null,
    track: null,
    usage: null,
    settings: null,
    places: null,
    audit: null,
    presets: null,
    loading: false,
    error: '',
    map: null,
    mapLayer: null,
    marker: null,
    homeSummary: null,
  };

  const fmtSec = (sec) => {
    const s = Math.max(0, Math.round(Number(sec || 0)));
    if (s < 60) return `${s} 秒`;
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    return h ? `${h} 小时 ${m} 分` : `${m} 分钟`;
  };
  const fmtTime = (ts) => {
    if (!ts) return '—';
    const d = new Date(Number(ts) * 1000);
    if (!isFinite(d.getTime())) return '—';
    const tz = state.me?.space?.timezone || 'Asia/Shanghai';
    return d.toLocaleTimeString('zh-CN', { timeZone: tz, hour: '2-digit', minute: '2-digit', hour12: false });
  };
  const fmtDay = (offset = 0) => {
    const base = today();
    if (!offset) return base;
    const d = new Date(base + 'T00:00:00Z');
    d.setUTCDate(d.getUTCDate() + offset);
    return d.toISOString().slice(0, 10);
  };
  const fmtDist = (m) => {
    const v = Number(m || 0);
    if (!isFinite(v) || v <= 0) return '0 米';
    return v >= 1000 ? `${(v / 1000).toFixed(2)} 公里` : `${Math.round(v)} 米`;
  };
  const peerDay = () => P.date || today();
  const isStale = (ts) => !!ts && (Date.now() / 1000 - Number(ts)) > 6 * 3600;
  const haltText = (h) => {
    if (!h || !h.halted) return '';
    if (h.reason === 'off') return '已关闭报备共享';
    if (h.reason === 'paused') return h.until ? `报备已暂停至 ${dateLabel(h.until)}` : '报备已暂停';
    return '报备暂不可用';
  };
  const levelLabel = {
    location_level: { exact: '精确位置', street: '仅街区（约500m网格）', off: '关闭位置' },
    usage_level: { full: '完整使用记录', screen_only: '仅亮屏与解锁', off: '关闭使用记录' },
    app_level: { stream: '软件时间流', top5: '仅排行 Top5', off: '关闭软件记录' },
    network_level: { ssid: '显示 Wi-Fi 名称', type_only: '仅网络类型', off: '隐藏网络' },
  };
  const eventTypeLabel = {
    manual_report: '主动报备',
    sos: '紧急求助',
    arrive_place: '到达地点',
    leave_place: '离开地点',
    location_off: '关闭定位',
    battery_low: '低电量提醒',
    'policy.change': '共享设置变更',
    'state.battery': '电量变化',
    'state.net': '网络切换',
    'state.unlock': '解锁手机',
    'state.screen': '亮屏状态',
    'usage.session': '应用使用',
    'usage.now': '当前使用',
  };

  function presetsList() {
    return (P.presets && P.presets.length ? P.presets : FALLBACK_PRESETS).slice(0, 12);
  }

  /* ── 首页快捷报备条 ─────────────────────────────────────────── */
  function peerQuickBarHtml() {
    const items = presetsList();
    const latest = P.homeSummary?.latestPeerEvent;
    const peerName = state.me?.users?.find((u) => u.id !== state.me.user.id)?.name || 'TA';
    const latestHtml = latest
      ? `<button type="button" class="peer-latest-line" data-action="peer-go" data-id="today">
          <span>${esc(latest.emoji || '💬')} <strong>${esc(peerName)}</strong>：${esc(latest.summary || '')}${latest.note ? ' · ' + esc(latest.note) : ''}</span>
          <small>${fmtTime(latest.ts)}${(latest.ack?.emoji || latest.ack_emoji) ? ' · 已回应 ' + esc(latest.ack?.emoji || latest.ack_emoji) : ''}</small>
        </button>`
      : `<button type="button" class="peer-latest-line" data-action="peer-go" data-id="today">
          <span>进入报备中心，查看 ${esc(peerName)} 的今日状态与回应</span>
          <small>打开 →</small>
        </button>`;
    return `<section class="card peer-home-bar" aria-label="快捷报备">
      <div class="section-heading">
        <h2>${icon('location')} 快捷报备</h2>
        <button type="button" class="link-btn" data-action="peer-go" data-id="today">报备中心 ${icon('arrow')}</button>
      </div>
      <div class="peer-capsule-row">
        ${items.map((p, i) => `<button type="button" class="chip-btn peer-capsule" data-action="peer-quick-send" data-idx="${i}" title="点击直接发送">${esc(p.emoji || '💬')} ${esc(p.label)}</button>`).join('')}
        <button type="button" class="chip-btn peer-capsule-note" data-action="peer-compose">${icon('edit')} 带备注</button>
      </div>
      ${latestHtml}
    </section>`;
  }

  async function loadPeerHome() {
    if (!state.me) return;
    try {
      const [pr, ev] = await Promise.all([
        api('/peer/report-presets').catch(() => ({ presets: FALLBACK_PRESETS })),
        api('/peer/events?date=' + encodeURIComponent(today())).catch(() => null),
      ]);
      P.presets = pr?.presets?.length ? pr.presets : FALLBACK_PRESETS;
      const peerManual = (ev?.peer?.events || []).find((x) => x.type === 'manual_report');
      P.homeSummary = { latestPeerEvent: peerManual || null };
      const box = $('#peer-home-slot');
      if (box) box.innerHTML = peerQuickBarHtml();
    } catch {}
  }

  async function sendManualReport(payload) {
    try {
      const res = await post('/peer/report', {
        scene: payload.scene || 'custom',
        summary: String(payload.summary || '').trim().slice(0, 120),
        note: String(payload.note || '').trim().slice(0, 500),
        place_name: String(payload.place_name || '').trim().slice(0, 80),
        push: payload.push !== false,
        client_id: payload.client_id || uuid(),
      });
      toast(res.created === false ? '已同步该条报备' : '已向对方发送报备');
      if (state.page === 'home') loadPeerHome();
      if (state.page === 'together' && state.tab === 'peer-report') await loadPeerTabData(true);
      return res;
    } catch (e) {
      toast(e.message || '报备发送失败');
      throw e;
    }
  }

  function openReportCompose(preset) {
    const p = preset || { scene: 'custom', label: '自定义报备', emoji: '💬', summary: '', push: true };
    simpleForm(
      `${p.emoji || '💬'} 发送报备`,
      `<label>报备内容<input name="summary" maxlength="120" value="${esc(p.summary || '')}" placeholder="例如：到车站啦，准备上车" required></label>
       <label>补充备注（可选，≤500 字）<textarea name="note" maxlength="500" placeholder="顺便带杯奶茶吗？"></textarea></label>
       <label>当前地点（可选，≤80 字）<input name="place_name" maxlength="80" placeholder="例如：地铁站 / 公司楼下"></label>
       <label class="switch-row">推送提醒给对方<input type="checkbox" name="push" ${p.push !== false ? 'checked' : ''}></label>`,
      async (data) => {
        await sendManualReport({
          scene: p.scene || 'custom',
          summary: data.summary,
          note: data.note,
          place_name: data.place_name,
          push: !!data.push,
        });
      },
      '发送报备'
    );
  }

  function openPokeSheet() {
    openModal(
      '互动与关怀',
      `<div class="peer-poke-grid">
        ${POKE_QUICK.map(([scene, label, summary], idx) => `<button type="button" class="chip-btn peer-poke-btn" data-action="peer-poke-quick" data-idx="${idx}">${esc(label)}</button>`).join('')}
      </div>
      <form id="peer-custom-care" class="modal-form" style="margin-top:14px">
        <label>自定义关心（≤40 字）<input name="summary" maxlength="40" placeholder="写一句想提醒 TA 的话…" required></label>
        <p class="small-note">互动类每小时最多 6 次（由服务端限流校验）。</p>
        <div class="form-actions">
          <button type="button" class="button danger" data-action="peer-sos-confirm">紧急求助 SOS</button>
          <button type="submit" class="button primary">发送关心</button>
        </div>
      </form>`,
      { sheet: true }
    );
    const form = $('#peer-custom-care');
    if (form) {
      form.onsubmit = async (e) => {
        e.preventDefault();
        const text = (new FormData(form).get('summary') || '').toString().trim();
        if (!text) return;
        try {
          await sendManualReport({ scene: 'care', summary: text, push: true });
          closeModal();
        } catch {}
      };
    }
  }

  function confirmSos() {
    confirmAction(
      '发起紧急求助 SOS？',
      '会向对方发送强提醒并写入报备动态流，请确认确实需要紧急通知对方。',
      async () => {
        await post('/peer/sos', {});
        toast('紧急求助已发出');
        await loadPeerTabData(true);
      }
    );
  }

  /* ── 数据加载 ────────────────────────────────────────────── */
  function currentPeerTab() {
    const p = String(state.routeParam || 'today').toLowerCase();
    if (['today', 'track', 'phone', 'settings', 'preview', 'sensitive'].includes(p)) return p;
    return 'today';
  }

  async function loadPeerTabData(forceRender = false) {
    if (!state.me || P.loading) return;
    const tab = currentPeerTab();
    const day = peerDay();
    P.loading = true;
    P.error = '';
    try {
      if (tab === 'today') {
        const [st, ev, sd, tr] = await Promise.all([
          api('/peer/status'),
          api('/peer/events?date=' + encodeURIComponent(day)),
          api('/peer/state-daily?date=' + encodeURIComponent(day)),
          api('/peer/track?date=' + encodeURIComponent(day)).catch(() => null),
        ]);
        P.status = st; P.events = ev; P.stateDaily = sd; P.track = tr;
      } else if (tab === 'track') {
        const [tr, st] = await Promise.all([
          api('/peer/track?date=' + encodeURIComponent(day)),
          api('/peer/status'),
        ]);
        P.track = tr; P.status = st;
      } else if (tab === 'phone') {
        P.usage = await api('/peer/usage-daily?date=' + encodeURIComponent(day));
      } else if (tab === 'settings' || tab === 'sensitive') {
        const [cfg, places, audit, pr] = await Promise.all([
          api('/peer/settings'),
          api('/peer/places'),
          api('/peer/policy-audit?limit=100'),
          api('/peer/report-presets'),
        ]);
        P.settings = cfg; P.places = places; P.audit = audit; P.presets = pr?.presets || FALLBACK_PRESETS;
      } else if (tab === 'preview') {
        const [cfg, usage, tr] = await Promise.all([
          api('/peer/settings'),
          api('/peer/usage-daily?date=' + encodeURIComponent(day)),
          api('/peer/track?date=' + encodeURIComponent(day)),
        ]);
        P.settings = cfg; P.usage = usage; P.track = tr;
      }
    } catch (e) {
      P.error = e.message || '报备数据拉取失败';
    } finally {
      P.loading = false;
      if (forceRender && state.page === 'together' && state.tab === 'peer-report') {
        renderPage();
        if (currentPeerTab() === 'track') initTrackMap();
      }
    }
  }

  /* ── 公共视图部件 ─────────────────────────────────────────── */
  function sideToggle() {
    const peerName = state.me?.users?.find((u) => u.id !== state.me.user.id)?.name || 'TA';
    return `<div class="seg-toggle" role="tablist" aria-label="视角切换">
      <button type="button" class="${P.side === 'peer' ? 'active' : ''}" data-action="peer-side" data-id="peer">${esc(peerName)}</button>
      <button type="button" class="${P.side === 'mine' ? 'active' : ''}" data-action="peer-side" data-id="mine">我</button>
    </div>`;
  }

  function dateBar() {
    const cur = peerDay();
    const days = [];
    for (let i = -6; i <= 0; i++) {
      const d = fmtDay(i);
      days.push({ d, label: i === 0 ? '今天' : i === -1 ? '昨天' : d.slice(5) });
    }
    return `<div class="peer-date-bar">
      <div class="sub-tabs" style="margin:0;flex:1">
        ${days.map((x) => `<button type="button" class="${cur === x.d ? 'active' : ''}" data-action="peer-date" data-id="${x.d}">${x.label}</button>`).join('')}
      </div>
      <input type="date" id="peer-date-input" value="${cur}" max="${today()}" aria-label="选择日期" style="width:auto;min-height:36px;padding:4px 8px">
    </div>`;
  }

  function peerSubDock(activeTab) {
    const norm = activeTab === 'preview' || activeTab === 'sensitive' ? 'settings' : activeTab;
    const tabs = [
      ['today', 'location', '今日'],
      ['track', 'calendar', '轨迹'],
      ['phone', 'phone', '手机'],
      ['settings', 'gear', '设置'],
    ];
    return `<nav class="peer-bottom-dock" aria-label="报备中心导航">
      ${tabs.map(([id, ico, label]) => `<button type="button" class="${norm === id ? 'active' : ''}" data-action="peer-tab" data-id="${id}">${icon(ico)}<span>${label}</span></button>`).join('')}
    </nav>`;
  }

  /* ── Tab 0: 今日 ─────────────────────────────────────────── */
  function renderToday() {
    const st = P.status;
    const side = P.side;
    const info = st ? st[side] : null;
    const loc = info?.location;
    const closed = side === 'peer' && (info?.closed_off || info?.halted?.halted);
    const halted = info?.halted?.halted;
    const sd = P.stateDaily?.[side];
    const tr = P.track?.[side];
    const events = side === 'peer' ? (P.events?.peer?.events || []) : (P.events?.mine || []);
    const peerClosedEv = side === 'peer' && (P.events?.peer?.closed_off || P.events?.peer?.halted?.halted);

    let statusCard = '';
    if (!st) {
      statusCard = `<section class="card"><p class="meta">正在读取最新状态…</p></section>`;
    } else if (halted) {
      statusCard = `<section class="card peer-state-hero"><h3>${esc(haltText(info.halted))}</h3><p class="meta">对方已主动暂停或停止共享，本页不展示历史定位与使用详情。</p></section>`;
    } else if (closed && !loc) {
      statusCard = `<section class="card peer-state-hero"><h3>对方已关闭定位共享</h3><p class="meta">需要对方在报备设置中开启后才能查看位置状态。</p></section>`;
    } else {
      const bat = loc?.battery != null ? `${Math.round(loc.battery)}%${loc.charging ? ' · 充电中 ⚡' : ''}` : '未上报';
      const net = loc?.net ? (loc.net === 'wifi' ? (loc.wifi ? `Wi-Fi · ${esc(loc.wifi)}` : 'Wi-Fi') : loc.net === 'cell' ? '移动网络' : '离线') : '未上报';
      const stale = isStale(loc?.updated);
      statusCard = `<section class="card peer-state-hero">
        <div class="section-heading">
          <h2>${esc(loc?.place_name || (loc ? '已记录最新位置' : '暂无定位数据'))}</h2>
          ${info?.current_app?.name ? `<span class="status-pill sent">正在使用 ${esc(info.current_app.name)}</span>` : ''}
        </div>
        <div class="kv-grid">
          <div class="kv-card"><small>电量状态</small><strong>${esc(bat)}</strong></div>
          <div class="kv-card"><small>网络状态</small><strong>${net}</strong></div>
          <div class="kv-card"><small>最近活跃</small><strong>${loc?.updated ? fmtTime(loc.updated) : '—'}</strong></div>
          <div class="kv-card"><small>今日距离</small><strong>${tr?.distance_m != null ? fmtDist(tr.distance_m) : '—'}</strong></div>
        </div>
        ${stale ? '<p class="platform-note" style="margin-top:10px;margin-bottom:0">超过 6 小时未收到新位置更新，可能处于无网或 App 后台受限状态。</p>' : ''}
        ${side === 'mine' ? `<div class="inline-actions"><button type="button" class="button soft small" data-action="peer-checkin-gps">${icon('location')} 本次手动位置签到</button></div>` : ''}
      </section>`;
    }

    const usageCard = `<section class="card">
      <div class="section-heading">
        <h2>${icon('phone')} 今日手机使用</h2>
        <button type="button" class="link-btn" data-action="peer-tab" data-id="phone">详情 ${icon('arrow')}</button>
      </div>
      ${sd?.closed_off ? '<p class="meta">已关闭使用记录共享</p>' : `<div class="kv-grid">
        <div class="kv-card"><small>亮屏时长</small><strong>${fmtSec(sd?.screen_sec)}</strong></div>
        <div class="kv-card"><small>解锁次数</small><strong>${Number(sd?.unlocks || 0)} 次</strong></div>
      </div>`}
    </section>`;

    const evHtml = peerClosedEv
      ? '<p class="meta">对方已关闭报备动态共享。</p>'
      : events.length
        ? events.map((ev) => {
            const isManual = ev.type === 'manual_report';
            const canAck = side === 'peer' && isManual;
            return `<article class="peer-event-item${ev.type === 'sos' ? ' is-sos' : ''}">
              <div class="peer-event-head">
                <strong>${esc(eventTypeLabel[ev.type] || ev.type)}</strong>
                <small class="meta">${fmtTime(ev.ts)}</small>
              </div>
              <p>${esc(ev.summary || '')}${ev.note ? '<br><span class="meta">' + esc(ev.note) + '</span>' : ''}${ev.place_name ? ' <span class="status-pill">' + esc(ev.place_name) + '</span>' : ''}</p>
              ${(ev.ack?.emoji || ev.ack_emoji) ? `<p class="meta">回应：${esc(ev.ack?.emoji || ev.ack_emoji)}</p>` : ''}
              ${canAck ? `<div class="inline-actions">${['❤️', '🫂', '👍'].map((em) => `<button type="button" class="chip-btn" data-action="peer-ack" data-id="${esc(ev.id)}" data-emoji="${em}">${em}</button>`).join('')}</div>` : ''}
            </article>`;
          }).join('')
        : '<p class="meta">这一天还没有报备动态。</p>';

    return `<div class="platform-note">${icon('info')}<span>网页端不具备后台持续定位与 UsageStats 使用时长采集能力，这里展示 App 同步的真实数据；如需上报当前位置，可点击「本次手动位置签到」显式授权一次定位。</span></div>
      ${statusCard}
      ${usageCard}
      <section class="card">
        <div class="section-heading">
          <h2>${icon('bell')} 动态时间流（${events.length}）</h2>
          <button type="button" class="button soft small" data-action="peer-poke-open">互动 / 报备</button>
        </div>
        ${evHtml}
      </section>`;
  }

  /* ── Tab 1: 轨迹 ─────────────────────────────────────────── */
  function renderTrack() {
    const tr = P.track?.[P.side];
    if (!tr) return `<section class="card"><p class="meta">正在读取轨迹…</p></section>`;
    if (tr.halted?.halted) return `<section class="card"><h3>${esc(haltText(tr.halted))}</h3><p class="meta">当前无法查看轨迹数据。</p></section>`;
    if (tr.closed_off) return `<section class="card"><h3>已关闭轨迹共享</h3><p class="meta">在报备设置中开启精确定位或仅街区后显示。</p></section>`;
    const isStreet = tr.level === 'street';
    const stays = (tr.stays || []).slice().reverse();
    const pts = tr.points || [];
    return `${isStreet ? '<p class="platform-note">当前为「仅街区」档位：服务端已网格化约 500 米范围，不返回精细轨迹折线。</p>' : ''}
      <section class="card peer-track-card${P.fullscreen ? ' is-full' : ''}">
        <div class="section-heading">
          <h2>${icon('location')} ${peerDay()} 足迹${tr.distance_m != null ? ' · ' + fmtDist(tr.distance_m) : ''}</h2>
          <button type="button" class="chip-btn" data-action="peer-track-fs">${P.fullscreen ? '退出全屏' : '全屏'}</button>
        </div>
        <div id="peer-track-map" class="peer-track-map"></div>
        ${!isStreet && pts.length > 1 ? `<div class="peer-replay-bar">
          <button type="button" class="chip-btn" data-action="peer-replay-toggle">${P.replayTimer ? '暂停' : '回放'}</button>
          <input type="range" id="peer-replay-range" min="0" max="${pts.length - 1}" value="${Math.min(P.replayIdx, pts.length - 1)}" aria-label="轨迹回放进度">
          <small id="peer-replay-time" class="meta">${fmtTime(pts[Math.min(P.replayIdx, pts.length - 1)]?.ts)}</small>
        </div>` : ''}
      </section>
      <section class="card">
        <div class="section-heading"><h2>停留点（${stays.length}）</h2></div>
        ${stays.length ? stays.map((s) => `<div class="peer-stay-row">
          <div><strong>${esc(s.place_name || '停留点')}</strong><small class="meta">${fmtTime(s.start_ts || s.enter)} – ${fmtTime(s.end_ts || s.leave)}</small></div>
          <span class="status-pill">${fmtSec(s.dur || (s.end_ts && s.start_ts ? s.end_ts - s.start_ts : 0))}</span>
        </div>`).join('') : '<p class="meta">这一天没有检测到停留点。</p>'}
      </section>`;
  }

  async function initTrackMap() {
    const host = $('#peer-track-map');
    if (!host || !window.PhotoMap?.ensureLeaflet) return;
    const tr = P.track?.[P.side];
    if (!tr || tr.closed_off || tr.halted?.halted) return;
    try {
      await window.PhotoMap.ensureLeaflet();
    } catch (e) {
      host.innerHTML = `<p class="meta" style="padding:16px">${esc(e.message || '地图组件加载失败')}</p>`;
      return;
    }
    if (P.map) { try { P.map.remove(); } catch {} P.map = null; P.marker = null; }
    P.map = L.map(host, { center: [34.5, 108.9], zoom: 4, attributionControl: false });
    L.tileLayer('https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}', { subdomains: '1234', maxZoom: 18 }).addTo(P.map);
    P.mapLayer = L.layerGroup().addTo(P.map);
    const bounds = [];
    const pts = tr.points || [];
    if (tr.level !== 'street' && pts.length > 1) {
      const latlngs = pts.map((p) => [p.lat, p.lng]);
      L.polyline(latlngs, { color: '#e04868', weight: 4, opacity: 0.85 }).addTo(P.mapLayer);
      bounds.push(...latlngs);
      const cur = pts[Math.min(P.replayIdx, pts.length - 1)];
      P.marker = L.circleMarker([cur.lat, cur.lng], { radius: 8, color: '#fff', weight: 2, fillColor: '#e04868', fillOpacity: 1 }).addTo(P.mapLayer);
    }
    (tr.stays || []).forEach((s) => {
      if (typeof s.lat === 'number' && typeof s.lng === 'number') {
        L.circleMarker([s.lat, s.lng], { radius: 7, color: '#fff', weight: 2, fillColor: '#3470e4', fillOpacity: 0.9 })
          .bindPopup(esc(s.place_name || '停留点'))
          .addTo(P.mapLayer);
        bounds.push([s.lat, s.lng]);
      }
    });
    if (bounds.length === 1) P.map.setView(bounds[0], 14);
    else if (bounds.length > 1) P.map.fitBounds(bounds, { padding: [36, 36], maxZoom: 16 });
    const range = $('#peer-replay-range');
    if (range) {
      range.oninput = () => {
        P.replayIdx = Number(range.value || 0);
        const cur = pts[P.replayIdx];
        if (cur && P.marker) P.marker.setLatLng([cur.lat, cur.lng]);
        const tm = $('#peer-replay-time');
        if (tm) tm.textContent = fmtTime(cur?.ts);
      };
    }
  }

  function stopReplay() {
    if (P.replayTimer) { clearInterval(P.replayTimer); P.replayTimer = null; }
  }

  /* ── Tab 2: 手机使用 ─────────────────────────────────────── */
  function renderPhone() {
    const u = P.usage?.[P.side];
    if (!u) return `<section class="card"><p class="meta">正在读取手机使用记录…</p></section>`;
    if (u.halted?.halted) return `<section class="card"><h3>${esc(haltText(u.halted))}</h3></section>`;
    if (u.closed_off) return `<section class="card"><h3>已关闭使用记录共享</h3><p class="meta">对方未开启手机使用时长共享。</p></section>`;

    const hourly = Array.isArray(u.hourly) ? u.hourly : null;
    const topApps = Array.isArray(u.top_apps) ? u.top_apps : null;
    const sessions = Array.isArray(u.sessions) ? u.sessions : null;
    const nets = Array.isArray(u.network_events) ? u.network_events : [];
    const peakH = hourly ? Math.max(1, ...hourly.map((x) => Number(x || 0))) : 1;

    const bars = hourly
      ? `<div class="peer-hourly-chart">${hourly.map((v, h) => `<button type="button" class="peer-hour-col${P.selectedHour === h ? ' active' : ''}" data-action="peer-hour" data-id="${h}" title="${h} 点：${fmtSec(v)}"><i style="height:${Math.max(v ? 6 : 2, Math.round(Number(v || 0) / peakH * 100))}%"></i>${h % 4 === 0 ? `<span>${h}</span>` : '<span></span>'}</button>`).join('')}</div>
         ${P.selectedHour >= 0 ? `<p class="small-note">选中时段 ${P.selectedHour}:00–${P.selectedHour + 1}:00：${fmtSec(hourly[P.selectedHour])}</p>` : ''}`
      : '<p class="meta">当前共享档位为「仅亮屏与解锁」，不展示 24 小时分布。</p>';

    let subHtml = '';
    if (P.phoneSub === 'stream') {
      subHtml = sessions
        ? (sessions.length ? sessions.map((s) => `<div class="peer-usage-row"><div><strong>${esc(s.app || s.name || s.pkg || '应用')}</strong><small class="meta">${fmtTime(s.start || s.ts)}${s.end ? ' – ' + fmtTime(s.end) : ''}</small></div><span>${fmtSec(s.sec)}</span></div>`).join('') : '<p class="meta">暂无软件时间流记录。</p>')
        : '<p class="meta">当前档位未开放软件时间流。</p>';
    } else if (P.phoneSub === 'top5') {
      const peakA = topApps ? Math.max(1, ...topApps.map((x) => Number(x.sec || 0))) : 1;
      subHtml = topApps
        ? (topApps.length ? topApps.slice(0, 5).map((a) => `<div class="stat-row"><span>${esc(a.app || a.name || a.pkg || '应用')}</span><div class="stat-bar"><i style="width:${Math.round(Number(a.sec || 0) / peakA * 100)}%"></i></div><b>${fmtSec(a.sec)}</b></div>`).join('') : '<p class="meta">暂无排行数据。</p>')
        : '<p class="meta">当前档位未开放应用排行。</p>';
    } else {
      subHtml = nets.length
        ? nets.map((n) => `<div class="peer-usage-row"><div><strong>${esc(n.kind === 'wifi' ? (n.ssid || 'Wi-Fi') : n.kind === 'cell' ? '移动网络' : (n.kind || '网络'))}</strong><small class="meta">${fmtTime(n.ts)}</small></div></div>`).join('')
        : '<p class="meta">暂无网络切换记录。</p>';
    }

    return `<section class="card">
        <div class="section-heading">
          <h2>${icon('phone')} 使用概览</h2>
          ${u.current_app?.name ? `<span class="status-pill sent">正在使用 ${esc(u.current_app.name)}</span>` : ''}
        </div>
        <div class="kv-grid">
          <div class="kv-card"><small>亮屏时长</small><strong>${fmtSec(u.screen_sec)}</strong></div>
          <div class="kv-card"><small>解锁次数</small><strong>${Number(u.unlocks || 0)} 次</strong></div>
          <div class="kv-card"><small>最长单次</small><strong>${fmtSec(u.longest_session_sec)}</strong></div>
          <div class="kv-card"><small>昨日对比</small><strong>${fmtSec(u.yesterday_screen_sec)}</strong></div>
        </div>
      </section>
      <section class="card">
        <div class="section-heading"><h2>24 小时分布</h2></div>
        ${bars}
      </section>
      <section class="card">
        <div class="sub-tabs">
          <button type="button" class="${P.phoneSub === 'stream' ? 'active' : ''}" data-action="peer-phone-sub" data-id="stream">软件时间流</button>
          <button type="button" class="${P.phoneSub === 'top5' ? 'active' : ''}" data-action="peer-phone-sub" data-id="top5">使用排行 Top5</button>
          <button type="button" class="${P.phoneSub === 'net' ? 'active' : ''}" data-action="peer-phone-sub" data-id="net">网络切换</button>
        </div>
        ${subHtml}
      </section>`;
  }

  /* ── Tab 3: 设置、对方视角预览、敏感软件清单 ──────────────── */
  function renderSettings() {
    const cfg = P.settings || {};
    const pol = cfg.policy || {};
    const places = P.places || {};
    const audit = P.audit?.items || [];
    const halted = !!pol.global_off;

    const selectRow = (key, label, opts) => `<label>${label}<select name="${key}">
      ${opts.map(([v, l]) => `<option value="${v}" ${(pol[key] || opts[0][0]) === v ? 'selected' : ''}>${l}</option>`).join('')}
    </select></label>`;

    return `<div class="platform-note">${icon('info')}<span>网页端可管理全部服务端共享策略、常用地点、预设与审计日志；Android 后台采集与权限状态请在 App 中查看与授权。</span></div>
      <section class="card">
        <div class="section-heading">
          <h2>共享状态与隐私控制</h2>
          <span class="status-pill ${halted ? 'failed' : 'sent'}">${halted ? '已停止共享' : '正常共享中'}</span>
        </div>
        <div class="inline-actions">
          ${halted
            ? '<button type="button" class="button primary small" data-action="peer-resume-share">恢复共享</button>'
            : '<button type="button" class="button danger small" data-action="peer-stop-share">停止共享</button>'}
          <button type="button" class="button soft small" data-action="peer-tab" data-id="preview">对方视角预览</button>
          <button type="button" class="button soft small" data-action="peer-tab" data-id="sensitive">敏感软件过滤</button>
        </div>
      </section>
      <section class="card">
        <div class="section-heading"><h2>分档策略设置</h2></div>
        <form id="peer-policy-form" class="modal-form">
          ${selectRow('location_level', '位置与轨迹', Object.entries(levelLabel.location_level))}
          ${selectRow('usage_level', '手机使用记录', Object.entries(levelLabel.usage_level))}
          ${selectRow('app_level', '应用详情', Object.entries(levelLabel.app_level))}
          ${selectRow('network_level', '网络与 Wi-Fi', Object.entries(levelLabel.network_level))}
          <label class="switch-row">报备动态开关<input type="checkbox" name="events" ${cfg.events !== false ? 'checked' : ''}></label>
          <label class="switch-row">共享电量信息<input type="checkbox" name="battery" ${pol.battery !== false ? 'checked' : ''}></label>
          <label class="switch-row">低电量提醒对方<input type="checkbox" name="battery_alert" ${pol.battery_alert !== false ? 'checked' : ''}></label>
          <label class="switch-row">折叠短时使用记录（&lt;10秒）<input type="checkbox" name="fold_short" ${pol.fold_short !== false ? 'checked' : ''}></label>
          <div class="form-actions"><button type="submit" class="button primary">保存策略</button></div>
        </form>
      </section>
      <section class="card">
        <div class="section-heading"><h2>常用地点与到家提醒</h2></div>
        <div class="kv-grid" style="margin-bottom:10px">
          <div class="kv-card"><small>家</small><strong>${places.home ? `${places.home.lat.toFixed(4)}, ${places.home.lng.toFixed(4)}` : '未设置'}</strong>
            <div class="inline-actions"><button type="button" class="link-btn" data-action="peer-place-edit" data-id="home">${places.home ? '修改' : '设置'}</button>${places.home ? '<button type="button" class="link-btn" data-action="peer-place-del" data-id="home">清除</button>' : ''}</div>
          </div>
          <div class="kv-card"><small>单位</small><strong>${places.work ? `${places.work.lat.toFixed(4)}, ${places.work.lng.toFixed(4)}` : '未设置'}</strong>
            <div class="inline-actions"><button type="button" class="link-btn" data-action="peer-place-edit" data-id="work">${places.work ? '修改' : '设置'}</button>${places.work ? '<button type="button" class="link-btn" data-action="peer-place-del" data-id="work">清除</button>' : ''}</div>
          </div>
        </div>
        <label class="switch-row">到家提醒（需先设置「家」并开启精确定位与事件共享）<input type="checkbox" id="peer-arrival-toggle" ${places.arrival ? 'checked' : ''}></label>
      </section>
      <section class="card">
        <div class="section-heading"><h2>快捷报备预设</h2><button type="button" class="button soft small" data-action="peer-preset-edit">管理预设</button></div>
        <div class="chip-row">${presetsList().map((p) => `<span class="status-pill">${esc(p.emoji)} ${esc(p.label)}</span>`).join('')}</div>
      </section>
      <section class="card">
        <div class="section-heading"><h2>策略变更审计流水（只读）</h2></div>
        ${audit.length ? audit.slice(0, 30).map((a) => `<div class="peer-audit-row"><div><strong>${esc(a.detail)}</strong><small class="meta">${a.mine ? '我' : 'TA'} · ${dateLabel(a.ts)}</small></div></div>`).join('') : '<p class="meta">暂无策略变更记录。</p>'}
      </section>`;
  }

  function renderPreview() {
    const pol = P.settings?.policy || {};
    const mineU = P.usage?.mine || {};
    const mineT = P.track?.mine || {};
    return `<div class="subpage-bar">
        <button type="button" class="chip-btn" data-action="peer-tab" data-id="settings">← 返回报备设置</button>
      </div>
      <section class="card">
        <h2>对方视角预览</h2>
        <p class="meta" style="margin-top:4px">以下内容严格按你当前的服务端 policy 裁剪计算，就是对方此刻实际能看到的范围。</p>
        <div class="kv-grid" style="margin-top:12px">
          <div class="kv-card"><small>全局状态</small><strong>${pol.global_off ? '已停止共享（全部隐藏）' : '正常共享'}</strong></div>
          <div class="kv-card"><small>定位与轨迹</small><strong>${esc(levelLabel.location_level[pol.location_level || 'exact'] || '—')}</strong></div>
          <div class="kv-card"><small>手机使用</small><strong>${esc(levelLabel.usage_level[pol.usage_level || 'full'] || '—')}</strong></div>
          <div class="kv-card"><small>应用详情</small><strong>${esc(levelLabel.app_level[pol.app_level || 'stream'] || '—')}</strong></div>
        </div>
        <div style="margin-top:14px">
          <p class="meta">今日亮屏：${mineU.closed_off || pol.global_off ? '已隐藏' : fmtSec(mineU.screen_sec)} · 解锁：${mineU.closed_off || pol.global_off ? '已隐藏' : (mineU.unlocks || 0) + ' 次'}</p>
          <p class="meta">轨迹点：${mineT.closed_off || pol.global_off || pol.location_level === 'street' ? '已隐藏 / 仅街区' : (mineT.points?.length || 0) + ' 个'}</p>
          <p class="meta">已过滤敏感软件：${(pol.sensitive_pkgs || []).length} 个</p>
        </div>
      </section>`;
  }

  function renderSensitive() {
    const pkgs = P.settings?.policy?.sensitive_pkgs || [];
    return `<div class="subpage-bar">
        <button type="button" class="chip-btn" data-action="peer-tab" data-id="settings">← 返回报备设置</button>
      </div>
      <div class="platform-note">${icon('info')}<span>浏览器沙箱无法读取手机已安装应用列表。你可以直接查看、增删已有过滤包名（一行一个）；如需勾选全部已装应用，请在 Android App 中操作。</span></div>
      <section class="card">
        <h2>敏感软件过滤清单（${pkgs.length}/200）</h2>
        <form id="peer-sensitive-form" class="modal-form" style="margin-top:10px">
          <label>应用包名（每行一个，命中后对外显示为「其他应用」）
            <textarea name="pkgs" rows="8" placeholder="例如：com.tencent.mm">${esc(pkgs.join('\n'))}</textarea>
          </label>
          <div class="form-actions"><button type="submit" class="button primary">保存过滤清单</button></div>
        </form>
      </section>`;
  }

  /* ── 主入口 ─────────────────────────────────────────────── */
  function peerHubPage() {
    const tab = currentPeerTab();
    if (!P.date) P.date = today();
    let body = '';
    if (P.error) body = `<section class="card"><h3>读取失败</h3><p class="meta">${esc(P.error)}</p><div class="inline-actions"><button type="button" class="button soft small" data-action="peer-reload">重试</button></div></section>`;
    else if (tab === 'today') body = renderToday();
    else if (tab === 'track') body = renderTrack();
    else if (tab === 'phone') body = renderPhone();
    else if (tab === 'preview') body = renderPreview();
    else if (tab === 'sensitive') body = renderSensitive();
    else body = renderSettings();

    const showBar = ['today', 'track', 'phone'].includes(tab);
    return `<div class="peer-hub-page">
      <div class="subpage-bar">
        <div>
          <h1>报备中心</h1>
          <p class="meta">${tab === 'settings' ? '共享策略、常用地点与审计日志' : tab === 'preview' ? '对方视角实时裁剪预览' : tab === 'sensitive' ? '敏感软件过滤' : '实时状态、轨迹足迹与手机使用'}</p>
        </div>
        ${showBar ? sideToggle() : ''}
      </div>
      ${['today', 'track', 'phone'].includes(tab) ? dateBar() : ''}
      ${body}
      ${showBar ? `<button type="button" class="peer-fab" data-action="peer-poke-open" aria-label="互动与报备">${icon('plus')}</button>` : ''}
      ${peerSubDock(tab)}
    </div>`;
  }

  function bindPeerPage() {
    if (state.page !== 'together' || state.tab !== 'peer-report') { stopReplay(); return; }
    const di = $('#peer-date-input');
    if (di) di.onchange = async () => { P.date = di.value || today(); await loadPeerTabData(true); };
    const pf = $('#peer-policy-form');
    if (pf) {
      pf.onsubmit = async (e) => {
        e.preventDefault();
        const fd = new FormData(pf);
        const cur = P.settings?.policy || {};
        try {
          const saved = await put('/peer/settings', {
            events: !!fd.get('events'),
            policy: {
              ...cur,
              location_level: String(fd.get('location_level') || 'exact'),
              usage_level: String(fd.get('usage_level') || 'full'),
              app_level: String(fd.get('app_level') || 'stream'),
              network_level: String(fd.get('network_level') || 'ssid'),
              battery: !!fd.get('battery'),
              battery_alert: !!fd.get('battery_alert'),
              fold_short: !!fd.get('fold_short'),
            },
          });
          P.settings = saved;
          toast('报备策略已保存并记录审计');
          await loadPeerTabData(true);
        } catch (err) { toast(err.message); }
      };
    }
    const at = $('#peer-arrival-toggle');
    if (at) {
      at.onchange = async () => {
        try {
          P.places = await put('/peer/places', { kind: 'arrival', enabled: !!at.checked });
          toast(at.checked ? '已开启到家提醒' : '已关闭到家提醒');
        } catch (err) { at.checked = !at.checked; toast(err.message); }
      };
    }
    const sf = $('#peer-sensitive-form');
    if (sf) {
      sf.onsubmit = async (e) => {
        e.preventDefault();
        const lines = String(new FormData(sf).get('pkgs') || '').split(/\r?\n/).map((s) => s.trim()).filter(Boolean).slice(0, 200);
        try {
          P.settings = await put('/peer/settings', { policy: { ...(P.settings?.policy || {}), sensitive_pkgs: [...new Set(lines)] } });
          toast('敏感软件过滤清单已保存');
          await loadPeerTabData(true);
        } catch (err) { toast(err.message); }
      };
    }
    if (currentPeerTab() === 'track') initTrackMap();
  }

  async function handlePeerAction(action, id, el) {
    if (action === 'peer-go') { return navigate('together', 'peer-report', id || 'today'); }
    if (action === 'peer-tab') {
      stopReplay();
      P.fullscreen = false;
      state.routeParam = id || 'today';
      if (location.hash !== formatHashRoute('together', 'peer-report', state.routeParam)) {
        location.hash = formatHashRoute('together', 'peer-report', state.routeParam);
      }
      await loadPeerTabData(true);
      return true;
    }
    if (action === 'peer-side') { P.side = id === 'mine' ? 'mine' : 'peer'; P.replayIdx = 0; stopReplay(); renderPage(); bindPeerPage(); return true; }
    if (action === 'peer-date') { P.date = id || today(); P.replayIdx = 0; stopReplay(); await loadPeerTabData(true); return true; }
    if (action === 'peer-reload') { await loadPeerTabData(true); return true; }
    if (action === 'peer-hour') { const h = Number(id); P.selectedHour = P.selectedHour === h ? -1 : h; renderPage(); return true; }
    if (action === 'peer-phone-sub') { P.phoneSub = id || 'stream'; renderPage(); return true; }
    if (action === 'peer-quick-send') {
      const p = presetsList()[Number(el?.dataset?.idx || 0)];
      if (p) await sendManualReport({ scene: p.scene, summary: p.summary || p.label, push: p.push !== false });
      return true;
    }
    if (action === 'peer-compose') { openReportCompose(); return true; }
    if (action === 'peer-poke-open') { openPokeSheet(); return true; }
    if (action === 'peer-poke-quick') {
      const row = POKE_QUICK[Number(el?.dataset?.idx || 0)];
      if (row) { await sendManualReport({ scene: row[0], summary: row[2], push: true }); closeModal(); }
      return true;
    }
    if (action === 'peer-sos-confirm') { closeModal(); confirmSos(); return true; }
    if (action === 'peer-ack') {
      const emoji = el?.dataset?.emoji || '❤️';
      try {
        await post('/peer/events/' + encodeURIComponent(id) + '/ack', { emoji });
        toast('已回应 ' + emoji);
        await loadPeerTabData(true);
      } catch (e) { toast(e.message); }
      return true;
    }
    if (action === 'peer-checkin-gps') {
      if (!navigator.geolocation) { toast('当前浏览器不支持定位'); return true; }
      toast('正在获取一次当前位置…');
      navigator.geolocation.getCurrentPosition(async (pos) => {
        try {
          await post('/peer/location', {
            points: [{ id: uuid(), ts: Date.now() / 1000, lat: pos.coords.latitude, lng: pos.coords.longitude, acc: pos.coords.accuracy, trigger: 'manual' }],
            latest: { lat: pos.coords.latitude, lng: pos.coords.longitude, acc: pos.coords.accuracy, ts: Date.now() / 1000 },
          });
          toast('已上传一次手动位置签到');
          await loadPeerTabData(true);
        } catch (e) { toast(e.message); }
      }, (err) => toast('未获得定位授权：' + (err?.message || '请检查浏览器权限')), { enableHighAccuracy: true, timeout: 10000 });
      return true;
    }
    if (action === 'peer-track-fs') { P.fullscreen = !P.fullscreen; renderPage(); bindPeerPage(); return true; }
    if (action === 'peer-replay-toggle') {
      const pts = P.track?.[P.side]?.points || [];
      if (P.replayTimer) { stopReplay(); renderPage(); bindPeerPage(); return true; }
      if (pts.length < 2) return true;
      P.replayTimer = setInterval(() => {
        P.replayIdx = (P.replayIdx + 1) % pts.length;
        const cur = pts[P.replayIdx];
        if (cur && P.marker) P.marker.setLatLng([cur.lat, cur.lng]);
        const range = $('#peer-replay-range'); if (range) range.value = String(P.replayIdx);
        const tm = $('#peer-replay-time'); if (tm) tm.textContent = fmtTime(cur?.ts);
      }, 300);
      renderPage(); bindPeerPage();
      return true;
    }
    if (action === 'peer-stop-share') {
      confirmAction('停止共享？', '停止后对方将无法再看到你的位置、轨迹、手机使用记录和当前应用；可随时恢复。', async () => {
        P.settings = await put('/peer/settings', { policy: { ...(P.settings?.policy || {}), global_off: true } });
        toast('已停止共享');
        await loadPeerTabData(true);
      });
      return true;
    }
    if (action === 'peer-resume-share') {
      P.settings = await put('/peer/settings', { policy: { ...(P.settings?.policy || {}), global_off: false } });
      toast('已恢复共享');
      await loadPeerTabData(true);
      return true;
    }
    if (action === 'peer-place-edit') {
      const kind = id === 'work' ? 'work' : 'home';
      const cur = P.places?.[kind];
      simpleForm(`设置${kind === 'home' ? '家' : '单位'}坐标（GCJ-02）`,
        `<label>纬度<input name="lat" type="number" step="0.000001" value="${cur?.lat ?? ''}" required></label>
         <label>经度<input name="lng" type="number" step="0.000001" value="${cur?.lng ?? ''}" required></label>
         <p class="small-note">也可在 Android App 地图上点选保存。</p>`,
        async (data) => {
          P.places = await put('/peer/places', { kind, point: { lat: Number(data.lat), lng: Number(data.lng) } });
          toast('常用地点已保存');
          await loadPeerTabData(true);
        }
      );
      return true;
    }
    if (action === 'peer-place-del') {
      confirmAction(`清除「${id === 'home' ? '家' : '单位'}」？`, '清除后不再用于停留点命名和到家提醒。', async () => {
        P.places = await put('/peer/places', { kind: id, delete: true });
        await loadPeerTabData(true);
      });
      return true;
    }
    if (action === 'peer-preset-edit') {
      const list = presetsList();
      simpleForm('编辑快捷报备预设（JSON 数组）',
        `<label>每项含 scene / label / emoji / summary / push<textarea name="raw" rows="10">${esc(JSON.stringify(list, null, 2))}</textarea></label>`,
        async (data) => {
          const parsed = JSON.parse(data.raw);
          if (!Array.isArray(parsed)) throw new Error('请输入有效的预设数组');
          const res = await put('/peer/report-presets', { presets: parsed });
          P.presets = res.presets;
          toast('快捷报备预设已更新');
          await loadPeerTabData(true);
        }
      );
      return true;
    }
    return false;
  }

  window.onPeerEvent = () => {
    if (state.page === 'home') loadPeerHome();
    if (state.page === 'together' && state.tab === 'peer-report') loadPeerTabData(true);
  };
  window.peerQuickBarHtml = peerQuickBarHtml;
  window.loadPeerHome = loadPeerHome;
  window.peerHubPage = peerHubPage;
  window.loadPeerTabData = loadPeerTabData;
  window.bindPeerPage = bindPeerPage;
  window.handlePeerAction = handlePeerAction;
})();
