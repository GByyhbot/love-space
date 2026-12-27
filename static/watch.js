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
  };

  const fmtClock = (s) => {
    const v = Math.max(0, Math.floor(Number(s || 0)));
    const h = Math.floor(v / 3600), m = Math.floor((v % 3600) / 60), sec = v % 60;
    return h ? `${h}:${String(m).padStart(2, '0')}:${String(sec).padStart(2, '0')}` : `${m}:${String(sec).padStart(2, '0')}`;
  };

  let watchRequest = 0;
  async function loadWatchData(forceRender = false) {
    if (!state.me) return;
    const active = navigation.current(), request = ++watchRequest;
    const current = () => active() && request === watchRequest;
    const sub = state.tab || 'room';
    try {
      if (sub === 'room') {
        const [room, vids] = await Promise.all([api('/watch'), api('/media/videos?limit=60')]);
        if (!current()) return;
        W.room = room;
        W.videos = Array.isArray(vids) ? vids : [];
      } else if (sub === 'plugins' || sub === 'browse') {
        const [videos, sources, hpp] = await Promise.all([
          sub === 'browse' ? api('/media/videos?limit=60') : W.videos,
          api('/drama-sources').catch(() => ({ services: [], unavailable: true })),
          api('/watch/sources').catch(() => null)
        ]);
        if (!current()) return;
        W.videos = Array.isArray(videos) ? videos : [];
        W.dramaSources = sources;
        W.hppSources = hpp;
        W.hppEnabled = hpp !== null;
      }
    } catch (e) {
      if (current()) toast(e.message || '加载一起看信息失败');
    }
    if (current() && forceRender && state.page === 'watch') renderPage();
  }

  function currentStreamUrl(room) {
    if (!room) return '';
    if (room.media) return `/media/${encodeURIComponent(room.media)}?preview=true`;
    if (room.drama_src && room.drama_provider && room.drama_id) {
      return `/api/dramas/${encodeURIComponent(room.drama_src)}/${encodeURIComponent(room.drama_provider)}/${encodeURIComponent(room.drama_id)}/stream/${encodeURIComponent(String(room.drama_ep || 1))}`;
    }
    return '';
  }

  window.watchRoomMarkupModel=()=>({W,currentStreamUrl,recordsOf,esc,fmtClock,person});

  window.watchBrowseMarkupModel=()=>({W,esc});

  window.watchPluginsMarkupModel=()=>({W,esc});

  window.watchPageModel=()=>({state});

  // Serialize writes so that a quick play/pause or seek cannot finish out of order.
  let pendingWrite = Promise.resolve();
  const expectedEvents = new WeakMap();

  function pushProgress(v) {
    const data = {
      position: Number(v.currentTime || 0),
      duration: Number.isFinite(v.duration) ? v.duration : 0,
      playing: !v.paused && !v.ended,
      rate: v.playbackRate,
    };
    const write = pendingWrite.then(async () => {
      if (!v.isConnected || v !== $('#watch-video')) return;
      const room = await put('/watch', data);
      if (v.isConnected && v === $('#watch-video')) W.room = room;
    });
    pendingWrite = write.catch(() => {});
    return write;
  }

  function applyProgress(v, room, play) {
    const expected = expectedEvents.get(v);
    const rate = Number(room.rate || 1);
    if (rate >= 0.25 && rate <= 4 && rate !== v.playbackRate) {
      expected.add('ratechange');
      v.playbackRate = rate;
    }
    const position = Math.min(Number(room.position || 0), v.duration || Infinity);
    if (Math.abs(v.currentTime - position) > 0.05) {
      expected.add('seeked');
      v.currentTime = position;
    }
    if (!play || room.playing !== v.paused) return;
    if (room.playing) {
      expected.add('play');
      return v.play().catch(() => {
        expected.delete('play');
        throw Error('已定位到房间进度，请点击视频开始播放');
      });
    }
    expected.add('pause');
    v.pause();
  }

  function bindWatchPage() {
    if (state.page !== 'watch') return;
    const v = $('#watch-video');
    if (v && W.room && !expectedEvents.has(v)) {
      const expected = new Set();
      expectedEvents.set(v, expected);
      const restore = () => {
        if (v.isConnected && v.paused) applyProgress(v, W.room, false);
      };
      if (v.readyState >= 1) restore();
      v.addEventListener('loadedmetadata', restore);
      for (const type of ['play','pause','seeked','ratechange']) {
        v.addEventListener(type, () => {
          if (!v.isConnected || expected.delete(type)) return;
          pushProgress(v).catch(() => toast('播放进度同步失败，请重试'));
        });
      }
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
      const active = navigation.current();
      await pendingWrite;
      const room = await api('/watch');
      if (!active()) return true;
      W.room = room;
      renderPage();
      const v = $('#watch-video');
      if (!v) return toast('请先选择影片');
      if (v.readyState < 1) return toast('视频正在加载，加载后请再次对齐');
      await applyProgress(v, room, true);
      if (active()) toast('已对齐房间进度');
      return true;
    }
    if (action === 'watch-sync-push') {
      const v = $('#watch-video');
      if (!v || v.readyState < 1) return toast('请先加载影片');
      await pushProgress(v);
      if (v.isConnected) {
        renderPage();
        toast('已同步当前进度给对方');
      }
      return true;
    }
    if (action === 'watch-invite') {
      const title = W.room?.title || '一起看视频';
      await sendChat({ content: `邀请你一起看《${title}》`, date: today(), media: [], watch_invite: { v: 1, title, source_label: '一起看房间' } });
      toast('已发送一起看邀请');
      return true;
    }
    if (action === 'watch-pick-media') {
      W.room = await put('/watch', { source_type: 'media', media: id, title: el?.dataset?.title || '空间视频', position: 0, duration: 0, rate: 1, playing: false });
      return navigate('watch', 'room');
    }
    if (action === 'watch-retry-sources') {
      const active = navigation.current();
      const sources = await api('/drama-sources?refresh=true');
      if (active()) {
        W.dramaSources = sources;
        W.browseItems = [];
        W.activeCapy = null;
        renderPage();
      }
      return true;
    }
    if (action === 'watch-capy-browse') {
      const sid = el?.dataset?.sid, pid = el?.dataset?.pid;
      const active = navigation.current();
      const selected = { sid, pid };
      W.activeCapy = selected;
      W.browseItems = [];
      renderPage();
      const res = await api(`/dramas/${encodeURIComponent(sid)}/${encodeURIComponent(pid)}?page=1`);
      if (!active() || W.activeCapy !== selected) return true;
      W.browseItems = res.items || res.list || [];
      renderPage();
      return true;
    }
    if (action === 'watch-capy-detail' && W.activeCapy) {
      const { sid, pid } = W.activeCapy;
      W.room = await put('/watch', { source_type: 'capy', drama_src: sid, drama_provider: pid, drama_id: id, drama_ep: 1, title: el?.dataset?.title || id, position: 0, duration: 0, rate: 1, playing: false });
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

  window.loadWatchData = loadWatchData;
  window.bindWatchPage = bindWatchPage;
  window.handleWatchAction = handleWatchAction;
})();
