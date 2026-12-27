/* 恋爱空间 · 双人旅记（App 3.9.2 对齐）
 * 严格遵守 app/trips.py 与 app/journey.py 的 Strict Pydantic 模型契约。
 */
(function () {
  'use strict';

  const T = {
    sub: 'stop',   // 'stop' | 'map' | 'cost' | 'pack' | 'memory'
    day: 1,
    map: null,
    layer: null,
    roadSummary: '',
    aiDraft: null,
  };

  const VISIT_KINDS = ['地点', '出发', '景点', '餐饮', '住宿', '车站', '机场', '返程', '其他'];
  const COST_CATS = ['交通', '住宿', '餐饮', '门票', '购物', '其他'];
  const TRAVEL_MODES = ['默认', '步行', '骑行', '自驾', '打车', '公交', '地铁', '高铁', '火车', '飞机', '轮船', '其他'];

  const yuan = (cents) => '¥' + (Number(cents || 0) / 100).toFixed(2);
  const toCents = (y) => Math.max(0, Math.round(Number(String(y || '0').replace(/[^\d.]/g, '')) * 100));
  const tripList = () => recordsOf('trip').slice().sort((a, b) => String(b.body.date || '').localeCompare(String(a.body.date || '')));
  const findTrip = (id) => recordsOf('trip').find((r) => r.id === id) || null;
  const tripEnd = (body) => {
    const d = new Date((body.date || today()) + 'T00:00:00Z');
    d.setUTCDate(d.getUTCDate() + Math.max(0, Number(body.days || 1) - 1));
    return d.toISOString().slice(0, 10);
  };
  const tripCountdown = (body) => {
    const diff = daysBetween(today(), body.date || today());
    if (diff > 0) return `${diff} 天后出发`;
    if (diff === 0) return '今天出发';
    const endDiff = daysBetween(today(), tripEnd(body));
    return endDiff >= 0 ? '旅行中' : '已结束';
  };
  const uidHex = () => uuid().replace(/-/g, '').slice(0, 32);

  /* 只保留服务端 TripPlan 允许的字段，避免 Strict extra='forbid' 报错 */
  function buildTripPayload(body, entriesOverride) {
    const entries = (entriesOverride || body.entries || []).map((e) => {
      const clean = {
        uid: e.uid || uidHex(),
        type: e.type,
        name: String(e.name || '').trim().slice(0, 80),
        day: Math.max(1, Math.min(Number(body.days || 1), Number(e.day || 1))),
        time: e.type === 'stop' ? (e.time || '') : '',
        note: String(e.note || '').slice(0, 1000),
        done: !!e.done,
        photo: e.type === 'stop' ? (e.photo || '') : '',
        lat: e.type === 'stop' && typeof e.lat === 'number' && typeof e.lng === 'number' ? e.lat : null,
        lng: e.type === 'stop' && typeof e.lat === 'number' && typeof e.lng === 'number' ? e.lng : null,
        cents: e.type === 'cost' ? Math.max(1, Math.round(Number(e.cents || 0))) : 0,
      };
      if (e.type === 'stop') {
        if (e.visit) clean.visit = e.visit;
        if (e.leg) clean.leg = e.leg;
        if (e.arrived) clean.arrived = e.arrived;
        if (e.left) clean.left = e.left;
        if (e.diary) clean.diary = e.diary;
        if (typeof e.rank === 'number') clean.rank = e.rank;
      }
      if (e.type === 'pack' && e.task) clean.task = true;
      if (e.type === 'cost') {
        if (e.category) clean.category = e.category;
        if (e.payer) clean.payer = e.payer;
        if (e.refund) clean.refund = Number(e.refund);
        if (typeof e.settled === 'boolean') clean.settled = e.settled;
        if (e.receipt) clean.receipt = e.receipt;
        if (e.target) clean.target = e.target;
        if (e.transit) clean.transit = true;
      }
      return clean;
    });
    const payload = {
      title: String(body.title || '').trim().slice(0, 60),
      date: String(body.date || today()),
      days: Math.max(1, Math.min(366, Number(body.days || 1))),
      budget: Math.max(0, Math.round(Number(body.budget || 0))),
      revision: Number(body.revision || 0),
      entries,
      media: [],
    };
    if (body.journey) payload.journey = body.journey;
    return payload;
  }

  async function saveTrip(rec, newBody) {
    try {
      const payload = buildTripPayload(newBody);
      await put('/records/' + rec.id, { kind: 'trip', body: payload });
      await refresh();
      return true;
    } catch (e) {
      if (String(e.message || '').includes('已修改') || String(e.message || '').includes('更新')) {
        toast('另一端已更新旅记，已自动刷新：' + e.message);
        await refresh();
      } else {
        toast(e.message || '保存旅记失败');
      }
      return false;
    }
  }

  function tripOverviewPage() {
    const list = tripList();
    return `${heading('双人旅记', '把每一段出发、风景与账单都好好收藏。', 'trip-new', '新建旅记', 'plus')}
      <div class="inline-actions" style="margin:-6px 0 14px">
        <button type="button" class="button soft small" data-action="trip-weather-modal">近期天气预报</button>
        <button type="button" class="button soft small" data-action="trip-ai-modal">AI 行程规划</button>
      </div>
      ${list.length ? `<div class="grid-auto">${list.map((r) => {
        const b = r.body;
        const spent = (b.entries || []).filter((e) => e.type === 'cost').reduce((s, e) => s + Number(e.cents || 0) - Number(e.refund || 0), 0);
        const stops = (b.entries || []).filter((e) => e.type === 'stop').length;
        return `<article class="card trip-card">
          <div class="section-heading">
            <h3>${esc(b.title)}</h3>
            <span class="status-pill">${tripCountdown(b)}</span>
          </div>
          <p class="meta">${esc(b.date)} 至 ${tripEnd(b)} · ${b.days} 天 · ${stops} 个站点</p>
          <p class="meta" style="margin-top:4px">花费 ${yuan(spent)}${b.budget ? ` / 预算 ${yuan(b.budget)}` : ''}</p>
          <div class="inline-actions">
            <button type="button" class="button primary small" data-action="trip-open" data-id="${r.id}">打开详情</button>
            <button type="button" class="button secondary small" data-action="trip-edit" data-id="${r.id}">编辑</button>
            <button type="button" class="button soft small" data-action="trip-export" data-id="${r.id}">导出</button>
            <button type="button" class="button danger small" data-action="trip-delete" data-id="${r.id}">删除</button>
          </div>
        </article>`;
      }).join('')}</div>` : empty('还没有双人旅记', '创建下一趟旅行，一起规划每天的路线、行李与花费。', 'trip-new', '新建第一趟旅记')}`;
  }

  function tripDetailPage(id) {
    const rec = findTrip(id);
    if (!rec) return `${empty('没找到这趟旅记', '可能已被删除或尚未同步。')}<div class="inline-actions" style="justify-content:center"><button type="button" class="button primary" data-action="trip-back">返回旅记列表</button></div>`;
    const b = rec.body;
    const days = Math.max(1, Number(b.days || 1));
    if (T.day > days) T.day = 1;
    const entries = b.entries || [];
    const dayStops = entries.filter((e) => e.type === 'stop' && Number(e.day) === T.day)
      .sort((x, y) => (x.rank ?? 999) - (y.rank ?? 999) || String(x.time || '').localeCompare(String(y.time || '')));
    const costs = entries.filter((e) => e.type === 'cost');
    const packs = entries.filter((e) => e.type === 'pack');
    const totalSpent = costs.reduce((s, e) => s + Number(e.cents || 0) - Number(e.refund || 0), 0);
    const confirmed = (b.confirmed || []);
    const iConfirmed = confirmed.includes(state.me.user.id);

    const dayTabs = `<div class="sub-tabs">${Array.from({ length: days }, (_, i) => `<button type="button" class="${T.day === i + 1 ? 'active' : ''}" data-action="trip-day" data-id="${i + 1}">第 ${i + 1} 天</button>`).join('')}</div>`;
    const subTabs = `<div class="sub-tabs">
      ${[['stop', '行程'], ['map', '地图'], ['cost', '花费'], ['pack', '行李'], ['memory', '回忆']].map(([k, l]) => `<button type="button" class="${T.sub === k ? 'active' : ''}" data-action="trip-sub" data-id="${k}">${l}</button>`).join('')}
    </div>`;

    let body = '';
    if (T.sub === 'stop') {
      body = `<div class="inline-actions" style="margin:0 0 12px">
          <button type="button" class="button primary small" data-action="trip-add-stop" data-id="${rec.id}">＋ 添加站点</button>
          <button type="button" class="button soft small" data-action="trip-postpone" data-id="${rec.id}">顺延预览</button>
        </div>
        ${dayStops.length ? dayStops.map((s, idx) => `<article class="card trip-entry">
          <div class="section-heading">
            <strong>${s.time ? esc(s.time) + ' · ' : ''}${esc(s.name)}</strong>
            <span class="status-pill">${esc(s.visit?.kind || '地点')}</span>
          </div>
          ${s.note ? `<p class="meta">${esc(s.note)}</p>` : ''}
          ${s.visit?.booking && s.visit.booking !== '无' ? `<p class="meta">预订：${esc(s.visit.booking)}${s.visit.deadline ? ' · 截止 ' + esc(s.visit.deadline) : ''}</p>` : ''}
          ${s.diary ? `<p class="answer-box">${esc(s.diary)}</p>` : ''}
          ${s.photo ? `<img class="trip-photo-thumb" loading="lazy" src="/media/${encodeURIComponent(s.photo)}?preview=true" alt="${esc(s.name)}">` : ''}
          <div class="inline-actions">
            ${idx > 0 ? `<button type="button" class="chip-btn" data-action="trip-move-stop" data-id="${rec.id}" data-uid="${esc(s.uid)}" data-dir="-1">↑</button>` : ''}
            ${idx < dayStops.length - 1 ? `<button type="button" class="chip-btn" data-action="trip-move-stop" data-id="${rec.id}" data-uid="${esc(s.uid)}" data-dir="1">↓</button>` : ''}
            <button type="button" class="link-btn" data-action="trip-edit-stop" data-id="${rec.id}" data-uid="${esc(s.uid)}">编辑</button>
            <button type="button" class="link-btn" data-action="trip-del-entry" data-id="${rec.id}" data-uid="${esc(s.uid)}">删除</button>
          </div>
        </article>`).join('') : empty('这一天还没有安排', '点击上方「添加站点」开始规划。')}`;
    } else if (T.sub === 'map') {
      body = `<section class="card">
        <div class="section-heading"><h2>第 ${T.day} 天路线地图</h2><button type="button" class="button soft small" data-action="trip-calc-road" data-id="${rec.id}">规划路线</button></div>
        <div id="trip-map-canvas" class="peer-track-map"></div>
        <p class="meta" id="trip-road-summary" style="margin-top:8px">${esc(T.roadSummary || '需为站点填写经纬度后即可绘制与计算道路距离。')}</p>
      </section>`;
    } else if (T.sub === 'cost') {
      const byPayer = {};
      costs.forEach((c) => { const k = c.payer || '共同'; byPayer[k] = (byPayer[k] || 0) + Number(c.cents || 0) - Number(c.refund || 0); });
      body = `<section class="card">
          <div class="section-heading"><h2>花费总览</h2><button type="button" class="button primary small" data-action="trip-add-cost" data-id="${rec.id}">＋ 记一笔</button></div>
          <div class="kv-grid">
            <div class="kv-card"><small>净支出</small><strong>${yuan(totalSpent)}</strong></div>
            <div class="kv-card"><small>预算剩余</small><strong>${b.budget ? yuan(b.budget - totalSpent) : '未设预算'}</strong></div>
          </div>
          ${Object.entries(byPayer).map(([p, v]) => `<p class="meta" style="margin-top:6px">${esc(p)}：${yuan(v)}</p>`).join('')}
        </section>
        ${costs.length ? costs.map((c) => `<article class="card">
          <div class="section-heading"><strong>${esc(c.name)}</strong><b>${yuan(c.cents - (c.refund || 0))}</b></div>
          <p class="meta">第 ${c.day} 天 · ${esc(c.category || '其他')}${c.payer ? ' · ' + esc(c.payer) : ''}${c.refund ? ' · 退款 ' + yuan(c.refund) : ''}${c.settled === false ? ' · 未结清' : ''}</p>
          ${c.note ? `<p class="meta">${esc(c.note)}</p>` : ''}
          ${c.receipt ? `<img class="trip-photo-thumb" loading="lazy" src="/media/${encodeURIComponent(c.receipt)}?preview=true" alt="小票">` : ''}
          <div class="inline-actions"><button type="button" class="link-btn" data-action="trip-del-entry" data-id="${rec.id}" data-uid="${esc(c.uid)}">删除</button></div>
        </article>`).join('') : empty('还没有花费记录', '记录交通、门票和美食开支，自动汇总。')}`;
    } else if (T.sub === 'pack') {
      body = `<div class="inline-actions" style="margin:0 0 12px"><button type="button" class="button primary small" data-action="trip-add-pack" data-id="${rec.id}">＋ 添加物品/待办</button></div>
        <section class="card">${packs.length ? packs.map((p) => `<div class="trip-pack-row">
          <button type="button" class="wish-line${p.done ? ' done' : ''}" data-action="trip-toggle-pack" data-id="${rec.id}" data-uid="${esc(p.uid)}"><span class="check-circle"></span><span>${p.task ? '[待办] ' : ''}${esc(p.name)}${p.note ? ' · ' + esc(p.note) : ''}</span></button>
          <button type="button" class="link-btn" data-action="trip-del-entry" data-id="${rec.id}" data-uid="${esc(p.uid)}">删</button>
        </div>`).join('') : '<p class="meta">行李清单还是空的。</p>'}</section>`;
    } else {
      const memories = entries.filter((e) => e.type === 'stop' && (e.photo || e.diary));
      body = memories.length
        ? memories.map((m) => `<article class="card"><h3>第 ${m.day} 天 · ${esc(m.name)}</h3>${m.diary ? `<p class="card-text">${esc(m.diary)}</p>` : ''}${m.photo ? `<img class="trip-photo-thumb" loading="lazy" src="/media/${encodeURIComponent(m.photo)}?preview=true" alt="${esc(m.name)}">` : ''}</article>`).join('')
        : empty('还没有旅途回忆', '在行程站点中写下日记或添加照片后，会自动汇集在这里。');
    }

    return `<div class="subpage-bar">
        <div>
          <h1>${esc(b.title)}</h1>
          <p class="meta">${esc(b.date)} – ${tripEnd(b)} · ${b.days} 天 · 修订 v${b.revision || 0}</p>
        </div>
        <div class="inline-actions" style="margin:0">
          <button type="button" class="chip-btn" data-action="trip-plan-prefs" data-id="${rec.id}">双人偏好</button>
          <button type="button" class="chip-btn${iConfirmed ? ' active' : ''}" data-action="trip-confirm" data-id="${rec.id}">${iConfirmed ? '已确认行程' : '确认行程'}</button>
          <button type="button" class="chip-btn" data-action="trip-export" data-id="${rec.id}">导出</button>
        </div>
      </div>
      ${subTabs}
      ${['stop', 'map'].includes(T.sub) ? dayTabs : ''}
      ${body}`;
  }

  function tripsPage() {
    return state.routeParam ? tripDetailPage(state.routeParam) : tripOverviewPage();
  }

  async function initTripMap(rec) {
    const host = $('#trip-map-canvas');
    if (!host || !rec || !window.PhotoMap?.ensureLeaflet) return;
    const stops = (rec.body.entries || []).filter((e) => e.type === 'stop' && Number(e.day) === T.day && typeof e.lat === 'number' && typeof e.lng === 'number');
    try { await window.PhotoMap.ensureLeaflet(); } catch (e) { host.innerHTML = `<p class="meta" style="padding:16px">${esc(e.message)}</p>`; return; }
    if (T.map) { try { T.map.remove(); } catch {} T.map = null; }
    T.map = L.map(host, { center: [34.5, 108.9], zoom: 4, attributionControl: false });
    L.tileLayer('https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}', { subdomains: '1234', maxZoom: 18 }).addTo(T.map);
    T.layer = L.layerGroup().addTo(T.map);
    if (!stops.length) return;
    const pts = stops.map((s) => [s.lat, s.lng]);
    stops.forEach((s, i) => L.marker([s.lat, s.lng]).bindPopup(`${i + 1}. ${esc(s.name)}`).addTo(T.layer));
    if (pts.length > 1) L.polyline(pts, { color: '#3470e4', weight: 4, dashArray: '6 6' }).addTo(T.layer);
    if (pts.length === 1) T.map.setView(pts[0], 14);
    else T.map.fitBounds(pts, { padding: [36, 36], maxZoom: 15 });
  }

  function bindTripPage() {
    if (state.page !== 'together' || state.tab !== 'trips' || !state.routeParam || T.sub !== 'map') return;
    const rec = findTrip(state.routeParam);
    if (rec) initTripMap(rec);
  }

  async function openStopForm(rec, existing) {
    const v = existing?.visit || {};
    simpleForm(
      existing ? '编辑站点' : '添加行程站点',
      `<label>地点名称<input name="name" maxlength="80" value="${esc(existing?.name || '')}" required></label>
       <div class="inline-actions" style="margin:-2px 0 4px"><button type="button" class="chip-btn" id="trip-place-search-btn">搜索高德地点</button></div>
       <div class="form-row">
         <label>时间（HH:mm）<input name="time" placeholder="09:30" value="${esc(existing?.time || '')}"></label>
         <label>类别<select name="kind">${VISIT_KINDS.map((k) => `<option value="${k}" ${(v.kind || '地点') === k ? 'selected' : ''}>${k}</option>`).join('')}</select></label>
       </div>
       <div class="form-row">
         <label>纬度（可选）<input name="lat" type="number" step="0.000001" value="${existing?.lat ?? ''}"></label>
         <label>经度（可选）<input name="lng" type="number" step="0.000001" value="${existing?.lng ?? ''}"></label>
       </div>
       <label>预订状态<select name="booking">${['无', '待订', '已订', '已取消'].map((k) => `<option value="${k}" ${(v.booking || '无') === k ? 'selected' : ''}>${k}</option>`).join('')}</select></label>
       <label>备注<textarea name="note" maxlength="1000">${esc(existing?.note || '')}</textarea></label>
       <label>旅途日记<textarea name="diary" maxlength="1000">${esc(existing?.diary || '')}</textarea></label>
       <label>站点照片<input type="file" id="trip-stop-file" accept="image/*"><input type="hidden" name="photo" value="${esc(existing?.photo || '')}"></label>`,
      async (data) => {
        const lat = data.lat !== '' ? Number(data.lat) : null;
        const lng = data.lng !== '' ? Number(data.lng) : null;
        const item = {
          uid: existing?.uid || uidHex(),
          type: 'stop',
          name: data.name,
          day: existing ? existing.day : T.day,
          time: /^\d{2}:\d{2}$/.test(data.time || '') ? data.time : '',
          note: data.note || '',
          done: !!existing?.done,
          photo: data.photo || '',
          lat: isFinite(lat) && isFinite(lng) && lat !== null && lng !== null ? lat : null,
          lng: isFinite(lat) && isFinite(lng) && lat !== null && lng !== null ? lng : null,
          cents: 0,
          diary: data.diary || '',
          visit: { kind: data.kind || '地点', booking: data.booking || '无' },
          rank: existing?.rank ?? (rec.body.entries || []).length,
        };
        const entries = (rec.body.entries || []).slice();
        if (existing) {
          const i = entries.findIndex((e) => e.uid === existing.uid);
          if (i >= 0) entries[i] = item;
        } else entries.push(item);
        const ok = await saveTrip(rec, { ...rec.body, entries });
        if (ok) toast(existing ? '已更新站点' : '已添加站点');
      }
    );
    const fInp = $('#trip-stop-file');
    if (fInp) fInp.onchange = async () => {
      const f = fInp.files?.[0]; if (!f) return;
      try { toast('正在上传照片…'); const m = await uploadFile(f); $('[name=photo]', $('#simple-form')).value = m.id; toast('照片已就绪'); } catch (e) { toast(e.message); }
    };
    const sb = $('#trip-place-search-btn');
    if (sb) sb.onclick = async () => {
      const kw = $('[name=name]', $('#simple-form')).value.trim();
      if (!kw) return toast('请先输入关键词');
      try {
        const res = await post('/trips/places', { keyword: kw });
        const first = (res.places || [])[0];
        if (!first) return toast('未搜到匹配地点');
        $('[name=name]', $('#simple-form')).value = first.name || kw;
        $('[name=lat]', $('#simple-form')).value = String(first.lat ?? '');
        $('[name=lng]', $('#simple-form')).value = String(first.lng ?? '');
        toast('已填入：' + first.name);
      } catch (e) { toast(e.message); }
    };
  }

  async function handleTripAction(action, id, el) {
    if (action === 'trip-back') return navigate('together', 'trips', '');
    if (action === 'trip-open') { T.sub = 'stop'; T.day = 1; T.roadSummary = ''; return navigate('together', 'trips', id); }
    if (action === 'trip-day') { T.day = Number(id || 1); T.roadSummary = ''; renderPage(); bindTripPage(); return true; }
    if (action === 'trip-sub') { T.sub = id || 'stop'; renderPage(); bindTripPage(); return true; }
    if (action === 'trip-new') {
      simpleForm('新建双人旅记',
        `<label>旅记名称<input name="title" maxlength="60" placeholder="例如：青岛看海三日行" required></label>
         <div class="form-row">
           <label>出发日期<input name="date" type="date" value="${today()}" required></label>
           <label>天数<input name="days" type="number" min="1" max="366" value="3" required></label>
         </div>
         <label>预算（元，可选）<input name="budget" type="number" step="0.01" min="0" value="0"></label>`,
        async (data) => {
          const payload = buildTripPayload({ title: data.title, date: data.date, days: Number(data.days), budget: toCents(data.budget), revision: 0, entries: [] });
          const created = await post('/records', { kind: 'trip', body: payload, client_id: uuid() });
          await refresh();
          toast('旅记已创建');
          navigate('together', 'trips', created.id);
        }
      );
      return true;
    }
    const rec = findTrip(id);
    if (action === 'trip-edit' && rec) {
      simpleForm('编辑旅记信息',
        `<label>旅记名称<input name="title" maxlength="60" value="${esc(rec.body.title)}" required></label>
         <div class="form-row">
           <label>出发日期<input name="date" type="date" value="${esc(rec.body.date)}" required></label>
           <label>天数<input name="days" type="number" min="1" max="366" value="${rec.body.days}" required></label>
         </div>
         <label>预算（元）<input name="budget" type="number" step="0.01" min="0" value="${(Number(rec.body.budget || 0) / 100).toFixed(2)}"></label>`,
        async (data) => {
          if (await saveTrip(rec, { ...rec.body, title: data.title, date: data.date, days: Number(data.days), budget: toCents(data.budget) })) toast('旅记已更新');
        }
      );
      return true;
    }
    if (action === 'trip-delete' && rec) {
      confirmAction('删除这趟旅记？', '旅记会进入回收站，可随时恢复。', async () => { await del('/records/' + rec.id); await refresh(); toast('已移入回收站'); });
      return true;
    }
    if (action === 'trip-export' && rec) {
      const blob = new Blob([JSON.stringify(rec.body, null, 2)], { type: 'application/json;charset=utf-8' });
      const a = document.createElement('a'); a.href = URL.createObjectURL(blob); a.download = `${rec.body.title || 'trip'}.json`; a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 4000); toast('已导出旅记 JSON');
      return true;
    }
    if (action === 'trip-postpone' && rec) {
      simpleForm('顺延出发日期', `<label>新出发日期<input name="date" type="date" value="${esc(rec.body.date)}" required></label><p class="small-note">保存后天数与每天安排保持不变，仅整体平移起止日期。</p>`, async (data) => {
        if (await saveTrip(rec, { ...rec.body, date: data.date })) toast('日期已顺延');
      });
      return true;
    }
    if (action === 'trip-add-stop' && rec) { await openStopForm(rec, null); return true; }
    if (action === 'trip-edit-stop' && rec) {
      const existing = (rec.body.entries || []).find((e) => e.uid === el?.dataset?.uid);
      if (existing) await openStopForm(rec, existing);
      return true;
    }
    if (action === 'trip-move-stop' && rec) {
      const uid = el?.dataset?.uid, dir = Number(el?.dataset?.dir || 0);
      const all = (rec.body.entries || []).slice();
      const dayStops = all.filter((e) => e.type === 'stop' && Number(e.day) === T.day).sort((x, y) => (x.rank ?? 999) - (y.rank ?? 999));
      const idx = dayStops.findIndex((e) => e.uid === uid), next = idx + dir;
      if (idx < 0 || next < 0 || next >= dayStops.length) return true;
      [dayStops[idx], dayStops[next]] = [dayStops[next], dayStops[idx]];
      dayStops.forEach((s, i) => { s.rank = i; });
      await saveTrip(rec, { ...rec.body, entries: all });
      return true;
    }
    if (action === 'trip-add-cost' && rec) {
      simpleForm('记一笔旅行花费',
        `<label>项目名称<input name="name" maxlength="80" required></label>
         <div class="form-row">
           <label>金额（元）<input name="yuan" type="number" step="0.01" min="0.01" required></label>
           <label>类别<select name="category">${COST_CATS.map((k) => `<option value="${k}">${k}</option>`).join('')}</select></label>
         </div>
         <div class="form-row">
           <label>付款人<input name="payer" maxlength="60" value="${esc(state.me.user.name)}"></label>
           <label>第几天<input name="day" type="number" min="1" max="${rec.body.days}" value="${T.day}"></label>
         </div>
         <label>小票照片（可选）<input type="file" id="trip-cost-file" accept="image/*"><input type="hidden" name="receipt"></label>
         <label>备注<textarea name="note" maxlength="1000"></textarea></label>`,
        async (data) => {
          const entries = (rec.body.entries || []).slice();
          entries.push({ uid: uidHex(), type: 'cost', name: data.name, day: Number(data.day || T.day), time: '', note: data.note || '', done: false, photo: '', lat: null, lng: null, cents: Math.max(1, toCents(data.yuan)), category: data.category || '其他', payer: data.payer || '', settled: true, receipt: data.receipt || '' });
          if (await saveTrip(rec, { ...rec.body, entries })) toast('已记账');
        }
      );
      const cf = $('#trip-cost-file');
      if (cf) cf.onchange = async () => {
        const f = cf.files?.[0]; if (!f) return;
        try { toast('上传小票中…'); const m = await uploadFile(f); $('[name=receipt]', $('#simple-form')).value = m.id; toast('小票已上传'); } catch (e) { toast(e.message); }
      };
      return true;
    }
    if (action === 'trip-add-pack' && rec) {
      simpleForm('添加行李 / 待办',
        `<label>名称<input name="name" maxlength="80" required></label>
         <label>备注（可选）<input name="note" maxlength="200"></label>
         <label class="switch-row">标记为准备待办<input type="checkbox" name="task"></label>`,
        async (data) => {
          const entries = (rec.body.entries || []).slice();
          entries.push({ uid: uidHex(), type: 'pack', name: data.name, day: 1, time: '', note: data.note || '', done: false, photo: '', lat: null, lng: null, cents: 0, task: !!data.task });
          if (await saveTrip(rec, { ...rec.body, entries })) toast('已加入清单');
        }
      );
      return true;
    }
    if (action === 'trip-toggle-pack' && rec) {
      const uid = el?.dataset?.uid;
      const entries = (rec.body.entries || []).map((e) => e.uid === uid ? { ...e, done: !e.done } : e);
      await saveTrip(rec, { ...rec.body, entries });
      return true;
    }
    if (action === 'trip-del-entry' && rec) {
      const uid = el?.dataset?.uid;
      confirmAction('删除这一项？', '保存后同步给另一半。', async () => {
        const entries = (rec.body.entries || []).filter((e) => e.uid !== uid);
        await saveTrip(rec, { ...rec.body, entries });
      });
      return true;
    }
    if (action === 'trip-calc-road' && rec) {
      const stops = (rec.body.entries || []).filter((e) => e.type === 'stop' && Number(e.day) === T.day && typeof e.lat === 'number' && typeof e.lng === 'number');
      if (stops.length < 2) { toast('当天至少需要 2 个带坐标的站点'); return true; }
      try {
        const res = await post('/trips/road', { origin: { lng: stops[0].lng, lat: stops[0].lat }, destination: { lng: stops[stops.length - 1].lng, lat: stops[stops.length - 1].lat }, mode: '自驾' });
        T.roadSummary = `首尾道路距离 ${(Number(res.meters || 0) / 1000).toFixed(1)} 公里 · 预计 ${Math.round(Number(res.seconds || 0) / 60)} 分钟`;
        if (T.layer && Array.isArray(res.points) && res.points.length) {
          L.polyline(res.points.map((p) => [p.lat, p.lng]), { color: '#e04868', weight: 5 }).addTo(T.layer);
        }
        const sum = $('#trip-road-summary'); if (sum) sum.textContent = T.roadSummary;
        toast(T.roadSummary);
      } catch (e) { toast(e.message); }
      return true;
    }
    if (action === 'trip-plan-prefs' && rec) {
      const mine = (rec.body.plans || {})[state.me.user.id] || null;
      simpleForm('我的出行偏好',
        `<div class="form-row"><label>可出发<input name="start" type="date" value="${esc(mine?.start || rec.body.date)}" required></label><label>最晚返程<input name="end" type="date" value="${esc(mine?.end || tripEnd(rec.body))}" required></label></div>
         <label>节奏<select name="pace">${['轻松', '适中', '紧凑'].map((p) => `<option value="${p}" ${(mine?.pace || '适中') === p ? 'selected' : ''}>${p}</option>`).join('')}</select></label>
         <label>想去的地方<input name="places" maxlength="160" value="${esc(mine?.places || '')}"></label>
         <label>忌口 / 避免<input name="avoid" maxlength="160" value="${esc(mine?.avoid || '')}"></label>`,
        async (data) => {
          await put('/records/' + rec.id, { kind: 'trip', body: { my_plan: { start: data.start, end: data.end, pace: data.pace, likes: '', places: data.places || '', avoid: data.avoid || '', share_ai: false }, base_plan: mine } });
          await refresh(); toast('已保存我的出行偏好');
        }
      );
      return true;
    }
    if (action === 'trip-confirm' && rec) {
      const iConfirmed = (rec.body.confirmed || []).includes(state.me.user.id);
      await put('/records/' + rec.id, { kind: 'trip', body: { confirm: !iConfirmed, revision: rec.body.revision } });
      await refresh(); toast(!iConfirmed ? '已确认行程' : '已取消确认');
      return true;
    }
    if (action === 'trip-weather-modal') {
      simpleForm('查询目的地天气', `<label>城市行政区编码（6 位 adcode，如青岛 370200）<input name="city" pattern="\\d{6}" maxlength="6" placeholder="370200" required></label>`, async (data) => {
        const res = await post('/trips/weather', { city: data.city });
        const days = (res.days || []).map((d) => `<div class="peer-usage-row"><strong>${esc(d.date)}</strong><span>${esc(d.dayweather)} / ${esc(d.nightweather)} · ${esc(d.nighttemp)}°C–${esc(d.daytemp)}°C</span></div>`).join('');
        setTimeout(() => openModal(`${res.city} 近期天气`, days || '<p class="meta">暂无预报数据</p>'), 60);
      });
      return true;
    }
    if (action === 'trip-ai-modal') {
      simpleForm('AI 行程规划',
        `<label>目的地<input name="destination" maxlength="80" placeholder="例如：厦门" required></label>
         <label>天数（1–7 天）<input name="days" type="number" min="1" max="7" value="3" required></label>
         <label>偏好（可选）<textarea name="preference" maxlength="1600" placeholder="海边、咖啡馆、节奏轻松"></textarea></label>`,
        async (data) => {
          const res = await post('/trips/plan', { destination: data.destination, days: Number(data.days), preference: data.preference || '' });
          const text = JSON.stringify(res, null, 2);
          setTimeout(() => openModal('规划建议', `<pre style="white-space:pre-wrap;font-size:var(--fs-xs);max-height:55vh;overflow:auto">${esc(text)}</pre>`), 60);
        }
      );
      return true;
    }
    return false;
  }

  window.tripsPage = tripsPage;
  window.bindTripPage = bindTripPage;
  window.handleTripAction = handleTripAction;
})();
