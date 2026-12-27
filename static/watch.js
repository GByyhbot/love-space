/* 恋爱空间 · 一起看房间、片源浏览与来源管理（App 3.9.2 对齐）
 * 支持空间视频 + Happy Capy 剧集源；若服务端启用 WATCH_SERVER_HPP 则自动接入 HPP 聚合源。
 */
(function () {
  'use strict';

  const W = {
    room: null,
    videos: [],
    dramaSources: null,
    hppEnabled: null,  // null | true | false
    hppSources: null,
    browseTab: 'album',
    browseItems: [],
    browseDetail: null,
    browseQuery: '',
    diag: null,
    syncing: false,
    lastPushAt: 0,
  };

  const fmtClock = (s) => {
    const v = Math.max(0, Math.floor(Number(s || 0)));
    const h = Math.floor(v / 3600), m = Math.floor((v % 3600) / 60), sec = v % 60;
    return h ? `${h}:${String(m).padStart(2, '0')}:${String(sec).padStart(2, '0')}` : `${m}:${String(sec).padStart(2, '0')}`;
  };

  async function loadWatchData(forceRender = false) {
    if (!state.me) return;
    const sub = state.tab || 'room';
    try {
      if (sub === 'room') {
        const [room, vids] = await Promise.all([api('/watch'), api('/media/videos?limit=60')]);
        W.room = room; W.videos = Array.isArray(vids) ? vids : [];
      } else if (sub === 'browse') {
        const [vids, ds] = await Promise.all([
          api('/media/videos?limit=60'),
          api('/drama-sources').catch(() => ({ services: [] })),
        ]);
        W.videos = Array.isArray(vids) ? vids : [];
        W.dramaSources = ds;
        try {
          W.hppSources = await api('/watch/sources');
          W.hppEnabled = true;
        } catch {
          W.hppEnabled = false;
        }
      } else if (sub === 'plugins') {
        W.dramaSources = await api('/drama-sources').catch(() => ({ services: [] }));
        try {
          W.hppSources = await api('/watch/sources');
          W.hppEnabled = true;
        } catch {
          W.hppEnabled = false;
        }
      }
    } catch (e) {
      toast(e.message || '加载一起看信息失败');
    }
    if (forceRender && state.page === 'watch') { renderPage(); bindWatchPage(); }
  }

  function currentStreamUrl(room) {
    if (!room) return '';
    if (room.media) return `/media/${encodeURIComponent(room.media)}?preview=true`;
    if (room.drama_src && room.drama_provider && room.drama_id) {
      return `/api/dramas/${encodeURIComponent(room.drama_src)}/${encodeURIComponent(room.drama_provider)}/${encodeURIComponent(room.drama_id)}/stream/${encodeURIComponent(String(room.drama_ep || 1))}`;
    }
    return '';
  }

  function watchRoomMarkup() {
    const r = W.room || {};
    const src = currentStreamUrl(r);
    const chats = recordsOf('chat').slice(-30);
    return `<div class="subpage-bar">
        <div><h1>一起看</h1><p class="meta">${r.title ? '正在播放：' + esc(r.title) : '选一段视频，和 TA 同步看吧'}</p></div>
        <div class="inline-actions" style="margin:0">
          <button type="button" class="chip-btn" data-action="watch-invite">邀请 TA</button>
          <button type="button" class="chip-btn" data-action="watch-nav" data-id="browse">选片源</button>
          <button type="button" class="chip-btn" data-action="watch-nav" data-id="plugins">来源管理</button>
        </div>
      </div>
      <section class="card watch-stage-card">
        <div class="watch-stage">
          ${src ? `<video id="watch-video" src="${src}" controls playsinline preload="metadata"></video>` : '<div class="watch-empty"><p>还没有选择影片</p><button type="button" class="button primary small" data-action="watch-nav" data-id="browse">去选片源</button></div>'}
        </div>
        <div class="watch-controls">
          <span class="meta">进度 ${fmtClock(r.position)}${r.duration ? ' / ' + fmtClock(r.duration) : ''} · ${r.playing ? '播放中' : '已暂停'}</span>
          <div class="inline-actions" style="margin:0">
            <button type="button" class="button soft small" data-action="watch-sync-pull">对齐进度</button>
            <button type="button" class="button primary small" data-action="watch-sync-push">推送我的进度</button>
          </div>
        </div>
      </section>
      <section class="card">
        <div class="section-heading"><h2>边看边聊</h2></div>
        <div class="watch-chat-log">${chats.map((c) => `<div class="watch-chat-line"><strong>${esc(person(c.author).name)}：</strong><span>${esc(c.body.content || (c.body.media?.length ? '[附件]' : ''))}</span></div>`).join('') || '<p class="meta">暂无对话</p>'}</div>
        <form id="watch-chat-form" class="quest-input-row" style="margin-top:10px">
          <input id="watch-chat-input" placeholder="边看边说…" maxlength="500" required>
          <button type="submit" class="button primary small">发送</button>
        </form>
      </section>`;
  }

  function watchBrowseMarkup() {
    const services = W.dramaSources?.services || [];
    const hppNotice = W.hppEnabled === false
      ? '<div class="platform-note">服务端未启用 HPP JS 插件扩展（WATCH_SERVER_HPP=0），当前可用「空间视频」与「Happy Capy 剧集源」。</div>'
      : '';
    return `<div class="subpage-bar">
        <div><h1>选片源</h1><p class="meta">选择空间视频或在线剧集源同步播放</p></div>
        <div class="inline-actions" style="margin:0">
          <button type="button" class="chip-btn" data-action="watch-nav" data-id="room">← 回房间</button>
          <button type="button" class="chip-btn" data-action="watch-nav" data-id="plugins">来源管理</button>
        </div>
      </div>
      ${hppNotice}
      <section class="card">
        <div class="section-heading"><h2>空间视频（${W.videos.length}）</h2></div>
        ${W.videos.length ? `<div class="grid-auto">${W.videos.map((v) => `<div class="kv-card">
          <strong>${esc(v.name || '未命名视频')}</strong>
          <small>${v.status === 'ready' ? '可播放' : esc(v.status || '')}</small>
          <div class="inline-actions"><button type="button" class="button primary small" data-action="watch-pick-media" data-id="${esc(v.id)}" data-title="${esc(v.name || '空间视频')}">一起看</button></div>
        </div>`).join('')}</div>` : '<p class="meta">空间里还没有上传视频，可在聊天或时光中上传视频。</p>'}
      </section>
      <section class="card">
        <div class="section-heading"><h2>Happy Capy 剧集源</h2></div>
        ${services.length ? services.map((s) => `<div style="margin-bottom:10px">
          <strong>${esc(s.name || s.id)}</strong> <small class="meta">${esc(s.base || '')}</small>
          <div class="chip-row" style="margin-top:6px">
            ${(s.providers || []).map((p) => `<button type="button" class="chip-btn" data-action="watch-capy-browse" data-sid="${esc(s.id)}" data-pid="${esc(p.id)}">${esc(p.title || p.id)}</button>`).join('') || '<span class="meta">无可用提供商</span>'}
          </div>
        </div>`).join('') : '<p class="meta">尚未配置剧集源，可前往「来源管理」添加。</p>'}
      </section>
      ${W.browseItems.length ? `<section class="card"><div class="section-heading"><h2>剧集列表</h2></div><div class="grid-auto">${W.browseItems.map((it) => `<div class="kv-card"><strong>${esc(it.title || it.name || it.id)}</strong><div class="inline-actions"><button type="button" class="button soft small" data-action="watch-capy-detail" data-id="${esc(it.id)}" data-title="${esc(it.title || '')}">选集播放</button></div></div>`).join('')}</div></section>` : ''}`;
  }

  function watchPluginsMarkup() {
    const services = W.dramaSources?.services || [];
    return `<div class="subpage-bar">
        <div><h1>来源管理</h1><p class="meta">管理 Happy Capy 服务与可选 HPP 扩展</p></div>
        <button type="button" class="chip-btn" data-action="watch-nav" data-id="browse">← 回选片源</button>
      </div>
      ${W.hppEnabled === false ? '<div class="platform-note">服务端未启用 HPP 扩展源（WATCH_SERVER_HPP=0）；Android 端本地运行 HPP 插件。</div>' : ''}
      <section class="card">
        <div class="section-heading">
          <h2>Happy Capy 服务</h2>
          <div class="inline-actions" style="margin:0">
            <button type="button" class="button soft small" data-action="watch-capy-diag">诊断状态</button>
            <button type="button" class="button primary small" data-action="watch-capy-add">添加服务</button>
          </div>
        </div>
        ${services.length ? services.map((s) => `<div class="peer-usage-row">
          <div><strong>${esc(s.name || s.id)}</strong><small class="meta">${esc(s.base || '')}</small></div>
          <button type="button" class="button danger small" data-action="watch-capy-del" data-id="${esc(s.id)}">移除</button>
        </div>`).join('') : '<p class="meta">暂无已添加的 Happy Capy 服务。</p>'}
      </section>
      ${W.diag ? `<section class="card"><h2>诊断报告</h2><pre style="white-space:pre-wrap;font-size:var(--fs-xs);max-height:300px;overflow:auto">${esc(JSON.stringify(W.diag, null, 2))}</pre></section>` : ''}`;
  }

  function watchPage() {
    if (state.tab === 'browse') return watchBrowseMarkup();
    if (state.tab === 'plugins') return watchPluginsMarkup();
    return watchRoomMarkup();
  }

  function bindWatchPage() {
    if (state.page !== 'watch') return;
    const v = $('#watch-video');
    if (v && W.room) {
      v.addEventListener('loadedmetadata', () => {
        if (W.room.position > 1 && Math.abs(v.currentTime - W.room.position) > 3) {
          try { v.currentTime = Math.min(W.room.position, v.duration || W.room.position); } catch {}
        }
      });
      const pushState = (playing) => {
        if (W.syncing) return;
        const nowTs = Date.now();
        if (nowTs - W.lastPushAt < 800) return;
        W.lastPushAt = nowTs;
        put('/watch', {
          position: Number(v.currentTime || 0),
          duration: isFinite(v.duration) ? Number(v.duration) : 0,
          playing,
          rate: Number(v.playbackRate || 1),
        }).then((st) => { W.room = st; }).catch(() => {});
      };
      v.addEventListener('play', () => pushState(true));
      v.addEventListener('pause', () => pushState(false));
      v.addEventListener('seeked', () => pushState(!v.paused));
    }
    const cf = $('#watch-chat-form');
    if (cf) {
      cf.onsubmit = async (e) => {
        e.preventDefault();
        const inp = $('#watch-chat-input');
        const text = (inp?.value || '').trim();
        if (!text) return;
        try {
          await sendChat({ content: text, date: today(), media: [] });
          inp.value = '';
          await refresh();
        } catch (err) { toast(err.message); }
      };
    }
  }

  async function handleWatchAction(action, id, el) {
    if (action === 'watch-nav') return navigate('watch', id || 'room');
    if (action === 'watch-sync-pull') {
      W.room = await api('/watch');
      const v = $('#watch-video');
      if (v && W.room) {
        W.syncing = true;
        try { v.currentTime = Number(W.room.position || 0); } catch {}
        if (W.room.playing) v.play().catch(() => {}); else v.pause();
        setTimeout(() => { W.syncing = false; }, 400);
      }
      toast('已对齐房间进度');
      return true;
    }
    if (action === 'watch-sync-push') {
      const v = $('#watch-video');
      W.room = await put('/watch', { position: v ? Number(v.currentTime || 0) : 0, duration: v && isFinite(v.duration) ? Number(v.duration) : 0, playing: v ? !v.paused : false });
      toast('已同步当前进度给对方');
      return true;
    }
    if (action === 'watch-invite') {
      const title = W.room?.title || '一起看视频';
      await sendChat({ content: `邀请你一起看《${title}》`, date: today(), media: [], watch_invite: { v: 1, title, source_label: '一起看房间' } });
      toast('已发送一起看邀请');
      return true;
    }
    if (action === 'watch-pick-media') {
      W.room = await put('/watch', { source_type: 'media', media: id, title: el?.dataset?.title || '空间视频', position: 0, playing: false });
      return navigate('watch', 'room');
    }
    if (action === 'watch-capy-browse') {
      const sid = el?.dataset?.sid, pid = el?.dataset?.pid;
      W.activeCapy = { sid, pid };
      const res = await api(`/dramas/${encodeURIComponent(sid)}/${encodeURIComponent(pid)}?page=1`);
      W.browseItems = res.items || res.list || [];
      renderPage();
      return true;
    }
    if (action === 'watch-capy-detail' && W.activeCapy) {
      const { sid, pid } = W.activeCapy;
      W.room = await put('/watch', { source_type: 'capy', drama_src: sid, drama_provider: pid, drama_id: id, drama_ep: 1, title: el?.dataset?.title || id, position: 0, playing: false });
      return navigate('watch', 'room');
    }
    if (action === 'watch-capy-add') {
      simpleForm('添加 Happy Capy 服务',
        `<label>名称<input name="name" maxlength="24" placeholder="自建片源"></label>
         <label>服务地址<input name="base" type="url" placeholder="https://..." required></label>
         <label>访问令牌（可选）<input name="token" type="password"></label>`,
        async (data) => {
          await post('/drama-sources', data);
          toast('已添加服务');
          await loadWatchData(true);
        }
      );
      return true;
    }
    if (action === 'watch-capy-del') {
      confirmAction('移除该剧集源？', '移除后可在需要时重新添加。', async () => {
        await del('/drama-sources/' + encodeURIComponent(id));
        await loadWatchData(true);
      });
      return true;
    }
    if (action === 'watch-capy-diag') {
      W.diag = await api('/drama-sources/diagnostics?probe=true');
      renderPage();
      return true;
    }
    return false;
  }

  window.onWatchEvent = () => {
    if (state.page === 'watch' && (state.tab || 'room') === 'room') loadWatchData(true);
  };
  window.watchPage = watchPage;
  window.loadWatchData = loadWatchData;
  window.bindWatchPage = bindWatchPage;
  window.handleWatchAction = handleWatchAction;
})();
