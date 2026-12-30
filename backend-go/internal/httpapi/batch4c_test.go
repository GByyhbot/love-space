package httpapi

import (
	"database/sql"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func TestBatch4CCalendarICSAndBackups(t *testing.T) {
	f := setupFixture(t, false, false)

	bdir := filepath.Join(f.dir, "backups")
	if err := os.MkdirAll(bdir, 0o755); err != nil {
		t.Fatal(err)
	}
	bfile := filepath.Join(bdir, "backup-20261230-010000.zip.enc")
	bdata := []byte("encrypted-backup-payload")
	if err := os.WriteFile(bfile, bdata, 0o600); err != nil {
		t.Fatal(err)
	}
	binfo, _ := os.Stat(bfile)
	healthJSON, _ := json.Marshal(map[string]any{
		"backup-20261230-010000.zip.enc": map[string]any{
			"size":        binfo.Size(),
			"mtime":       binfo.ModTime().UnixNano(),
			"verified_at": 1798560000,
			"replica":     "ok",
			"copied_at":   1798560005,
		},
	})

	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('backup_health_v1', ?)`, string(healthJSON))
	mustExec(`INSERT INTO records VALUES ('mood_c','mood','uA','{"date":"2026-02-17","emoji":"🎉"}',100,100,NULL,100,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_c','post','uA','{"date":"2026-02-17","content":"Spring day"}',101,101,NULL,101,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_ao','post','uA','{"date":"2026-02-17","content":"Hidden","album_only":true}',102,102,NULL,102,NULL)`)
	mustExec(`INSERT INTO records VALUES ('ann_sol','anniversary','uA','{"date":"2024-02-14","title":"情人节","annual":true}',103,103,NULL,103,NULL)`)
	// 2024-02-10 is Lunar 2024-01-01 (Spring Festival) -> in 2026 it falls on 2026-02-17!
	mustExec(`INSERT INTO records VALUES ('ann_lun','anniversary','uA','{"date":"2024-02-10","title":"春节纪念","annual":"lunar"}',104,104,NULL,104,NULL)`)
	mustExec(`INSERT INTO records VALUES ('hab_c','habit','uA','{"title":"喝水"}',105,105,NULL,105,NULL)`)
	mustExec(`INSERT INTO checks VALUES ('hab_c','uA','2026-02-17')`)
	mustExec(`INSERT INTO records VALUES ('wish_c','wish','uA','{"title":"看海","date":"2026-07-01","done":false,"content":"带防晒"}',106,106,NULL,106,NULL)`)
	mustExec(`INSERT INTO records VALUES ('wish_done','wish','uA','{"title":"完成啦","date":"2026-07-02","done":true}',107,107,NULL,107,NULL)`)
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	srv, _ := startTestServer(t, f.dir, false)

	// 1. GET /api/calendar?month=2026-02
	rc, bc := doReq(t, srv, "GET", "/api/calendar?month=2026-02", f.tokenA)
	if rc.StatusCode != 200 {
		t.Fatalf("calendar failed: %d %s", rc.StatusCode, bc)
	}
	calStr := string(bc)
	if !strings.Contains(calStr, `"情人节"`) || !strings.Contains(calStr, `"春节纪念"`) || !strings.Contains(calStr, `"Spring day"`) {
		t.Fatalf("calendar missing expected items: %s", calStr)
	}
	if strings.Contains(calStr, `"Hidden"`) {
		t.Fatalf("calendar must exclude album_only post: %s", calStr)
	}
	var calObj map[string]any
	_ = json.Unmarshal(bc, &calObj)
	days := calObj["days"].(map[string]any)
	if _, ok := days["17"].(map[string]any)["checks"]; !ok {
		t.Fatalf("calendar missing habit check on day 17: %+v", days["17"])
	}

	// 2. GET /api/export/ics
	ri, bi := doReq(t, srv, "GET", "/api/export/ics", f.tokenA)
	if ri.StatusCode != 200 || !strings.Contains(ri.Header.Get("Content-Type"), "text/calendar") {
		t.Fatalf("export/ics failed: %d %s", ri.StatusCode, bi)
	}
	ics := string(bi)
	if !strings.Contains(ics, "RRULE:FREQ=YEARLY") || !strings.Contains(ics, "SUMMARY:春节纪念") || !strings.Contains(ics, "SUMMARY:看海") || strings.Contains(ics, "完成啦") {
		t.Fatalf("export/ics content mismatch:\n%s", ics)
	}

	// 3. GET /api/backups & download
	if r, _ := doReq(t, srv, "GET", "/api/backups", f.tokenB); r.StatusCode != 403 {
		t.Fatalf("non-admin backups list want 403 got %d", r.StatusCode)
	}
	rb, bb := doReq(t, srv, "GET", "/api/backups", f.tokenA)
	if rb.StatusCode != 200 || !strings.Contains(string(bb), `"replica":"ok"`) || !strings.Contains(string(bb), `"encrypted":true`) {
		t.Fatalf("admin backups list mismatch: %d %s", rb.StatusCode, bb)
	}
	if r, _ := doReq(t, srv, "GET", "/api/backups/backup-20261230-010000.zip.enc", f.tokenB); r.StatusCode != 403 {
		t.Fatalf("non-admin backup download want 403 got %d", r.StatusCode)
	}
	if r, _ := doReq(t, srv, "GET", "/api/backups/evil.zip", f.tokenA); r.StatusCode != 403 {
		t.Fatalf("bad backup name want 403 got %d", r.StatusCode)
	}
	if r, _ := doReq(t, srv, "GET", "/api/backups/backup-99999999-000000.zip.enc", f.tokenA); r.StatusCode != 404 {
		t.Fatalf("missing backup want 404 got %d", r.StatusCode)
	}
	rd, bd := doReq(t, srv, "GET", "/api/backups/backup-20261230-010000.zip.enc", f.tokenA)
	if rd.StatusCode != 200 || string(bd) != string(bdata) {
		t.Fatalf("backup download mismatch: %d %q", rd.StatusCode, bd)
	}
}
