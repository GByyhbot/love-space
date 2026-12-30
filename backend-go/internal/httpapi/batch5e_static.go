package httpapi

import (
	"net/http"
	"os"
	"path"
	"path/filepath"
	"strings"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func poseGalleryDir() string {
	if v := strings.TrimSpace(os.Getenv("POSE_GALLERY_DIR")); v != "" {
		return v
	}
	return "/srv/pose-gallery"
}

// Exact port of _POSE_AI_BOOT from app/main.py:1007-1208.
const poseAIBootScript = `<script>
(function () {
  var CFG_KEY = 'pose_atlas_api_config_v3', CFG_API = '/api/pose-ai/config', CFG_STAMP = CFG_KEY + '_nas_saved';
  var HIS_KEY = 'pose_atlas_history_v3', HIS_API = '/api/pose-ai/history', HIS_STAMP = HIS_KEY + '_nas_saved';
  var DB_NAME = 'pose_atlas_studio_db', DB_STORE = 'kv_store', LIMIT = 30;
  var HEADERS = { 'Content-Type': 'application/json', 'X-Love-Space': '1' };

  function ls(k) { try { return localStorage.getItem(k); } catch (e) { return null; } }
  function lsSet(k, v) { try { localStorage.setItem(k, v); return true; } catch (e) { return false; } }
  function stamp(k) { return Number(ls(k)) || 0; }
  function getJSON(url) {
    try {
      var xhr = new XMLHttpRequest();
      xhr.open('GET', url, false);
      xhr.send(null);
      if (xhr.status === 200) return JSON.parse(xhr.responseText || '{}');
    } catch (e) {}
    return null;
  }
  function putP(url, body) {
    try {
      return fetch(url, { method: 'PUT', headers: HEADERS, body: JSON.stringify(body) });
    } catch (e) { return Promise.reject(e); }
  }

  /* ---------- 1. 合成台 provider 配置（含 API Key） ---------- */
  var remote = getJSON(CFG_API) || {}, cfgRemote = remote.config || null;
  var cfgSaved = Number(remote.saved) || 0, cfgLocal = null;
  try { cfgLocal = JSON.parse(ls(CFG_KEY) || 'null'); } catch (e) {}
  function pushConfig(cfg) {
    var at = Date.now();
    putP(CFG_API, { config: cfg }).then(function (r) {
      if (r && r.ok) lsSet(CFG_STAMP, String(at));
    }).catch(function () {});
  }
  if (cfgRemote && (!cfgLocal || cfgSaved > stamp(CFG_STAMP))) {
    if (lsSet(CFG_KEY, JSON.stringify(cfgRemote))) lsSet(CFG_STAMP, String(cfgSaved));
  } else if (cfgLocal) {
    pushConfig(cfgLocal);
  }

  /* ---------- 2. 生成记录 ----------
     上游把记录写 IndexedDB，imageUrl 常是 data:base64 的整张图（1-4MB/张），30 条上百 MB，
     配额一崩记录就没了。这里把图转存到本站 /media 换成短 URL，再整份同步到 NAS。 */
  var ours = false, slim = {}, tried = {};

  function keyOf(it) { return String((it && (it.id || it.createdAt)) || ''); }
  function isHosted(u) { return typeof u === 'string' && u.indexOf('/media/') === 0; }
  function sameDb(store) {
    try { return !!(store.transaction && store.transaction.db && store.transaction.db.name === DB_NAME); }
    catch (e) { return false; }
  }

  function openDb(cb) {
    try {
      var req = indexedDB.open(DB_NAME, 1);
      req.onupgradeneeded = function () {
        var db = req.result;
        if (db.objectStoreNames && !db.objectStoreNames.contains(DB_STORE)) db.createObjectStore(DB_STORE);
      };
      req.onsuccess = function () { cb(req.result); };
      req.onerror = function () { cb(null); };
      req.onblocked = function () { cb(null); };
    } catch (e) { cb(null); }
  }
  function dbPut(list) {
    openDb(function (db) {
      if (!db) return;
      try {
        ours = true;
        db.transaction(DB_STORE, 'readwrite').objectStore(DB_STORE).put(list, HIS_KEY);
      } catch (e) {}
      ours = false;
    });
  }

  function uploadOne(it) {
    var k = keyOf(it), url = it && it.imageUrl;
    if (!url || isHosted(url) || tried[k]) return Promise.resolve();
    tried[k] = 1;
    return fetch(url).then(function (r) {
      if (!r.ok && r.status !== 0) throw 0;
      return r.blob();
    }).then(function (blob) {
      if (!blob || !blob.size) throw 0;
      var fd = new FormData();
      fd.append('file', blob, 'pose-' + (it.id || 'x') + '.png');
      return fetch('/api/media', { method: 'POST', headers: { 'X-Love-Space': '1' }, body: fd });
    }).then(function (r) { return r.json(); }).then(function (j) {
      if (!j || !j.id) throw 0;
      var copy = {}, key;
      for (key in it) { if (Object.prototype.hasOwnProperty.call(it, key)) copy[key] = it[key]; }
      copy.imageUrl = '/media/' + j.id + '?preview=true';
      slim[k] = copy;
    }).catch(function () {});
  }

  var pending = null, running = false;
  function pushHistory(list) {
    pending = Array.isArray(list) ? list : [];
    if (!running) flush();
  }
  function flush() {
    if (!pending) { running = false; return; }
    var list = pending;
    pending = null;
    running = true;
    var seq = Promise.resolve(), i;
    for (i = 0; i < list.length; i++) {
      (function (it) { seq = seq.then(function () { return uploadOne(it); }); })(list[i]);
    }
    seq.then(function () {
      var out = [];
      for (var j = 0; j < list.length; j++) out.push(slim[keyOf(list[j])] || list[j]);
      return putP(HIS_API, { items: out }).then(function (r) {
        if (r && r.ok) {
          lsSet(HIS_STAMP, String(Date.now()));
          /* 顺手把本地那份换成瘦记录：base64 不进 localStorage / IndexedDB */
          var text = JSON.stringify(out);
          if (text.length < 4 * 1024 * 1024) { lsSet(HIS_KEY, text); dbPut(out); }
        }
      });
    }).catch(function () {}).then(flush);
  }

  var hisRemote = getJSON(HIS_API) || {};
  var remItems = Array.isArray(hisRemote.items) ? hisRemote.items : [];
  var remSaved = Number(hisRemote.saved) || 0, locItems = [];
  try { locItems = JSON.parse(ls(HIS_KEY) || '[]'); } catch (e) {}
  if (!Array.isArray(locItems)) locItems = [];

  var merged = [], i, it, k, seen = {}, cleared = false;
  if (remSaved > stamp(HIS_STAMP) && !remItems.length) {
    /* 空 + 时间戳更新 = 另一台设备清空过，本地跟着清，否则并集会把删掉的又拉回来 */
    cleared = true;
  } else {
    var all = locItems.concat(remItems);
    for (i = 0; i < all.length; i++) {
      it = all[i];
      if (!it || typeof it !== 'object') continue;
      k = keyOf(it);
      if (!k || seen[k]) continue;
      seen[k] = 1;
      merged.push(it);
    }
    merged.sort(function (a, b) { return (b.createdAt || 0) - (a.createdAt || 0); });
    merged = merged.slice(0, LIMIT);
  }
  var newText = JSON.stringify(merged);
  if (JSON.stringify(locItems) !== newText) lsSet(HIS_KEY, newText);
  /* 两个来源都空时（多半是 localStorage 曾经写爆）不要拿空数组去覆盖 IndexedDB，
     那可能是唯一还留着记录的地方；只有明确「别处清空过」才真清。 */
  if (merged.length || cleared) dbPut(merged);
  var remKeys = {}, needPush = false;
  for (i = 0; i < remItems.length; i++) remKeys[keyOf(remItems[i])] = 1;
  for (i = 0; i < merged.length; i++) {
    if (!remKeys[keyOf(merged[i])]) needPush = true;
    if (merged[i].imageUrl && !isHosted(merged[i].imageUrl)) needPush = true;
  }
  if (needPush) pushHistory(merged);

  /* ---------- 3. 把这个 App 自己的两个键接住 ---------- */
  var rawSet = Storage.prototype.setItem;
  Storage.prototype.setItem = function (k, v) {
    var out = rawSet.apply(this, arguments);
    if (this === localStorage && k === CFG_KEY) {
      try { pushConfig(JSON.parse(v)); } catch (e) {}
    }
    return out;
  };
  var rawDel = Storage.prototype.removeItem;
  Storage.prototype.removeItem = function (k) {
    var out = rawDel.apply(this, arguments);
    if (this === localStorage && k === HIS_KEY) pushHistory([]);
    return out;
  };
  try {
    var rawPut = IDBObjectStore.prototype.put;
    IDBObjectStore.prototype.put = function (value, key) {
      var args = arguments;
      try {
        if (!ours && args.length > 1 && key === HIS_KEY && this.name === DB_STORE &&
            sameDb(this) && Array.isArray(value)) {
          pushHistory(value);
          var out = [], swapped = false;
          for (var j = 0; j < value.length; j++) {
            var c = slim[keyOf(value[j])];
            if (c) swapped = true;
            out.push(c || value[j]);
          }
          return swapped ? rawPut.call(this, out, key) : rawPut.apply(this, args);
        }
      } catch (e) {}
      return rawPut.apply(this, args);
    };
  } catch (e) {}
})();
</script>`

func injectPoseAIBoot(html string) string {
	if strings.Contains(html, "</head>") {
		return strings.Replace(html, "</head>", poseAIBootScript+"</head>", 1)
	}
	return poseAIBootScript + html
}

func resolveSafeStaticFile(baseDir, relPath string) (string, bool) {
	if strings.Contains(relPath, "\\") || strings.ContainsRune(relPath, 0) {
		return "", false
	}
	cleanRel := strings.TrimPrefix(path.Clean("/"+relPath), "/")
	if cleanRel == "" || cleanRel == "." || strings.HasPrefix(cleanRel, "..") {
		return "", false
	}
	absBase, err := filepath.Abs(baseDir)
	if err != nil {
		return "", false
	}
	absTarget, err := filepath.Abs(filepath.Join(absBase, filepath.FromSlash(cleanRel)))
	if err != nil {
		return "", false
	}
	rel, err := filepath.Rel(absBase, absTarget)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
		return "", false
	}
	info, err := os.Stat(absTarget)
	if err != nil || !info.Mode().IsRegular() {
		return "", false
	}
	return absTarget, true
}

