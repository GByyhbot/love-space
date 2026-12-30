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
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
	_ "modernc.org/sqlite"
)

func TestBatch5E3HPPAndAggregate(t *testing.T) {
	service.ResetHPPCaches()
	service.ResetDramaCaches()
	defer service.ResetHPPCaches()
	defer service.ResetDramaCaches()

	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS watch_plugin_kv(plugin_id TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, expires_at REAL, PRIMARY KEY(plugin_id, key))`); err != nil {
		t.Fatal(err)
	}

	srv, _ := startServerWithHPP(t, f.dir, false, true)

	// 1. Auth boundary (401 on all 15 routes)
	for _, tc := range [][2]string{
		{"GET", "/api/watch/sources"},
		{"GET", "/api/watch/search?q=x"},
		{"GET", "/api/watch/stream?t=a"},
		{"GET", "/api/watch/part?t=a"},
		{"GET", "/api/watch/hpp/catalog"},
		{"POST", "/api/watch/hpp/subscriptions"},
		{"DELETE", "/api/watch/hpp/subscriptions/s1"},
		{"POST", "/api/watch/hpp/sync"},
		{"PUT", "/api/watch/hpp/plugins/p1"},
		{"GET", "/api/watch/hpp/p1/home"},
		{"GET", "/api/watch/hpp/p1/categories"},
		{"GET", "/api/watch/hpp/p1/list"},
		{"GET", "/api/watch/hpp/p1/search?q=a"},
		{"GET", "/api/watch/hpp/p1/detail?id=1"},
		{"GET", "/api/watch/hpp/p1/playback?media_id=1"},
	} {
		var body []byte
		if tc[0] == "POST" || tc[0] == "PUT" {
			body = []byte(`{}`)
		}
		r, _ := doReqWithHeaders(t, srv, tc[0], tc[1], "", body, nil)
		if r.StatusCode != 401 {
			t.Fatalf("%s %s unauth expected 401, got %d", tc[0], tc[1], r.StatusCode)
		}
	}

	// 2. Default subscription cannot be deleted (400), missing returns 404
	rdDef, _ := doReqWithHeaders(t, srv, "DELETE", "/api/watch/hpp/subscriptions/hghub-default", f.tokenA, nil, nil)
	if rdDef.StatusCode != 400 {
		t.Fatalf("delete default sub expected 400, got %d", rdDef.StatusCode)
	}
	rdMiss, _ := doReqWithHeaders(t, srv, "DELETE", "/api/watch/hpp/subscriptions/nope", f.tokenA, nil, nil)
	if rdMiss.StatusCode != 404 {
		t.Fatalf("delete missing sub expected 404, got %d", rdMiss.StatusCode)
	}

	// 3. Fake sandbox script implementing HPP runner JSON-RPC protocol
	pyBin, err := exec.LookPath("python")
	if err != nil {
		t.Skip("python not available for fake HPP sandbox")
	}
	fakeRunner := filepath.Join(t.TempDir(), "fake_hpp_runner.py")
	runnerSrc := `import json, sys
def send(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()
def recv():
    line = sys.stdin.readline()
    return json.loads(line) if line else None

req = recv()
if req["cmd"] == "meta":
    send({"ok": True, "result": {"meta": {"id": "demo.hpp", "name": "Demo HPP", "version": "1.2.3", "description": "test"}, "caps": ["home", "catalog", "search", "detail", "playback"]}})
    sys.exit(0)

m = req["method"]
if m == "home.getSections":
    send({"rpc": "storage.set", "id": 1, "key": "seen", "value": {"ok": True}})
    _ = recv()
    send({"rpc": "storage.get", "id": 2, "key": "seen"})
    got = recv()
    send({"rpc": "http.fetch", "id": 3, "req": {"url": "https://cdn.example.com/hpp-ping", "method": "GET", "responseType": "json"}})
    hresp = recv()
    title = "Demo Movie" if (got.get("result") or {}).get("ok") and hresp.get("ok") else "FAIL"
    send({"done": True, "ok": True, "result": {"items": [{"id": "hot", "title": "Hot", "more": True, "items": [{"id": "m1", "title": title, "cover": "https://cdn.example.com/c.jpg"}]}]}})
elif m == "catalog.getCategories":
    send({"done": True, "ok": True, "result": {"items": [{"id": "cat1", "label": "Movies", "children": [{"id": "c1a", "title": "Action"}]}]}})
elif m in ("catalog.list", "home.listSection", "search.search"):
    send({"done": True, "ok": True, "result": {"items": [{"id": "m1", "title": "Demo Movie"}], "next": "p2"}})
elif m == "media.getDetail":
    send({"done": True, "ok": True, "result": {"id": req["params"]["id"], "title": "Demo Movie", "playlists": [{"id": "pl1", "label": "Main", "episodes": [{"id": "ep1", "label": "E1"}]}]}})
elif m == "media.resolvePlayback":
    send({"done": True, "ok": True, "result": {"streams": [{"kind": "media", "format": "hls", "label": "1080p", "url": "https://cdn.example.com/master.m3u8"}], "servers": [{"id": "s1", "label": "S1"}]}})
else:
    send({"done": True, "ok": False, "error": {"code": "UNSUPPORTED", "message": "unknown"}})
`
	if err := os.WriteFile(fakeRunner, []byte(runnerSrc), 0o644); err != nil {
		t.Fatal(err)
	}
	restoreCmd := service.SetHPPRunnerCmd(func() ([]string, error) {
		return []string{pyBin, fakeRunner}, nil
	})
	defer restoreCmd()

	// Prepare AES-CBC encrypted segment for /api/watch/part
	key := bytes.Repeat([]byte("A"), 16)
	iv := bytes.Repeat([]byte("B"), 16)
	rawSeg := []byte{0x47, 0x40, 0x00, 0x10, 0xde, 0xad, 0xbe, 0xef}
	padLen := aes.BlockSize - (len(rawSeg) % aes.BlockSize)
	paddedSeg := append(append([]byte{}, rawSeg...), bytes.Repeat([]byte{byte(padLen)}, padLen)...)
	blk, _ := aes.NewCipher(key)
	encSeg := make([]byte, len(paddedSeg))
	cipher.NewCBCEncrypter(blk, iv).CryptBlocks(encSeg, paddedSeg)

	mp4Data := append([]byte("\x00\x00\x00\x18ftypmp42"), bytes.Repeat([]byte("Z"), 64)...)
	restoreHTTP := service.SetWatchHTTPTransport(roundTripFunc(func(req *http.Request) (*http.Response, error) {
		switch req.URL.String() {
		case "https://sub.example.com/manifest.json":
			return jsonResp(200, `{"name":"Custom Sub","plugins":[{"id":"demo.hpp","url":"https://sub.example.com/demo.js"}]}`), nil
		case "https://sub.example.com/demo.js":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/javascript"}}, Body: io.NopCloser(strings.NewReader("// fake plugin")), Request: req}, nil
		case "https://cdn.example.com/hpp-ping":
			return jsonResp(200, `{"pong":true}`), nil
		case "https://cdn.example.com/master.m3u8":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/vnd.apple.mpegurl"}}, Body: io.NopCloser(strings.NewReader("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500\nsub.m3u8\n")), Request: req}, nil
		case "https://cdn.example.com/sub.m3u8":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/vnd.apple.mpegurl"}}, Body: io.NopCloser(strings.NewReader("#EXTM3U\nseg0.ts\n")), Request: req}, nil
		case "https://cdn.example.com/seg0.ts":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"video/mp2t"}}, Body: io.NopCloser(bytes.NewReader(encSeg)), Request: req}, nil
		case "https://cdn.example.com/video.mp4":
			return &http.Response{StatusCode: 206, Header: http.Header{"Content-Type": {"video/mp4"}, "Content-Range": {"bytes 0-15/76"}}, Body: io.NopCloser(bytes.NewReader(mp4Data[:16])), Request: req}, nil
		default:
			return jsonResp(404, `{"detail":"not found"}`), nil
		}
	}))
	defer restoreHTTP()

	// 4. Add subscription & sync -> installs demo.hpp
	ras, bas := doReqWithHeaders(t, srv, "POST", "/api/watch/hpp/subscriptions", f.tokenA, []byte(`{"url":"https://sub.example.com/manifest.json","name":"Custom"}`), nil)
	if ras.StatusCode != 200 || !strings.Contains(string(bas), `"synced":1`) {
		t.Fatalf("add/sync hpp sub failed: %d %s", ras.StatusCode, bas)
	}
	var addOut struct {
		Subscription map[string]any `json:"subscription"`
	}
	_ = json.Unmarshal(bas, &addOut)
	subID, _ := addOut.Subscription["id"].(string)

	// Re-sync single sub
	rsy, bsy := doReqWithHeaders(t, srv, "POST", "/api/watch/hpp/sync?sub_id="+subID, f.tokenA, nil, nil)
	if rsy.StatusCode != 200 || !strings.Contains(string(bsy), `"synced":1`) {
		t.Fatalf("sync sub failed: %d %s", rsy.StatusCode, bsy)
	}

	// Catalog & Sources
	rcat, bcat := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/catalog", f.tokenA, nil, nil)
	if rcat.StatusCode != 200 || !strings.Contains(string(bcat), `"demo.hpp"`) {
		t.Fatalf("hpp catalog failed: %d %s", rcat.StatusCode, bcat)
	}
	rsrc, bsrc := doReqWithHeaders(t, srv, "GET", "/api/watch/sources", f.tokenA, nil, nil)
	if rsrc.StatusCode != 200 || !strings.Contains(string(bsrc), `"proxy"`) || !strings.Contains(string(bsrc), `"capy"`) {
		t.Fatalf("watch sources failed: %d %s", rsrc.StatusCode, bsrc)
	}

	// 5. Plugin endpoints: home (exercises storage + http.fetch), categories, list, search, detail, playback
	rh, bh := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/home", f.tokenA, nil, nil)
	if rh.StatusCode != 200 || !strings.Contains(string(bh), `"Demo Movie"`) || !strings.Contains(string(bh), `/api/watch/image?t=`) {
		t.Fatalf("hpp home failed: %d %s", rh.StatusCode, bh)
	}
	rcats, bcats := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/categories", f.tokenA, nil, nil)
	if rcats.StatusCode != 200 || !strings.Contains(string(bcats), `"Movies"`) {
		t.Fatalf("hpp categories failed: %d %s", rcats.StatusCode, bcats)
	}
	rlst, blst := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/list?category=cat1", f.tokenA, nil, nil)
	if rlst.StatusCode != 200 || !strings.Contains(string(blst), `"next":"p2"`) {
		t.Fatalf("hpp list failed: %d %s", rlst.StatusCode, blst)
	}
	rsch, bsch := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/search?q=demo", f.tokenA, nil, nil)
	if rsch.StatusCode != 200 || !strings.Contains(string(bsch), `"Demo Movie"`) {
		t.Fatalf("hpp search failed: %d %s", rsch.StatusCode, bsch)
	}
	rdet, bdet := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/detail?id=m1", f.tokenA, nil, nil)
	if rdet.StatusCode != 200 || !strings.Contains(string(bdet), `"playlists"`) {
		t.Fatalf("hpp detail failed: %d %s", rdet.StatusCode, bdet)
	}
	rpb, bpb := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/playback?media_id=m1&episode_id=ep1", f.tokenA, nil, nil)
	if rpb.StatusCode != 200 || !strings.Contains(string(bpb), `/api/watch/stream?t=`) {
		t.Fatalf("hpp playback failed: %d %s", rpb.StatusCode, bpb)
	}

	// 6. Aggregate search (empty + hit)
	rag0, bag0 := doReqWithHeaders(t, srv, "GET", "/api/watch/search?q=", f.tokenA, nil, nil)
	if rag0.StatusCode != 200 || strings.TrimSpace(string(bag0)) != `{"groups":[]}` {
		t.Fatalf("empty aggregate search failed: %d %s", rag0.StatusCode, bag0)
	}
	rag, bag := doReqWithHeaders(t, srv, "GET", "/api/watch/search?q=demo&source=demo.hpp", f.tokenA, nil, nil)
	if rag.StatusCode != 200 || !strings.Contains(string(bag), `"source_type":"hpp"`) || !strings.Contains(string(bag), `"Demo Movie"`) {
		t.Fatalf("aggregate search failed: %d %s", rag.StatusCode, bag)
	}

	// 7. Toggle plugin disabled -> hidden from server catalog & 403 on call
	rpch, _ := doReqWithHeaders(t, srv, "PUT", "/api/watch/hpp/plugins/demo.hpp", f.tokenA, []byte(`{"enabled":false,"proxy_mode":"proxy"}`), nil)
	if rpch.StatusCode != 200 {
		t.Fatalf("patch plugin failed: %d", rpch.StatusCode)
	}
	rhOff, _ := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/demo.hpp/home", f.tokenA, nil, nil)
	if rhOff.StatusCode != 403 {
		t.Fatalf("disabled plugin expected 403, got %d", rhOff.StatusCode)
	}

	// 8. Watch stream (HLS + MP4 Range) & part (sub-playlist + AES-CBC segment)
	svcHelper := service.New(&config.Config{DataDir: f.dir}, nil, crypto.NewKeyStore(f.dir))
	nowSec := float64(time.Now().Unix())
	tokHLS, _ := svcHelper.SignWatchToken(service.PurposeWatchStream, map[string]any{
		"u": "https://cdn.example.com/master.m3u8", "o": "https://cdn.example.com/master.m3u8",
		"f": "hls", "p": false,
		"tr": map[string]any{
			"segment": map[string]any{
				"type": "aes-cbc", "key": base64.StdEncoding.EncodeToString(key),
				"iv": base64.StdEncoding.EncodeToString(iv), "padding": "pkcs7",
			},
		},
	}, 3600, nowSec)
	rst, bst := doReqWithHeaders(t, srv, "GET", "/api/watch/stream?t="+tokHLS, f.tokenA, nil, nil)
	if rst.StatusCode != 200 || rst.Header.Get("X-Love-Stream") != "hls" || !strings.Contains(string(bst), "/api/watch/part?t=") {
		t.Fatalf("watch stream hls failed: %d %s", rst.StatusCode, bst)
	}
	var subURL string
	for _, ln := range strings.Split(string(bst), "\n") {
		if strings.HasPrefix(ln, "/api/watch/part?t=") {
			subURL = ln
			break
		}
	}
	rsub, bsub := doReqWithHeaders(t, srv, "GET", subURL, f.tokenA, nil, nil)
	if rsub.StatusCode != 200 || !strings.Contains(string(bsub), "/api/watch/part?t=") {
		t.Fatalf("watch part sub-playlist failed: %d %s", rsub.StatusCode, bsub)
	}
	var segURL string
	for _, ln := range strings.Split(string(bsub), "\n") {
		if strings.HasPrefix(ln, "/api/watch/part?t=") {
			segURL = ln
			break
		}
	}
	rseg, bseg := doReqWithHeaders(t, srv, "GET", segURL, f.tokenA, nil, nil)
	if rseg.StatusCode != 200 || !bytes.Equal(bseg, rawSeg) {
		t.Fatalf("watch part aes-cbc decrypt failed: %d len=%d", rseg.StatusCode, len(bseg))
	}

	tokMP4, _ := svcHelper.SignWatchToken(service.PurposeWatchStream, map[string]any{
		"u": "https://cdn.example.com/video.mp4", "o": "https://cdn.example.com/video.mp4",
		"f": "progressive", "p": false,
	}, 3600, nowSec)
	rmp4, bmp4 := doReqWithHeaders(t, srv, "GET", "/api/watch/stream?t="+tokMP4, f.tokenA, nil, map[string]string{"Range": "bytes=0-15"})
	if rmp4.StatusCode != 206 || !bytes.Equal(bmp4, mp4Data[:16]) {
		t.Fatalf("watch stream mp4 range failed: %d len=%d", rmp4.StatusCode, len(bmp4))
	}

	// 9. Delete custom subscription removes plugin too
	rdel, _ := doReqWithHeaders(t, srv, "DELETE", "/api/watch/hpp/subscriptions/"+subID, f.tokenA, nil, nil)
	if rdel.StatusCode != 200 {
		t.Fatalf("delete custom sub failed: %d", rdel.StatusCode)
	}
	rcat2, bcat2 := doReqWithHeaders(t, srv, "GET", "/api/watch/hpp/catalog", f.tokenA, nil, nil)
	if rcat2.StatusCode != 200 || strings.Contains(string(bcat2), `"demo.hpp"`) {
		t.Fatalf("deleted sub should remove plugin: %d %s", rcat2.StatusCode, bcat2)
	}
}
