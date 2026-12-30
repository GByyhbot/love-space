package httpapi

import (
	"archive/zip"
	"bytes"
	"database/sql"
	"encoding/json"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func postMultipartFile(t *testing.T, srv *httptest.Server, path, token, field, fname string, content []byte, extra map[string]string) (*http.Response, []byte) {
	t.Helper()
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	fw, err := mw.CreateFormFile(field, fname)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fw.Write(content); err != nil {
		t.Fatal(err)
	}
	for k, v := range extra {
		if err := mw.WriteField(k, v); err != nil {
			t.Fatal(err)
		}
	}
	_ = mw.Close()
	req, err := http.NewRequest(http.MethodPost, srv.URL+path, &buf)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Love-Space", "1")
	req.Header.Set("Content-Type", mw.FormDataContentType())
	if token != "" {
		req.Header.Set("Cookie", "love_session="+token)
	}
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return resp, data
}

func TestBatch5BImportsBackupAndMusicDrop(t *testing.T) {
	f := setupFixture(t, true, false)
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
	mustExec(`CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS imports(id TEXT PRIMARY KEY, platform TEXT NOT NULL, title TEXT NOT NULL, author TEXT NOT NULL, participants TEXT NOT NULL, me TEXT NOT NULL, count INTEGER NOT NULL, start_at REAL, end_at REAL, created REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS import_messages(id INTEGER PRIMARY KEY AUTOINCREMENT, import_id TEXT NOT NULL, sender TEXT NOT NULL, content TEXT NOT NULL, kind TEXT NOT NULL, sent_at REAL, day TEXT NOT NULL, mine INTEGER NOT NULL DEFAULT 0, media_id TEXT NOT NULL DEFAULT '')`)
	_, _ = db.Exec(`ALTER TABLE media ADD COLUMN music_file TEXT`)
	mustExec(`DELETE FROM media`) // clean fixture media rows that have no disk files

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Auth 401 on all 4 routes
	for _, p := range []string{"/api/imports/preview", "/api/imports", "/api/backups", "/api/music-drop/scan"} {
		r, _ := doReqWithHeaders(t, srv, "POST", p, "", []byte(`{}`), nil)
		if r.StatusCode != 401 {
			t.Fatalf("%s unauth expected 401, got %d", p, r.StatusCode)
		}
	}

	// 2. Imports preview & create (WeChat TXT + ZIP with PNG)
	txt := []byte("消息对象：小可爱\n2026-02-17 10:00:00 Alice\n早安呀\n今天天气不错\n\n2026-02-17 10:01:00 Bob\n早安！\n")
	rp, bp := postMultipartFile(t, srv, "/api/imports/preview", f.tokenA, "file", "chat.txt", txt, nil)
	if rp.StatusCode != 200 {
		t.Fatalf("imports preview txt failed: %d %s", rp.StatusCode, bp)
	}
	var pv map[string]any
	_ = json.Unmarshal(bp, &pv)
	if pv["count"] != float64(2) || pv["title_hint"] != "小可爱" {
		t.Fatalf("unexpected preview: %+v", pv)
	}

	// Empty file -> 422
	re, _ := postMultipartFile(t, srv, "/api/imports/preview", f.tokenA, "file", "empty.txt", nil, nil)
	if re.StatusCode != 422 {
		t.Fatalf("empty import expected 422, got %d", re.StatusCode)
	}

	// ZIP containing chat.txt + pic1.png
	pngBytes := []byte("\x89PNG\r\n\x1a\nFAKEPNGDATA")
	var zbuf bytes.Buffer
	zw := zip.NewWriter(&zbuf)
	if w, err := zw.Create("chat.txt"); err == nil {
		_, _ = w.Write([]byte("2026-02-17 12:00:00 Alice\n看这个 pic1.png\n"))
	}
	if w, err := zw.Create("images/pic1.png"); err == nil {
		_, _ = w.Write(pngBytes)
	}
	_ = zw.Close()

	ri, bi := postMultipartFile(t, srv, "/api/imports", f.tokenA, "file", "export.zip", zbuf.Bytes(), map[string]string{
		"platform": "auto",
		"me":       "Alice",
	})
	if ri.StatusCode != 200 {
		t.Fatalf("imports create zip failed: %d %s", ri.StatusCode, bi)
	}
	var impResp map[string]any
	_ = json.Unmarshal(bi, &impResp)
	if impResp["count"] != float64(1) || impResp["media_count"] != float64(1) {
		t.Fatalf("unexpected import create resp: %+v", impResp)
	}

	// Bad platform -> 422
	rb, _ := postMultipartFile(t, srv, "/api/imports", f.tokenA, "file", "chat.txt", txt, map[string]string{"platform": "telegram"})
	if rb.StatusCode != 422 {
		t.Fatalf("bad platform expected 422, got %d", rb.StatusCode)
	}

	// 3. Manual Backup: non-admin 403, missing password 503, admin with password 200
	r403, _ := doReqWithHeaders(t, srv, "POST", "/api/backups", f.tokenB, []byte(`{}`), nil)
	if r403.StatusCode != 403 {
		t.Fatalf("backup non-admin expected 403, got %d", r403.StatusCode)
	}
	t.Setenv("BACKUP_PASSWORD", "")
	r503, _ := doReqWithHeaders(t, srv, "POST", "/api/backups", f.tokenA, []byte(`{}`), nil)
	if r503.StatusCode != 503 {
		t.Fatalf("backup missing password expected 503, got %d", r503.StatusCode)
	}
	t.Setenv("BACKUP_PASSWORD", "strong-test-pass-5b")
	rbk, bbk := doReqWithHeaders(t, srv, "POST", "/api/backups", f.tokenA, []byte(`{}`), nil)
	if rbk.StatusCode != 200 {
		t.Fatalf("backup create failed: %d %s", rbk.StatusCode, bbk)
	}
	var bkResp map[string]any
	_ = json.Unmarshal(bbk, &bkResp)
	bname, _ := bkResp["name"].(string)
	if !strings.HasPrefix(bname, "backup-") || !strings.HasSuffix(bname, ".zip.enc") {
		t.Fatalf("unexpected backup name: %q", bname)
	}
	if _, err := os.Stat(filepath.Join(f.dir, "backups", bname)); err != nil {
		t.Fatalf("backup file missing: %v", err)
	}
	var manualAnchor string
	if err := db.QueryRow(`SELECT value FROM settings WHERE key='last_backup_manual'`).Scan(&manualAnchor); err != nil || manualAnchor == "" {
		t.Fatalf("last_backup_manual not set: %v %q", err, manualAnchor)
	}

	// 4. Music Drop Scan
	dropDir := filepath.Join(f.dir, "music-drop")
	if err := os.MkdirAll(dropDir, 0o755); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().Add(-10 * time.Minute)
	mp3Path := filepath.Join(dropDir, "song1.mp3")
	if err := os.WriteFile(mp3Path, []byte("ID3\x03\x00\x00\x00\x00\x00\x00FAKE_MP3_PAYLOAD_5B"), 0o644); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(mp3Path, oldTime, oldTime)
	badPath := filepath.Join(dropDir, "corrupt.mp3")
	if err := os.WriteFile(badPath, []byte("NOT_AN_MP3_FILE_AT_ALL_0000"), 0o644); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(badPath, oldTime, oldTime)

	rm1, bm1 := doReqWithHeaders(t, srv, "POST", "/api/music-drop/scan", f.tokenA, []byte(`{}`), nil)
	if rm1.StatusCode != 200 {
		t.Fatalf("music-drop scan failed: %d %s", rm1.StatusCode, bm1)
	}
	var s1 map[string]any
	_ = json.Unmarshal(bm1, &s1)
	if s1["imported"] != float64(1) || s1["failed"] != float64(1) {
		t.Fatalf("unexpected music-drop stats: %+v", s1)
	}
}