func serveStaticFromDir(w http.ResponseWriter, r *http.Request, baseDir, relPath string) {
	target, ok := resolveSafeStaticFile(baseDir, relPath)
	if !ok {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
		return
	}
	f, err := os.Open(target)
	if err != nil {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
		return
	}
	// Use ServeContent instead of ServeFile so paths ending in /index.html return 200 directly (no 301 to ./).
	http.ServeContent(w, r, info.Name(), info.ModTime(), f)
}

func (s *Server) handleStaticFile(w http.ResponseWriter, r *http.Request) {
	serveStaticFromDir(w, r, service.StaticDir(), chi.URLParam(r, "*"))
}

func (s *Server) servePoseShell(w http.ResponseWriter, baseDir string) {
	raw, err := os.ReadFile(filepath.Join(baseDir, "index.html"))
	if err != nil {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(injectPoseAIBoot(string(raw))))
}

func (s *Server) handlePoseGallery(w http.ResponseWriter, r *http.Request) {
	baseDir := poseGalleryDir()
	info, err := os.Stat(baseDir)
	if err != nil || !info.IsDir() {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
		return
	}
	rel := strings.TrimPrefix(chi.URLParam(r, "*"), "/")
	if rel == "" || rel == "index.html" {
		s.servePoseShell(w, baseDir)
		return
	}
	if target, ok := resolveSafeStaticFile(baseDir, rel); ok {
		if strings.HasSuffix(target, string(os.PathSeparator)+"index.html") {
			s.servePoseShell(w, baseDir)
			return
		}
		http.ServeFile(w, r, target)
		return
	}
	// SPA deep-link fallback when leaf has no file extension (e.g. /pose-gallery/poses).
	// Still reject raw traversal attempts.
	if strings.Contains(rel, "..") || strings.Contains(rel, "\\") {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
		return
	}
	leaf := path.Base(rel)
	if !strings.Contains(leaf, ".") {
		s.servePoseShell(w, baseDir)
		return
	}
	writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
}

func (s *Server) handlePoseSubdir(sub string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		baseDir := filepath.Join(poseGalleryDir(), sub)
		serveStaticFromDir(w, r, baseDir, chi.URLParam(r, "*"))
	}
}
