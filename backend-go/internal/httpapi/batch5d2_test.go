package httpapi

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func TestBatch5D2MusicOnlineAndLogin(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	_, _ = db.Exec(`ALTER TABLE media ADD COLUMN music_file TEXT`)
	_, _ = db.Exec(`CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL)`)

	mp3Payload := append([]byte("ID3\x03\x00\x00\x00\x00\x00\x00"), bytes.Repeat([]byte("A"), 2048)...)
	var mockBase string
	mockSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/cloudsearch":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"result": map[string]any{
					"songs": []map[string]any{
						{"id": 186016, "name": "晴天", "ar": []map[string]any{{"name": "周杰伦"}}, "al": map[string]any{"name": "叶惠美"}, "dt": 269000, "fee": 1},
					},
				},
			})
		case "/lyric":
			_ = json.NewEncoder(w).Encode(map[string]any{"lrc": map[string]any{"lyric": "[00:00.00]故事的小黄花"}, "tlyric": map[string]any{"lyric": ""}})
		case "/song/url/v1":
			_ = json.NewEncoder(w).Encode(map[string]any{"data": []map[string]any{{"id": 186016, "url": mockBase + "/audio/186016.mp3", "size": 3000000}}})
		case "/audio/186016.mp3":
			w.Header().Set("Content-Type", "audio/mpeg")
			if r.Header.Get("Range") != "" {
				w.Header().Set("Content-Range", "bytes 0-99/2058")
				w.WriteHeader(http.StatusPartialContent)
				_, _ = w.Write(mp3Payload[:100])
				return
			}
			_, _ = w.Write(mp3Payload)
		case "/bad.html":
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte("<html>blocked</html>"))
		case "/captcha/sent":
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "data": true})
		case "/login/cellphone":
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 200, "cookie": "foo=bar; MUSIC_U=test_sms_cookie_5d2; Path=/"})
		default:
			http.NotFound(w, r)
		}
	}))
	defer mockSrv.Close()
	mockBase = mockSrv.URL

	t.Setenv("MUSIC_API_BASE", mockBase)
	t.Setenv("NETEASE_COOKIE", "")
	t.Setenv("MUSIC_GO_API_BASE", "")
	t.Setenv("MUSIC_KUGOU_API_BASE", "")

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Auth 401 on all 8 routes
	for _, tc := range [][2]string{
		{"POST", "/api/music/test"},
		{"GET", "/api/music/search?q=hi"},
		{"GET", "/api/music/lyrics?id=186016"},
		{"GET", "/api/music/check?id=186016"},
		{"GET", "/api/music/stream?id=186016"},
		{"POST", "/api/music/audition"},
		{"POST", "/api/music/import"},
		{"POST", "/api/music/login"},
	} {
		var body []byte
		if tc[0] == "POST" {
			body = []byte(`{}`)
		}
		r, _ := doReqWithHeaders(t, srv, tc[0], tc[1], "", body, nil)
		if r.StatusCode != 401 {
			t.Fatalf("%s %s unauth expected 401, got %d", tc[0], tc[1], r.StatusCode)
		}
	}

	// 2. Search & Test
	rs, bs := doReqWithHeaders(t, srv, "GET", "/api/music/search?q="+url.QueryEscape("晴天"), f.tokenA, nil, nil)
	if rs.StatusCode != 200 || !strings.Contains(string(bs), `"186016"`) || !strings.Contains(string(bs), `"in_library":false`) {
		t.Fatalf("search failed: %d %s", rs.StatusCode, bs)
	}
	rt, bt := doReqWithHeaders(t, srv, "POST", "/api/music/test", f.tokenA, []byte(`{}`), nil)
	if rt.StatusCode != 200 || !strings.Contains(string(bt), `"ok":true`) || !strings.Contains(string(bt), `"晴天 - 周杰伦"`) {
		t.Fatalf("music test failed: %d %s", rt.StatusCode, bt)
	}

	// 3. Lyrics
	rl, bl := doReqWithHeaders(t, srv, "GET", "/api/music/lyrics?provider=netease&id=186016", f.tokenA, nil, nil)
	if rl.StatusCode != 200 || !strings.Contains(string(bl), "故事的小黄花") {
		t.Fatalf("lyrics failed: %d %s", rl.StatusCode, bl)
	}

	// 4. Check & Stream (200, Range 206, HTML 502)
	rc, bc := doReqWithHeaders(t, srv, "GET", "/api/music/check?provider=netease&id=186016", f.tokenA, nil, nil)
	if rc.StatusCode != 200 || !strings.Contains(string(bc), `"downloadable":true`) {
		t.Fatalf("check failed: %d %s", rc.StatusCode, bc)
	}
	if r, _ := doReqWithHeaders(t, srv, "GET", "/api/music/stream", f.tokenA, nil, nil); r.StatusCode != 400 {
		t.Fatalf("stream empty expected 400, got %d", r.StatusCode)
	}
	rst, bst := doReqWithHeaders(t, srv, "GET", "/api/music/stream?u="+url.QueryEscape(mockBase+"/audio/186016.mp3"), f.tokenA, nil, nil)
	if rst.StatusCode != 200 || len(bst) != len(mp3Payload) {
		t.Fatalf("stream 200 failed: %d len=%d", rst.StatusCode, len(bst))
	}
	r206, b206 := doReqWithHeaders(t, srv, "GET", "/api/music/stream?u="+url.QueryEscape(mockBase+"/audio/186016.mp3"), f.tokenA, nil, map[string]string{"Range": "bytes=0-99"})
	if r206.StatusCode != 206 || len(b206) != 100 {
		t.Fatalf("stream 206 failed: %d len=%d", r206.StatusCode, len(b206))
	}
	if r, _ := doReqWithHeaders(t, srv, "GET", "/api/music/stream?u="+url.QueryEscape(mockBase+"/bad.html"), f.tokenA, nil, nil); r.StatusCode != 502 {
		t.Fatalf("stream html expected 502, got %d", r.StatusCode)
	}

	// 5. Import (creates media+record), second Import deduplicates, Audition creates unattached
	impPayload := `{"title":"晴天","artist":"周杰伦","provider":"netease","song_id":"186016","dur":269,"add_to_playlist":true}`
	ri1, bi1 := doReqWithHeaders(t, srv, "POST", "/api/music/import", f.tokenA, []byte(impPayload), nil)
	if ri1.StatusCode != 200 || !strings.Contains(string(bi1), `"deduplicated":false`) {
		t.Fatalf("import 1 failed: %d %s", ri1.StatusCode, bi1)
	}
	ri2, bi2 := doReqWithHeaders(t, srv, "POST", "/api/music/import", f.tokenA, []byte(impPayload), nil)
	if ri2.StatusCode != 200 || !strings.Contains(string(bi2), `"deduplicated":true`) {
		t.Fatalf("import 2 dedup failed: %d %s", ri2.StatusCode, bi2)
	}
	ra, ba := doReqWithHeaders(t, srv, "POST", "/api/music/audition", f.tokenA, []byte(impPayload), nil)
	if ra.StatusCode != 200 || !strings.Contains(string(ba), `"record_id":""`) {
		t.Fatalf("audition failed: %d %s", ra.StatusCode, ba)
	}

	// 6. Login (bad action 422, SMS send + verify seals cookie)
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/music/login", f.tokenA, []byte(`{"platform":"netease","action":"magic"}`), nil); r.StatusCode != 422 {
		t.Fatalf("login bad action expected 422, got %d", r.StatusCode)
	}
	rls, bls := doReqWithHeaders(t, srv, "POST", "/api/music/login", f.tokenA, []byte(`{"platform":"netease","action":"sms","phone":"13800138000"}`), nil)
	if rls.StatusCode != 200 {
		t.Fatalf("login sms failed: %d %s", rls.StatusCode, bls)
	}
	var smsObj map[string]any
	_ = json.Unmarshal(bls, &smsObj)
	verBody, _ := json.Marshal(map[string]any{"platform": "netease", "action": "verify", "ticket": smsObj["ticket"], "code": "123456"})
	rlv, blv := doReqWithHeaders(t, srv, "POST", "/api/music/login", f.tokenA, verBody, nil)
	if rlv.StatusCode != 200 || !strings.Contains(string(blv), `"status":"success"`) {
		t.Fatalf("login verify failed: %d %s", rlv.StatusCode, blv)
	}
	var rawCfg string
	_ = db.QueryRow(`SELECT value FROM settings WHERE key='music_config'`).Scan(&rawCfg)
	if strings.Contains(rawCfg, "test_sms_cookie_5d2") || !strings.Contains(rawCfg, "sealed_music_cookie") {
		t.Fatalf("login verify cookie not sealed: %s", rawCfg)
	}
}
