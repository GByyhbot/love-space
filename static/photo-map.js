/* 2.9.2 照片地图（规格 §3.3，W1 定案：同源托管 Leaflet + 高德 GCJ-02 栅格瓦片，零新 Key、不改 CSP）。
 *
 * 约定：
 * · 坐标一律 GCJ-02——服务端 /api/photos/map 已转好（响应带 coord_sys），前端**零二次转换**；
 * · 无 GPS 的照片永不上图（服务端已过滤），前端不做任何「用轨迹/上传位置补点」的动作；
 * · 视野变化 moveend/zoomend 防抖 250ms 再请求；
 * · 点簇开照片抽屉，点图复用现有 photoModal 查看器，关闭回地图不丢视野。
 */
(function () {
  'use strict';

  const TILE = 'https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x={x}&y={y}&z={z}';
  const DEBOUNCE_MS = 250;

  const S = {
    map: null,
    layer: null,
    timer: 0,
    album: '',
    lastKey: '',
    total: 0,
  };

  function el(id) { return document.getElementById(id); }

  function debounce(fn) {
    clearTimeout(S.timer);
    S.timer = setTimeout(fn, DEBOUNCE_MS);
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

  async function fetchClusters() {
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
      S.total = data.total_with_gps || 0;
      render(data.clusters || []);
      const cnt = el('photo-map-count');
      if (cnt) cnt.textContent = S.total ? `${S.total} 张带位置的照片` : '';
    } catch (e) {
      const box = el('photo-map');
      if (box) box.innerHTML = `<div class="photo-map-empty">照片位置没拉下来：${esc(e.message || '请稍后重试')}</div>`;
    }
  }

  function render(clusters) {
    if (!S.layer) S.layer = L.layerGroup().addTo(S.map);
    S.layer.clearLayers();
    if (!clusters.length) {
      if (!S.total) {
        const box = el('photo-map');
        if (box) {
          box.innerHTML = '<div class="photo-map-empty"><strong>还没有带拍摄位置的照片</strong>'
            + '<span>这里只用照片自身 EXIF 里的位置，不用定位轨迹代替。用「原图（保留位置）」上传相机照片，就会出现在地图上。</span></div>';
        }
      }
      return;
    }
    clusters.forEach((c) => {
      const icon = L.divIcon({
        className: 'photo-cluster',
        html: `<span class="photo-cluster-badge">${c.count > 99 ? '99+' : c.count}</span>`,
        iconSize: [40, 40], iconAnchor: [20, 20],
      });
      L.marker([c.lat, c.lng], { icon })
        .addTo(S.layer)
        .on('click', () => openDrawer(c));
    });
  }

  /** 簇照片抽屉：拿到 by-ids 后按拍摄时间新→旧铺网格。 */
  async function openDrawer(cluster) {
    const drawer = el('photo-map-drawer');
    if (!drawer) return;
    drawer.hidden = false;
    drawer.innerHTML = '<div class="photo-map-drawer-inner"><div class="photo-map-drawer-head">正在取图…</div></div>';
    try {
      const photos = await post('/photos/by-ids', { ids: cluster.photo_ids || [] });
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
      drawer.innerHTML = `<div class="photo-map-drawer-inner"><div class="photo-map-drawer-head">取图失败：${esc(e.message || '')}</div></div>`;
    }
  }

  function closeDrawer() {
    const d = el('photo-map-drawer');
    if (d) { d.hidden = true; d.innerHTML = ''; }
  }

  /** 打开地图视图（相册顶栏「地图」入口调用）。 */
  async function open(album) {
    S.album = album || '';
    const host = el('photo-map');
    if (!host) return;
    host.innerHTML = '';
    if (!S.map) {
      S.map = L.map(host, {
        center: [34.5, 108.9], zoom: 4,
        zoomControl: true, attributionControl: false,
      });
      L.tileLayer(TILE, { subdomains: '1234', maxZoom: 18 }).addTo(S.map);
      S.map.on('moveend zoomend', () => debounce(fetchClusters));
    }
    // 容器从 hidden 变可见后 Leaflet 必须重算尺寸，否则瓦片错位
    requestAnimationFrame(() => {
      S.map.invalidateSize();
      S.lastKey = '';
      fetchClusters();
    });
  }

  function close() {
    closeDrawer();
    S.lastKey = '';
  }

  window.PhotoMap = { open, close, closeDrawer, openDrawer };
})();
