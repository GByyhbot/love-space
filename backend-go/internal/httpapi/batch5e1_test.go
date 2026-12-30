package httpapi

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
	_ "modernc.org/sqlite"
)

type roundTripFunc func(req *http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func TestBatch5E1WatchProxyAndImage(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)`); err != nil {
		t.Fatal(err)
	}
	// Seed a visible video media owned by uA and a hidden one owned by uB
	if _, err := db.Exec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('vid_a','uA','clip.mp4','video/mp4',100,'.mp4','original',?,0,'')`, f.nowSec); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('vid_b','uB','secret.mp4','video/mp4',100,'.mp4','original',?,0,'')`, f.nowSec); err != nil {
		t.Fatal(err)
	}

	srv, _ := startServerWithHPP(t, f.dir, false, true)

	// 1. Auth boundary (401 on all 6 routes)
	for _, tc := range [][2]string{
		{"GET", "/api/watch"},
		{"PUT", "/api/watch"},
		{"GET", "/api/watch/proxy"},
		{"PUT", "/api/watch/proxy"},
		{"POST", "/api/watch/proxy/test"},
		{"GET", "/api/watch/image?t=abc"},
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

	// 2. GET /api/watch empty state
	rg, bg := doReqWithHeaders(t, srv, "GET", "/api/watch", f.tokenA, nil, nil)
	if rg.StatusCode != 200 || strings.TrimSpace(string(bg)) != "{}" {
		t.Fatalf("empty watch expected {}, got %d %s", rg.StatusCode, bg)
	}

	// 3. PUT /api/watch with invisible media -> 404
	ri, bi := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"media":"vid_b"}`), nil)
	if ri.StatusCode != 404 || !strings.Contains(string(bi), "这个视频不能一起看") {
		t.Fatalf("invisible media expected 404, got %d %s", ri.StatusCode, bi)
	}

	// 4. PUT /api/watch with valid media + playing=true -> notice + watch_revision bump
	rp, bp := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"media":"vid_a","title":"测试视频","playing":true,"position":10,"duration":100,"rate":2}`), nil)
	if rp.StatusCode != 200 {
		t.Fatalf("put watch media failed: %d %s", rp.StatusCode, bp)
	}
	var st map[string]any
	if err := json.Unmarshal(bp, &st); err != nil {
		t.Fatal(err)
	}
	if st["source_type"] != "media" || st["by"] != "uA" || st["playing"] != true {
		t.Fatalf("unexpected watch state: %v", st)
	}
	var rev int
	if err := db.QueryRow(`SELECT value FROM app_state WHERE key='watch_revision'`).Scan(&rev); err != nil || rev != 1 {
		t.Fatalf("watch_revision expected 1, got %d err=%v", rev, err)
	}
	var nCnt int
	if err := db.QueryRow(`SELECT COUNT(*) FROM notices WHERE event='activity' AND dedupe LIKE 'watch:vid_a:%'`).Scan(&nCnt); err != nil || nCnt != 1 {
		t.Fatalf("expected 1 watch activity notice, got %d err=%v", nCnt, err)
	}

	// Advancing position on GET /api/watch when playing=true
	time.Sleep(50 * time.Millisecond)
	rg2, bg2 := doReqWithHeaders(t, srv, "GET", "/api/watch", f.tokenA, nil, nil)
	if rg2.StatusCode != 200 {
		t.Fatalf("get watch playing failed: %d %s", rg2.StatusCode, bg2)
	}
	var st2 map[string]any
	_ = json.Unmarshal(bg2, &st2)
	if pos, _ := st2["position"].(float64); pos <= 10.0 {
		t.Fatalf("expected position to advance past 10.0, got %v", pos)
	}

	// Second playing=true update in same 6h bucket must not duplicate notice
	_, _ = doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"playing":true,"position":20}`), nil)
	_ = db.QueryRow(`SELECT COUNT(*) FROM notices WHERE event='activity' AND dedupe LIKE 'watch:vid_a:%'`).Scan(&nCnt)
	if nCnt != 1 {
		t.Fatalf("expected deduped notice count 1, got %d", nCnt)
	}

	// 5. PUT /api/watch with local_plugin validation and clearing media fields
	rb, _ := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"local_plugin":true,"plugin_id":"bad..id","source_type":"hpp","item_id":"1"}`), nil)
	if rb.StatusCode != 400 {
		t.Fatalf("bad local_plugin expected 400, got %d", rb.StatusCode)
	}
	rl, bl := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"local_plugin":true,"plugin_id":"demo.plugin","source_type":"hpp","item_id":"ep1","playing":false}`), nil)
	if rl.StatusCode != 200 {
		t.Fatalf("valid local_plugin failed: %d %s", rl.StatusCode, bl)
	}
	var stL map[string]any
	_ = json.Unmarshal(bl, &stL)
	if _, leaked := stL["local_plugin"]; leaked {
		t.Fatalf("local_plugin flag must be popped before storing: %v", stL)
	}
	if stL["source_type"] != "hpp" || stL["media"] != "" || stL["drama_id"] != "" {
		t.Fatalf("expected hpp to clear media/drama fields: %v", stL)
	}

	// 6. PUT /api/watch with unconfigured server plugin -> 404
	rnp, _ := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"plugin_id":"missing.plugin"}`), nil)
	if rnp.StatusCode != 404 {
		t.Fatalf("missing server plugin expected 404, got %d", rnp.StatusCode)
	}

	// 7. PUT /api/watch with capy drama sync & bad episode/id checks
	rde, _ := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"drama_id":"../bad"}`), nil)
	if rde.StatusCode != 400 {
		t.Fatalf("bad drama_id expected 400, got %d", rde.StatusCode)
	}
	rd2, bd2 := doReqWithHeaders(t, srv, "PUT", "/api/watch", f.tokenA, []byte(`{"drama_id":"abc123","drama_ep":2,"drama_src":"capy","drama_provider":"hongguo"}`), nil)
	if rd2.StatusCode != 200 {
		t.Fatalf("valid capy drama watch failed: %d %s", rd2.StatusCode, bd2)
	}
	var stD map[string]any
	_ = json.Unmarshal(bd2, &stD)
	if stD["source_type"] != "capy" || stD["plugin_id"] != "" || stD["media"] != "" {
		t.Fatalf("expected capy to clear plugin/media fields: %v", stD)
	}

	// 8. GET/PUT /api/watch/proxy + credential masking on GET
	rpg, bpg := doReqWithHeaders(t, srv, "GET", "/api/watch/proxy", f.tokenA, nil, nil)
	if rpg.StatusCode != 200 || !strings.Contains(string(bpg), `"default_mode":"direct"`) {
		t.Fatalf("get watch proxy default failed: %d %s", rpg.StatusCode, bpg)
	}
	for _, bad := range []string{
		`{"proxy_url":"ftp://example.com:8080"}`,
		`{"proxy_url":"http://bad host:8080"}`,
		`{"default_mode":"auto"}`,
		`{"plugin_proxy":{"foo":"weird"}}`,
		`{"proxy_url":"socks5://127.0.0.1:1080"}`,
	} {
		rx, _ := doReqWithHeaders(t, srv, "PUT", "/api/watch/proxy", f.tokenA, []byte(bad), nil)
		if rx.StatusCode != 400 {
			t.Fatalf("bad proxy payload %s expected 400, got %d", bad, rx.StatusCode)
		}
	}
	rpp, bpp := doReqWithHeaders(t, srv, "PUT", "/api/watch/proxy", f.tokenA, []byte(`{"proxy_url":"http://user:secretpass@127.0.0.1:7890","default_mode":"proxy","plugin_proxy":{"capy:hongguo":"direct","capy:missav":"proxy"}}`), nil)
	if rpp.StatusCode != 200 || !strings.Contains(string(bpp), "user:secretpass@127.0.0.1:7890") {
		t.Fatalf("put watch proxy expected unmasked save response: %d %s", rpp.StatusCode, bpp)
	}
	rpg2, bpg2 := doReqWithHeaders(t, srv, "GET", "/api/watch/proxy", f.tokenA, nil, nil)
	var pgMap map[string]any
	_ = json.Unmarshal(bpg2, &pgMap)
	proxyURLStr, _ := pgMap["proxy_url"].(string)
	effURLStr, _ := pgMap["effective_proxy_url"].(string)
	if rpg2.StatusCode != 200 || strings.Contains(string(bpg2), "secretpass") || proxyURLStr != "http://***@127.0.0.1:7890" || effURLStr != "http://***@127.0.0.1:7890" {
		t.Fatalf("get watch proxy must mask credentials in proxy_url and effective_proxy_url: %d %s", rpg2.StatusCode, bpg2)
	}

	// 9. POST /api/watch/proxy/test validation + mock transport success
	rptb, _ := doReqWithHeaders(t, srv, "POST", "/api/watch/proxy/test", f.tokenA, []byte(`{"proxy_url":"ftp://bad"}`), nil)
	if rptb.StatusCode != 400 {
		t.Fatalf("bad proxy test expected 400, got %d", rptb.StatusCode)
	}

	// Prepare AES-CBC encrypted PNG bytes for /api/watch/image test
	key := bytes.Repeat([]byte("K"), 16)
	iv := bytes.Repeat([]byte("I"), 16)
	pngBytes := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 0x0d, 'I', 'H', 'D', 'R'}
	padLen := aes.BlockSize - (len(pngBytes) % aes.BlockSize)
	padded := append(append([]byte{}, pngBytes...), bytes.Repeat([]byte{byte(padLen)}, padLen)...)
	blk, _ := aes.NewCipher(key)
	encPNG := make([]byte, len(padded))
	cipher.NewCBCEncrypter(blk, iv).CryptBlocks(encPNG, padded)
	jpegBytes := []byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10}

	restore := service.SetWatchHTTPTransport(roundTripFunc(func(req *http.Request) (*http.Response, error) {
		switch req.URL.String() {
		case "https://www.google.com/generate_204":
			return &http.Response{StatusCode: 204, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(nil))}, nil
		case "https://cdn.example.com/a.jpg":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/octet-stream"}}, Body: io.NopCloser(bytes.NewReader(jpegBytes))}, nil
		case "https://cdn.example.com/enc.bin":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/octet-stream"}}, Body: io.NopCloser(bytes.NewReader(encPNG))}, nil
		default:
			return &http.Response{StatusCode: 404, Header: http.Header{}, Body: io.NopCloser(bytes.NewReader(nil))}, nil
		}
	}))
	defer restore()

	rpt, bpt := doReqWithHeaders(t, srv, "POST", "/api/watch/proxy/test", f.tokenA, []byte(`{"proxy_url":"http://127.0.0.1:7890"}`), nil)
	if rpt.StatusCode != 200 || !strings.Contains(string(bpt), `"ok":true`) || !strings.Contains(string(bpt), `"status":204`) {
		t.Fatalf("proxy test mock failed: %d %s", rpt.StatusCode, bpt)
	}

	// Sign tokens using a service bound to the fixture's secret.key
	svcHelper := service.New(&config.Config{DataDir: f.dir}, nil, crypto.NewKeyStore(f.dir))
	nowSec := float64(time.Now().Unix())
	tokJPG, err := svcHelper.SignWatchToken(service.PurposeWatchImg, map[string]any{"u": "https://cdn.example.com/a.jpg", "h": map[string]string{"User-Agent": "T"}, "p": false}, 3600, nowSec)
	if err != nil {
		t.Fatal(err)
	}
	rimg, bimg := doReqWithHeaders(t, srv, "GET", "/api/watch/image?t="+tokJPG, f.tokenA, nil, nil)
	if rimg.StatusCode != 200 || rimg.Header.Get("Content-Type") != "image/jpeg" || rimg.Header.Get("Cache-Control") != "private, max-age=3600" || !bytes.Equal(bimg, jpegBytes) {
		t.Fatalf("image jpg failed: %d ct=%s cc=%s len=%d", rimg.StatusCode, rimg.Header.Get("Content-Type"), rimg.Header.Get("Cache-Control"), len(bimg))
	}

	tokEnc, _ := svcHelper.SignWatchToken(service.PurposeWatchImg, map[string]any{
		"u": "https://cdn.example.com/enc.bin",
		"p": false,
		"tr": map[string]any{
			"type":    "aes-cbc",
			"key":     base64.StdEncoding.EncodeToString(key),
			"iv":      base64.StdEncoding.EncodeToString(iv),
			"padding": "pkcs7",
		},
	}, 3600, nowSec)
	renc, benc := doReqWithHeaders(t, srv, "GET", "/api/watch/image?t="+tokEnc, f.tokenA, nil, nil)
	if renc.StatusCode != 200 || renc.Header.Get("Content-Type") != "image/png" || !bytes.Equal(benc, pngBytes) {
		t.Fatalf("image aes-cbc failed: %d ct=%s len=%d", renc.StatusCode, renc.Header.Get("Content-Type"), len(benc))
	}

	// Token error cases: malformed 400, tampered 403, expired 410, SSRF private IP 403
	rmal, _ := doReqWithHeaders(t, srv, "GET", "/api/watch/image?t=badtoken", f.tokenA, nil, nil)
	if rmal.StatusCode != 400 {
		t.Fatalf("malformed token expected 400, got %d", rmal.StatusCode)
	}
	rtamp, _ := doReqWithHeaders(t, srv, "GET", "/api/watch/image?t="+tokJPG+"x", f.tokenA, nil, nil)
	if rtamp.StatusCode != 403 {
		t.Fatalf("tampered token expected 403, got %d", rtamp.StatusCode)
	}
	tokExp, _ := svcHelper.SignWatchToken(service.PurposeWatchImg, map[string]any{"u": "https://cdn.example.com/a.jpg"}, -10, nowSec)
	rexp, _ := doReqWithHeaders(t, srv, "GET", "/api/watch/image?t="+tokExp, f.tokenA, nil, nil)
	if rexp.StatusCode != 410 {
		t.Fatalf("expired token expected 410, got %d", rexp.StatusCode)
	}
	tokSSRF, _ := svcHelper.SignWatchToken(service.PurposeWatchImg, map[string]any{"u": "http://127.0.0.1:8080/secret"}, 3600, nowSec)
	rssrf, _ := doReqWithHeaders(t, srv, "GET", "/api/watch/image?t="+tokSSRF, f.tokenA, nil, nil)
	if rssrf.StatusCode != 403 {
		t.Fatalf("ssrf token expected 403, got %d", rssrf.StatusCode)
	}
}
