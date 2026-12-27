/* B1 照片地图（并入补令一 · 小米相册式缩略图标记 + 封面真实坐标锚定 + 安全空态容器）。
 *
 * 约定：
 * · 坐标一律 GCJ-02——服务端 /api/photos/map 已转好（响应带 coord_sys），前端**零二次转换**；
 * · 无 GPS 的照片永不上图（服务端已过滤），前端不做任何「用轨迹/上传位置补点」的动作；
 * · 视野变化 moveend/zoomend 防抖 250ms 再请求，首次打开按 bounds 自动 fitBounds 聚焦；
 * · 不破坏 #photo-map DOM，空态/错误改挂外层 .photo-map-wrap 兄弟遮罩。
 */
(function () {
  'use strict';

  const TILE = 'https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}';
  const DEBOUNCE_MS = 250;
  const LEAFLET_VER = '311';
  let leafletPromise = null;

  function ensureLeaflet() {
    if (typeof window.L !== 'undefined') return Promise.resolve();
    if (leafletPromise) return leafletPromise;
    leafletPromise = new Promise((resolve, reject) => {
      if (!document.querySelector('link[data-leaflet-css]')) {
        const link = document.createElement('link');
        link.rel = 'stylesheet';
        link.href = `/static/vendor/leaflet/leaflet.css?v=${LEAFLET_VER}`;
        link.dataset.leafletCss = '1';
        document.head.appendChild(link);
      }
      const script = document.createElement('script');
      script.src = `/static/vendor/leaflet/leaflet.js?v=${LEAFLET_VER}`;
      script.async = true;
      script.onload = () => resolve();
      script.onerror = () => {
        leafletPromise = null;
        reject(new Error('地图组件加载失败，请稍后重试'));
      };
      document.head.appendChild(script);
    });
    return leafletPromise;
  }

  const S = {
    map: null,
    layer: null,
    timer: 0,
    album: '',
    lastKey: '',
    total: 0,
    fitted: false,
  };

  function el(id) { return document.getElementById(id); }

  function debounce(fn) {
    clearTimeout(S.timer);
    S.timer = setTimeout(fn, DEBOUNCE_MS);
  }

  function ensureOverlay() {
    let box = el('photo-map-empty');
    if (box) return box;
    const host = el('photo-map');
    const wrap = host ? host.parentElement : null;
    if (!wrap) return null;
    box = document.createElement('div');
    box.id = 'photo-map-empty';
    box.className = 'photo-map-empty';
    box.hidden = true;
    wrap.appendChild(box);
    return box;
  }

  function showOverlay(html) {
    const box = ensureOverlay();
    if (!box) return;
    box.innerHTML = html;
    box.hidden = false;
  }

  function hideOverlay() {
    const box = el('photo-map-empty');
    if (box) box.hidden = true;
  }

  /** 当前视野（GCJ-02 bbox + zoom）。 */
  function viewport() {
    const b = S.map.getBounds();
    return {
      min_lat: b.getSouth(), max_lat: b.getNorth(),
      min_lng: b.getWest(), max_lng: b.getEast(),
      zoom: Math.round(S.map.getZoom() * 100) / 100,
    };
  }

  function applyBounds(b) {
    if (!b || !S.map) return;
    const dLat = Math.abs((b.max_lat || 0) - (b.min_lat || 0));
    const dLng = Math.abs((b.max_lng || 0) - (b.min_lng || 0));
    if (dLat < 1e-4 && dLng < 1e-4) {
      S.map.setView([b.min_lat, b.min_lng], 15, { animate: false });
    } else {
      S.map.fitBounds([[b.min_lat, b.min_lng], [b.max_lat, b.max_lng]], {
        padding: [48, 48],
        maxZoom: 15,
        animate: false,
      });
    }
  }

  let mapRevision=0, drawerRevision=0;
  async function loadInitialOverview(revision) {
    const params = new URLSearchParams({ zoom: '4' });
    if (S.album) params.set('album', S.album);
    try {
      const data = await api('/photos/map?' + params.toString());
      if(revision!==mapRevision || S.lastKey)return;
      S.total = data.total_with_gps || 0;
      const cnt = el('photo-map-count');
      if (cnt) cnt.textContent = S.total ? `${S.total} 张带位置的照片` : '';
      if (!S.total) {
        render([]);
        showOverlay('<strong>还没有带拍摄位置的照片</strong>'
          + '<span>拍摄带位置信息的相机照片并从手机原相册上传，就会出现在地图上（不用定位轨迹代替）。</span>');
        return;
      }
      hideOverlay();
      render(data.clusters || []);
      if (data.bounds && !S.fitted) {
        S.fitted = true;
        applyBounds(data.bounds);
      }
    } catch (e) {
      if(revision!==mapRevision)return;
      showOverlay(`照片位置没拉下来：${esc(e.message || '请稍后重试')}`);
    }
  }

  async function fetchClusters() {
    const revision=mapRevision;
    if (!S.map) return;
    const vp = viewport();
    const params = new URLSearchParams({
      min_lat: vp.min_lat, max_lat: vp.max_lat,
      min_lng: vp.min_lng, max_lng: vp.max_lng,
      zoom: vp.zoom,
    });
    if (S.album) params.set('album', S.album);
    const key = params.toString();
    if (key === S.lastKey) return;
    S.lastKey = key;
    try {
      const data = await api('/photos/map?' + key);
      if(revision!==mapRevision || key!==S.lastKey)return;
      S.total = data.total_with_gps || 0;
      const cnt = el('photo-map-count');
      if (cnt) cnt.textContent = S.total ? `${S.total} 张带位置的照片` : '';
      hideOverlay();
      render(data.clusters || []);
    } catch (e) {
      if(revision!==mapRevision)return;
      showOverlay(`照片位置没拉下来：${esc(e.message || '请稍后重试')}`);
    }
  }

  function render(clusters) {
    if (!S.layer) S.layer = L.layerGroup().addTo(S.map);
    S.layer.clearLayers();
    if (!clusters.length) return;
    clusters.forEach((c) => {
      const cover = c.cover_id || (c.photo_ids && c.photo_ids[0]) || '';
      const imgUrl = cover ? `/media/${encodeURIComponent(cover)}?preview=true` : '';
      const badge = c.count > 1
        ? `<span class="photo-pin-badge">${c.count > 99 ? '99+' : c.count}</span>`
        : '';
      const icon = L.divIcon({
        className: 'photo-cluster',
        html: `<div class="photo-pin">
          <div class="photo-pin-frame">${imgUrl ? `<img src="${imgUrl}" loading="lazy" alt="">` : ''}</div>
          ${badge}
          <span class="photo-pin-tip"></span>
        </div>`,
        iconSize: [54, 62],
        iconAnchor: [27, 62],
      });
      L.marker([c.lat, c.lng], { icon })
        .addTo(S.layer)
        .on('click', () => openDrawer(c));
    });
  }

  /** 簇照片抽屉：拿到 by-ids 后按拍摄时间新→旧铺网格。 */
  async function openDrawer(cluster) {
    const revision=++drawerRevision;
    const drawer = el('photo-map-drawer');
    if (!drawer) return;
    drawer.hidden = false;
    drawer.innerHTML = '<div class="photo-map-drawer-inner"><div class="photo-map-drawer-head">正在取图…</div></div>';
    try {
      const photos = await post('/photos/by-ids', { ids: cluster.photo_ids || [] });
      if(revision!==drawerRevision || !drawer.isConnected)return;
      const list = Array.isArray(photos) ? photos : [];
      if (!list.length) {
        drawer.innerHTML = '<div class="photo-map-drawer-inner"><div class="photo-map-drawer-head">这个位置的照片已经删掉了</div></div>';
        return;
      }
      drawer.innerHTML = `<div class="photo-map-drawer-inner">
        <div class="photo-map-drawer-head">这个位置有 ${list.length} 张<button class="photo-map-close" data-action="photo-map-close" aria-label="关闭">✕</button></div>
        <div class="photo-map-grid">${list.map((p, i) => `
          <button class="photo-map-cell" data-action="photo-map-open" data-index="${i}">
            <img loading="lazy" src="/media/${encodeURIComponent(p.id)}?preview=true" alt="${esc(p.name || '照片')}">
          </button>`).join('')}</div>
      </div>`;
      drawer.dataset.photos = JSON.stringify(list.map((p) => p.id));
    } catch (e) {
      if(revision!==drawerRevision)return;
      drawer.innerHTML = `<div class="photo-map-drawer-inner"><div class="photo-map-drawer-head">取图失败：${esc(e.message || '')}</div></div>`;
    }
  }

  function closeDrawer() {
    drawerRevision++;
    const d = el('photo-map-drawer');
    if (d) { d.hidden = true; d.innerHTML = ''; }
  }

  /** 打开地图视图（相册顶栏「地图」或独立路由 #albums/map 调用）。 */
  async function open(album, showTrips = false) {
    const revision=++mapRevision;
    S.album = album || '';
    S.showTrips = !!showTrips;
    S.fitted = false;
    hideOverlay();
    const host = el('photo-map');
    if (!host) return;
    try {
      await ensureLeaflet();
    } catch (e) {
      if(revision===mapRevision)showOverlay(esc(e.message || '地图组件加载失败'));
      return;
    }
    if(revision!==mapRevision || !host.isConnected)return;
    if (!S.map || S.map.getContainer() !== host) {
      if (S.map) { try { S.map.remove(); } catch {} S.map = null; S.layer = null; S.tripLayer = null; }
      host.innerHTML = '';
      // 用捕获阶段 error 监听替代行内 onerror，遵守主站 CSP script-src 'self'
      host.addEventListener('error', (e) => {
        if (e.target && e.target.tagName === 'IMG' && e.target.closest('.photo-pin-frame')) {
          e.target.classList.add('is-err');
        }
      }, true);
      S.map = L.map(host, {
        center: [34.5, 108.9], zoom: 4,
        zoomControl: true, attributionControl: false,
      });
      L.tileLayer(TILE, { subdomains: '1234', maxZoom: 18 }).addTo(S.map);
      S.map.on('moveend zoomend', () => debounce(fetchClusters));
    }
    requestAnimationFrame(() => {
      if(revision!==mapRevision || !S.map)return;
      S.map.invalidateSize();
      S.lastKey = '';
      loadInitialOverview(revision);
      renderTripsLayer();
    });
  }

  function renderTripsLayer() {
    if (!S.map || typeof L === 'undefined') return;
    if (!S.tripLayer) S.tripLayer = L.layerGroup().addTo(S.map);
    S.tripLayer.clearLayers();
    if (!S.showTrips || typeof recordsOf !== 'function') return;
    recordsOf('trip').forEach((rec) => {
      const stops = (rec.body?.entries || []).filter((e) => e.type === 'stop' && typeof e.lat === 'number' && typeof e.lng === 'number');
      stops.forEach((st) => {
        const marker = L.circleMarker([st.lat, st.lng], {
          radius: 7, color: '#fff', weight: 2, fillColor: '#2ea962', fillOpacity: 0.92,
        }).addTo(S.tripLayer);
        marker.bindPopup(`<strong>${esc(rec.body.title || '旅记')}</strong><br>${esc(st.name || '')}`);
        marker.on('dblclick', () => { if (typeof navigate === 'function') navigate('together', 'trips', rec.id); });
      });
    });
  }

  function close() {
    mapRevision++;
    clearTimeout(S.timer);
    if(S.map)S.map.remove();
    S.map=null;S.layer=null;S.tripLayer=null;
    closeDrawer();
    S.lastKey = '';
    S.fitted = false;
  }

  window.PhotoMap = { open, close, closeDrawer, openDrawer, ensureLeaflet };
})();
