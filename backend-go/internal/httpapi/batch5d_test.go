package httpapi

import (
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func TestBatch5D1MusicConfigLibraryAndLoginStatus(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	_, _ = db.Exec(`ALTER TABLE media ADD COLUMN music_file TEXT`)

	// Create existing music record + file + staged replacement candidate
	musicDir := filepath.Join(f.dir, "media", "music")
	_ = os.MkdirAll(musicDir, 0o755)
	oldData := []byte("ID3\x03\x00\x00\x00OLD_MP3")
	_ = os.WriteFile(filepath.Join(musicDir, "old_song.mp3"), oldData, 0o644)
	if _, err := db.Exec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone,music_file,duration) VALUES ('m_old','uA','old_song.mp3','audio/mpeg',?,'.mp3','original',?,1,'music','old_song.mp3',180)`, len(oldData), f.nowSec); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO records VALUES ('rec_m1','music','uA','{"title":"Old Song","content":"Artist","media":["m_old"],"dur":180,"song":{"title":"Old Song","artist":"Artist","mid":"m_old","dur":180}}',?,?,NULL,?,NULL)`, f.nowSec, f.nowSec, f.nowSec); err != nil {
		t.Fatal(err)
	}

	inboxDir := filepath.Join(f.dir, "media", "inbox", "2026-12")
	_ = os.MkdirAll(inboxDir, 0o755)
	newData := []byte("ID3\x03\x00\x00\x00NEW_MP3_BETTER")
	_ = os.WriteFile(filepath.Join(f.dir, "media", "m_new.mp3"), newData, 0o644)
	if _, err := db.Exec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone,duration) VALUES ('m_new','uA','new_song.mp3','audio/mpeg',?,'.mp3','original',?,0,'',200)`, len(newData), f.nowSec); err != nil {
		t.Fatal(err)
	}

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Auth 401 on all 5 routes
	for _, tc := range [][2]string{
		{"GET", "/api/music/config"},
		{"PUT", "/api/music/config"},
		{"GET", "/api/music/library/rec_m1"},
		{"POST", "/api/music/library/rec_m1/replace"},
		{"GET", "/api/music/login/status"},
	} {
		var body []byte
		if tc[0] != "GET" {
			body = []byte(`{}`)
		}
		r, _ := doReqWithHeaders(t, srv, tc[0], tc[1], "", body, nil)
		if r.StatusCode != 401 {
			t.Fatalf("%s %s unauth expected 401, got %d", tc[0], tc[1], r.StatusCode)
		}
	}

	// 2. GET/PUT /api/music/config
	rg, bg := doReqWithHeaders(t, srv, "GET", "/api/music/config", f.tokenA, nil, nil)
	if rg.StatusCode != 200 || !strings.Contains(string(bg), `"lx_scripts"`) || !strings.Contains(string(bg), `"login_methods"`) {
		t.Fatalf("music config get failed: %d %s", rg.StatusCode, bg)
	}
	for _, bad := range []string{
		`{"lx_script":"nope"}`,
		`{"provider":"spotify"}`,
		`{"quality":"ultra"}`,
		`{"api_base":"http://127.0.0.1:3000"}`,
		`{"api_base":"ftp://music.example.com"}`,
	} {
		rb, _ := doReqWithHeaders(t, srv, "PUT", "/api/music/config", f.tokenA, []byte(bad), nil)
		if rb.StatusCode != 422 {
			t.Fatalf("music config bad %s expected 422, got %d", bad, rb.StatusCode)
		}
	}
	ru, bu := doReqWithHeaders(t, srv, "PUT", "/api/music/config", f.tokenA, []byte(`{"provider":"kugou","quality":"exhigh","netease_cookie":"MUSIC_U=secret_cookie_val","auto_download":false}`), nil)
	if ru.StatusCode != 200 || !strings.Contains(string(bu), `"has_cookie":true`) || !strings.Contains(string(bu), `"auto_download":false`) {
		t.Fatalf("music config put failed: %d %s", ru.StatusCode, bu)
	}
	var rawCfg string
	_ = db.QueryRow(`SELECT value FROM settings WHERE key='music_config'`).Scan(&rawCfg)
	if strings.Contains(rawCfg, "secret_cookie_val") || !strings.Contains(rawCfg, "sealed_music_cookie") {
		t.Fatalf("music cookie must be sealed in DB: %s", rawCfg)
	}

	// Clear cookie
	rc, bc := doReqWithHeaders(t, srv, "PUT", "/api/music/config", f.tokenA, []byte(`{"clear_cookie":true}`), nil)
	if rc.StatusCode != 200 || !strings.Contains(string(bc), `"has_cookie":false`) {
		t.Fatalf("music config clear cookie failed: %d %s", rc.StatusCode, bc)
	}

	// 3. GET /api/music/library/{rid} & POST /api/music/library/{rid}/replace
	if r, _ := doReqWithHeaders(t, srv, "GET", "/api/music/library/missing", f.tokenA, nil, nil); r.StatusCode != 404 {
		t.Fatalf("expected 404 missing song, got %d", r.StatusCode)
	}
	ri, bi := doReqWithHeaders(t, srv, "GET", "/api/music/library/rec_m1", f.tokenA, nil, nil)
	if ri.StatusCode != 200 || !strings.Contains(string(bi), `"old_song.mp3"`) || !strings.Contains(string(bi), `"exists":true`) {
		t.Fatalf("library info failed: %d %s", ri.StatusCode, bi)
	}
	var infoObj map[string]any
	_ = json.Unmarshal(bi, &infoObj)
	staleBody, _ := json.Marshal(map[string]any{"mid": "m_new", "updated": 1.0})
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/music/library/rec_m1/replace", f.tokenA, staleBody, nil); r.StatusCode != 409 {
		t.Fatalf("expected 409 stale updated, got %d", r.StatusCode)
	}
	repBody, _ := json.Marshal(map[string]any{"mid": "m_new", "updated": infoObj["updated"], "provider": "netease", "song_id": "123"})
	rr, br := doReqWithHeaders(t, srv, "POST", "/api/music/library/rec_m1/replace", f.tokenA, repBody, nil)
	if rr.StatusCode != 200 || !strings.Contains(string(br), `"mid":"m_old"`) || !strings.Contains(string(br), `"duration":200`) {
		t.Fatalf("replace failed: %d %s", rr.StatusCode, br)
	}

	// 4. GET /api/music/login/status (unconfigured + mock NCM)
	rl, bl := doReqWithHeaders(t, srv, "GET", "/api/music/login/status", f.tokenA, nil, nil)
	if rl.StatusCode != 200 || !strings.Contains(string(bl), `"logged_in":false`) {
		t.Fatalf("login status unconfigured failed: %d %s", rl.StatusCode, bl)
	}
	ncmSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"profile":{"nickname":"Alice"},"account":{"vipType":11}}`))
	}))
	defer ncmSrv.Close()
	t.Setenv("MUSIC_API_BASE", ncmSrv.URL)
	t.Setenv("NETEASE_COOKIE", "MUSIC_U=mock")
	_, _ = db.Exec(`DELETE FROM settings WHERE key='music_config'`)
	rl2, bl2 := doReqWithHeaders(t, srv, "GET", "/api/music/login/status", f.tokenA, nil, nil)
	if rl2.StatusCode != 200 || !strings.Contains(string(bl2), `"vip_label":"黑胶 VIP"`) || !strings.Contains(string(bl2), `"logged_in":true`) {
		t.Fatalf("login status mock failed: %d %s", rl2.StatusCode, bl2)
	}
}
