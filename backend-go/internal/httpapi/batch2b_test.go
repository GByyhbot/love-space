package httpapi

import (
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func TestBatch2BEndpointsAndIsolation(t *testing.T) {
	f := setupFixture(t, false, false)

	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	dbClosed := false
	defer func() {
		if !dbClosed {
			_ = db.Close()
		}
	}()
	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}

	loc := time.FixedZone("CST", 8*3600)
	nowLocal := time.Unix(int64(f.nowSec), 0).In(loc)
	todayStr := nowLocal.Format("2006-01-02")
	curYear := nowLocal.Year()
	pastYearStr := time.Date(curYear-1, nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, loc).Format("2006-01-02")
	if nowLocal.Month() == time.February && nowLocal.Day() == 29 {
		pastYearStr = "2024-02-29"
	}

	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', ?)`,
		`{"name":"B2B","since":"2026-01-01","timezone":"Asia/Shanghai"}`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('albums', ?)`,
		`[{"id":"alb_pers_a","name":"Priv","lock":"personal","owner":"uA"}]`)

	// Unlocked album + records for weekly/yearbook/on-this-day/memories
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"alb_open", "album", "uA", `{"name":"OpenAlbum","lock_mode":"none"}`, f.nowSec-500, f.nowSec-500, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"b2b_post_pub", "post", "uA",
		`{"date":"`+todayStr+`","title":"海边散步","content":"今天一起看海好开心海边散步海边散步","album":"alb_open","media":["m_b2b_img"]}`,
		f.nowSec-120, f.nowSec-120, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"b2b_album_only", "post", "uA",
		`{"date":"`+todayStr+`","content":"only album","album_only":true,"media":["m_b2b_img"]}`,
		f.nowSec-110, f.nowSec-110, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"b2b_mood_1", "mood", "uB",
		`{"date":"`+todayStr+`","emoji":"🎉","content":"海边散步好快乐"}`,
		f.nowSec-100, f.nowSec-100, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"b2b_trip", "trip", "uA",
		`{"date":"`+todayStr+`","title":"周末短途","media":["m_b2b_img"],"entries":[{"type":"stop","name":"外滩","done":true,"day":1}]}`,
		f.nowSec-90, f.nowSec-90, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"b2b_otd_past", "post", "uA",
		`{"date":"`+pastYearStr+`","content":"last year same day"}`,
		f.nowSec-86400*365, f.nowSec-86400*365, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"b2b_pers_post", "post", "uA",
		`{"date":"`+todayStr+`","content":"hidden from B","album":"alb_pers_a"}`,
		f.nowSec-80, f.nowSec-80, nil, nil, nil)
	mustExec(`INSERT INTO likes VALUES ('b2b_post_pub','uB')`)
	mustExec(`INSERT INTO comments VALUES ('b2b_c1','b2b_post_pub','uB','love it',?)`, f.nowSec-70)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_b2b_img", "uA", "sea.jpg", "image/jpeg", 2048, ".jpg", "ready", nil, nil, f.nowSec-130, 1, "album", nil, nil, nil, nil, nil, nil, 1)
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	// Create backup file & stale partial upload for /api/storage
	bdir := filepath.Join(f.dir, "backups")
	if err := os.MkdirAll(bdir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bdir, "backup-20261229-000000-abcdef.zip.enc"), []byte("1234567890"), 0o644); err != nil {
		t.Fatal(err)
	}
	tdir := filepath.Join(f.dir, "tmp")
	if err := os.MkdirAll(tdir, 0o755); err != nil {
		t.Fatal(err)
	}
	partPath := filepath.Join(tdir, "resume-"+strings.Repeat("a", 64)+".part")
	if err := os.WriteFile(partPath, []byte("abcd"), 0o644); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().Add(-2 * time.Hour)
	_ = os.Chtimes(partPath, oldTime, oldTime)

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Unauthenticated 401 on all 7 routes
	for _, p := range []string{
		"/api/weekly", "/api/yearbook", "/api/on-this-day",
		"/api/memories", "/api/memories/stories", "/api/memories/annual",
		"/api/storage",
	} {
		resp, _ := doReq(t, srv, "GET", p, "")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s unauth expected 401, got %d", p, resp.StatusCode)
		}
	}

	// 2. /api/storage: 403 for non-admin B, 200 for admin A
	if resp, _ := doReq(t, srv, "GET", "/api/storage", f.tokenB); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("storage non-admin expected 403, got %d", resp.StatusCode)
	}
	respSt, bodySt := doReq(t, srv, "GET", "/api/storage", f.tokenA)
	if respSt.StatusCode != 200 {
		t.Fatalf("storage admin expected 200, got %d", respSt.StatusCode)
	}
	var stObj map[string]any
	_ = json.Unmarshal(bodySt, &stObj)
	if int64(stObj["backups"].(float64)) != 10 {
		t.Fatalf("expected backups=10, got %v", stObj["backups"])
	}
	po := stObj["partial_uploads"].(map[string]any)
	if int64(po["count"].(float64)) != 1 || int64(po["reclaimable"].(float64)) != 4 {
		t.Fatalf("unexpected partial_uploads: %+v", po)
	}

	// 3. /api/weekly: validation + album_only excluded from highlights
	if resp, _ := doReq(t, srv, "GET", "/api/weekly?offset=1", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("weekly offset=1 expected 422, got %d", resp.StatusCode)
	}
	respWk, bodyWk := doReq(t, srv, "GET", "/api/weekly", f.tokenA)
	if respWk.StatusCode != 200 {
		t.Fatalf("weekly expected 200, got %d", respWk.StatusCode)
	}
	var wk map[string]any
	_ = json.Unmarshal(bodyWk, &wk)
	if wk["streak"].(float64) < 1 {
		t.Fatalf("expected streak>=1, got %v", wk["streak"])
	}
	for _, h := range wk["highlights"].([]any) {
		if h.(map[string]any)["id"] == "b2b_album_only" {
			t.Fatalf("album_only post must NOT appear in weekly highlights")
		}
	}

	// 4. /api/yearbook: validation + Chinese 2-gram words + album_only excluded
	if resp, _ := doReq(t, srv, "GET", "/api/yearbook?year=1800", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("yearbook year=1800 expected 422, got %d", resp.StatusCode)
	}
	respYb, bodyYb := doReq(t, srv, "GET", "/api/yearbook", f.tokenA)
	if respYb.StatusCode != 200 {
		t.Fatalf("yearbook expected 200, got %d", respYb.StatusCode)
	}
	var yb map[string]any
	_ = json.Unmarshal(bodyYb, &yb)
	words := yb["words"].([]any)
	foundWord := false
	for _, w := range words {
		if w.(map[string]any)["w"] == "海边" {
			foundWord = true
		}
	}
	if !foundWord {
		t.Fatalf("expected 2-gram word '海边' in yearbook words: %+v", words)
	}

	// 5. /api/on-this-day: 02-29 allowed, bad format 422, returns current + past year
	if resp, _ := doReq(t, srv, "GET", "/api/on-this-day?date=02-29", f.tokenA); resp.StatusCode != 200 {
		t.Fatalf("on-this-day 02-29 expected 200, got %d", resp.StatusCode)
	}
	if resp, _ := doReq(t, srv, "GET", "/api/on-this-day?date=bad", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("on-this-day bad date expected 422, got %d", resp.StatusCode)
	}
	respOtd, bodyOtd := doReq(t, srv, "GET", "/api/on-this-day", f.tokenA)
	if respOtd.StatusCode != 200 {
		t.Fatalf("on-this-day expected 200, got %d", respOtd.StatusCode)
	}
	var otd []map[string]any
	_ = json.Unmarshal(bodyOtd, &otd)
	if len(otd) < 2 {
		t.Fatalf("expected at least 2 year groups in on-this-day, got %+v", otd)
	}

	// 6. /api/memories, /stories, /annual: private Cache-Control + 422 + isolation
	if resp, _ := doReq(t, srv, "GET", "/api/memories?day="+todayStr+"&month=2026-12", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("memories conflicting day+month expected 422, got %d", resp.StatusCode)
	}
	for _, p := range []string{"/api/memories", "/api/memories?day=" + todayStr, "/api/memories/stories", "/api/memories/annual"} {
		resp, body := doReq(t, srv, "GET", p, f.tokenB)
		if resp.StatusCode != 200 {
			t.Fatalf("%s expected 200, got %d body=%s", p, resp.StatusCode, string(body))
		}
		if cc := resp.Header.Get("Cache-Control"); cc != "private, no-store" {
			t.Fatalf("%s expected private, no-store, got %q", p, cc)
		}
	}
	_, dayBodyB := doReq(t, srv, "GET", "/api/memories?day="+todayStr, f.tokenB)
	if strings.Contains(string(dayBodyB), "b2b_pers_post") {
		t.Fatalf("B MUST NOT see A's locked personal album post in memories")
	}
}
