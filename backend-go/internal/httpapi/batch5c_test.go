package httpapi

import (
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func TestBatch5CTrackStatusShellAndASR(t *testing.T) {
	f := setupFixture(t, false, false)

	staticDir := filepath.Join(f.dir, "static_test")
	if err := os.MkdirAll(staticDir, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(staticDir, "index.html"), []byte("<!doctype html><title>Love</title>"), 0o644)
	_ = os.WriteFile(filepath.Join(staticDir, "manifest.webmanifest"), []byte(`{"name":"Love"}`), 0o644)
	_ = os.WriteFile(filepath.Join(staticDir, "apk-notes.txt"), []byte("v3 test notes"), 0o644)
	t.Setenv("STATIC_DIR", staticDir)
	t.Setenv("LOVE_APK_VERSION", "3.9.0")
	t.Setenv("LOVE_VERSION", "3.9.0")

	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}
	mustExec(`CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value TEXT NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_home(user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL, radius REAL, enabled INTEGER NOT NULL DEFAULT 1, inside INTEGER, updated REAL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_places(id TEXT PRIMARY KEY, name TEXT NOT NULL, lat REAL NOT NULL, lng REAL NOT NULL, radius REAL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_location_points(id INTEGER PRIMARY KEY AUTOINCREMENT, user TEXT NOT NULL, ts REAL NOT NULL, lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL, place_name TEXT, trigger TEXT, src TEXT)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_location_latest(user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL, battery INTEGER, charging INTEGER, net TEXT, wifi TEXT, place_name TEXT, updated REAL NOT NULL)`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('last_backup', '1771300000')`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('last_backup_manual', '1771305000')`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('peer_map_places:uA', '{"home":{"lat":31.2304,"lng":121.4737}}')`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('peer_settings:uA', '{"track":true,"policy":{"location_level":"exact"}}')`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('peer_settings:uB', '{"track":true,"policy":{"location_level":"street"}}')`)

	// 2026-02-17 09:00:00 UTC+8 = 1771290000
	base := 1771290000.0
	mustExec(`INSERT INTO peer_location_points(user,ts,lat,lng,acc,speed,place_name,trigger,src) VALUES ('uA',?,31.2304,121.4737,10,0,'','','native')`, base)
	mustExec(`INSERT INTO peer_location_points(user,ts,lat,lng,acc,speed,place_name,trigger,src) VALUES ('uA',?,31.23041,121.47371,10,0,'','','native')`, base+180)
	mustExec(`INSERT INTO peer_location_points(user,ts,lat,lng,acc,speed,place_name,trigger,src) VALUES ('uA',?,31.23042,121.47372,10,0,'','','native')`, base+360)
	mustExec(`INSERT INTO peer_location_points(user,ts,lat,lng,acc,speed,place_name,trigger,src) VALUES ('uA',?,31.2320,121.4750,10,1.5,'','','native')`, base+420)
	mustExec(`INSERT INTO peer_location_latest(user,lat,lng,place_name,updated) VALUES ('uA',31.2320,121.4750,'外滩',?)`, base+420)

	mustExec(`INSERT INTO peer_location_points(user,ts,lat,lng,acc,speed,place_name,trigger,src) VALUES ('uB',?,31.2304,121.4737,10,0,'','','native')`, base)
	mustExec(`INSERT INTO peer_location_points(user,ts,lat,lng,acc,speed,place_name,trigger,src) VALUES ('uB',?,31.2304,121.4737,10,0,'','','native')`, base+400)
	mustExec(`INSERT INTO peer_location_latest(user,lat,lng,place_name,updated) VALUES ('uB',31.2304,121.4737,'',?)`, base+400)

	srv, _ := startTestServer(t, f.dir, false)

	// 1. GET /api/status (public)
	rs, bs := doReqWithHeaders(t, srv, "GET", "/api/status", "", nil, nil)
	if rs.StatusCode != 200 {
		t.Fatalf("status failed: %d %s", rs.StatusCode, bs)
	}
	var stObj map[string]any
	_ = json.Unmarshal(bs, &stObj)
	if stObj["initialized"] != true || stObj["paired"] != true || stObj["apk_notes"] != "v3 test notes" {
		t.Fatalf("unexpected /api/status: %+v", stObj)
	}
	if stObj["last_backup"] == nil || stObj["last_backup_manual"] == nil {
		t.Fatalf("missing backup anchors in /api/status: %+v", stObj)
	}

	// 2. GET /, /manifest.webmanifest, /apk/download
	ri, bi := doReqWithHeaders(t, srv, "GET", "/", "", nil, nil)
	if ri.StatusCode != 200 || !strings.Contains(string(bi), "<title>Love</title>") {
		t.Fatalf("index failed: %d %s", ri.StatusCode, bi)
	}
	rm, bm := doReqWithHeaders(t, srv, "GET", "/manifest.webmanifest", "", nil, nil)
	if rm.StatusCode != 200 || !strings.Contains(rm.Header.Get("Content-Type"), "manifest+json") || !strings.Contains(string(bm), `"Love"`) {
		t.Fatalf("manifest failed: %d %s", rm.StatusCode, bm)
	}
	noRedirClient := &http.Client{CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	req, _ := http.NewRequest("GET", srv.URL+"/apk/download", nil)
	ra, err := noRedirClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = ra.Body.Close()
	if ra.StatusCode != 302 || !strings.Contains(ra.Header.Get("Location"), "app-v3.9.0") {
		t.Fatalf("apk/download expected 302 to GitHub app-v3.9.0, got %d %q", ra.StatusCode, ra.Header.Get("Location"))
	}

	// 3. GET /api/peer/track
	if r, _ := doReqWithHeaders(t, srv, "GET", "/api/peer/track?date=2026-02-17", "", nil, nil); r.StatusCode != 401 {
		t.Fatalf("peer/track unauth expected 401, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "GET", "/api/peer/track?date=bad", f.tokenA, nil, nil); r.StatusCode != 422 {
		t.Fatalf("peer/track bad date expected 422, got %d", r.StatusCode)
	}
	rt, bt := doReqWithHeaders(t, srv, "GET", "/api/peer/track?date=2026-02-17", f.tokenA, nil, nil)
	if rt.StatusCode != 200 {
		t.Fatalf("peer/track failed: %d %s", rt.StatusCode, bt)
	}
	var tr map[string]any
	_ = json.Unmarshal(bt, &tr)
	mine := tr["mine"].(map[string]any)
	peer := tr["peer"].(map[string]any)
	if mine["level"] != "exact" || len(mine["points"].([]any)) != 4 || len(mine["stays"].([]any)) != 1 {
		t.Fatalf("unexpected mine track: %+v", mine)
	}
	if mine["stays"].([]any)[0].(map[string]any)["place_name"] != "家" {
		t.Fatalf("expected stay labeled 家, got %+v", mine["stays"])
	}
	if peer["level"] != "street" || len(peer["points"].([]any)) != 0 || peer["distance_m"] != nil {
		t.Fatalf("street mode leaked points or distance: %+v", peer)
	}

	// 4. POST /api/asr (unauth 401, missing input 422, model not ready 503)
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/asr", "", []byte(`{}`), nil); r.StatusCode != 401 {
		t.Fatalf("asr unauth expected 401, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/asr", f.tokenA, []byte(`{}`), nil); r.StatusCode != 422 {
		t.Fatalf("asr empty expected 422, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/asr", f.tokenA, []byte(`{"media_id":"m1"}`), nil); r.StatusCode != 503 {
		t.Fatalf("asr missing model expected 503, got %d", r.StatusCode)
	}
}
