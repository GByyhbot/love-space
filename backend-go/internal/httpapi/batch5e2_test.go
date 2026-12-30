package httpapi

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func TestBatch5E2DramasAllRoutes(t *testing.T) {
	service.ResetDramaCaches()
	defer service.ResetDramaCaches()

	f := setupFixture(t, false, false)
	srv, _ := startTestServer(t, f.dir, false)

	// 1. Auth boundary (401 on all 13 routes)
	for _, tc := range [][2]string{
		{"GET", "/api/drama-sources"},
		{"POST", "/api/drama-sources"},
		{"PUT", "/api/drama-sources/enabled"},
		{"PUT", "/api/drama-sources/proxy"},
		{"GET", "/api/drama-sources/diagnostics"},
		{"DELETE", "/api/drama-sources/capy"},
		{"GET", "/api/dramas/capy/hongguo"},
		{"GET", "/api/dramas/capy/hongguo/item1"},
		{"GET", "/api/drama-cover?t=abc"},
		{"GET", "/api/drama-check/capy/hongguo"},
		{"GET", "/api/dramas/capy/hongguo/item1/playback/1"},
		{"GET", "/api/dramas/capy/hongguo/item1/stream/1"},
		{"GET", "/api/drama-part?t=abc"},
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

	// 2. Reject loopback / bad base
	for _, bad := range []string{
		`{"name":"Local","base":"http://127.0.0.1:8788"}`,
		`{"name":"Meta","base":"http://169.254.169.254/latest"}`,
		`{"name":"User","base":"http://u:p@192.168.1.10:8788"}`,
		`{"name":"Ftp","base":"ftp://192.168.1.10:8788"}`,
	} {
		r, _ := doReqWithHeaders(t, srv, "POST", "/api/drama-sources", f.tokenA, []byte(bad), nil)
		if r.StatusCode != 400 {
			t.Fatalf("bad drama source %s expected 400, got %d", bad, r.StatusCode)
		}
	}

	// 3. Mock Capy upstream at LAN IP 192.168.31.95:8788
	pngCover := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 1, 2, 3, 4}
	mp4Bytes := append([]byte("\x00\x00\x00\x18ftypmp42"), bytes.Repeat([]byte("M"), 256)...)
	masterM3U8 := "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nsub.m3u8\n"
	subM3U8 := "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\nseg0.ts\n"
	segBytes := []byte{0x47, 0x40, 0x00, 0x10, 0xaa, 0xbb}
	keyBytes := bytes.Repeat([]byte{0x42}, 16)

	restore := service.SetWatchHTTPTransport(roundTripFunc(func(req *http.Request) (*http.Response, error) {
		p := req.URL.Path
		switch p {
		case "/api/v1/providers":
			return jsonResp(200, `{"providers":[{"id":"hongguo","title":"红果短剧","version":"1.0","capabilities":["browse","search","detail","playback"],"categories":[{"id":"hot","title":"热门"}]}]}`), nil
		case "/api/v1/diagnostics":
			return jsonResp(200, `{"results":{"hongguo":{"network_mode":"direct","status":"passed","checks":{"basic":"passed"}}}}`), nil
		case "/api/v1/components/catalog":
			return jsonResp(200, `{"components":[{"id":"hongguo","title":"红果短剧","backendType":"provider","backendCapabilities":["provider:hongguo@1"]},{"id":"bilibili","title":"哔哩哔哩","backendType":"builtin","backendCapabilities":["widget:universal@1"]}]}`), nil
		case "/api/v1/providers/hongguo/browse", "/api/v1/providers/hongguo/search":
			return jsonResp(200, `{"page":1,"pageCount":5,"total":100,"items":[{"id":"12345","title":"测试短剧","posterUrl":"/cover/12345.png"}]}`), nil
		case "/api/v1/providers/hongguo/items/12345":
			return jsonResp(200, `{"id":"12345","title":"测试短剧","posterUrl":"/cover/12345.png","seasons":[{"seasonNumber":1,"episodes":[{"episodeNumber":1,"title":"第1集","streamUrl":"/stream/ep1.m3u8"},{"episodeNumber":2,"title":"第2集","streamUrl":"/stream/ep2.mp4"}]}]}`), nil
		case "/cover/12345.png":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"image/png"}}, Body: io.NopCloser(bytes.NewReader(pngCover)), Request: req}, nil
		case "/stream/ep1.m3u8":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/vnd.apple.mpegurl"}}, Body: io.NopCloser(strings.NewReader(masterM3U8)), Request: req}, nil
		case "/stream/sub.m3u8":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/vnd.apple.mpegurl"}}, Body: io.NopCloser(strings.NewReader(subM3U8)), Request: req}, nil
		case "/stream/key.bin":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"application/octet-stream"}}, Body: io.NopCloser(bytes.NewReader(keyBytes)), Request: req}, nil
		case "/stream/seg0.ts":
			return &http.Response{StatusCode: 200, Header: http.Header{"Content-Type": {"video/mp2t"}}, Body: io.NopCloser(bytes.NewReader(segBytes)), Request: req}, nil
		case "/stream/ep2.mp4":
			hdr := http.Header{"Content-Type": {"video/mp4"}, "Accept-Ranges": {"bytes"}}
			if strings.HasPrefix(req.Header.Get("Range"), "bytes=0-15") {
				hdr.Set("Content-Range", "bytes 0-15/268")
				hdr.Set("Content-Length", "16")
				return &http.Response{StatusCode: 206, Header: hdr, Body: io.NopCloser(bytes.NewReader(mp4Bytes[:16])), Request: req}, nil
			}
			return &http.Response{StatusCode: 200, Header: hdr, Body: io.NopCloser(bytes.NewReader(mp4Bytes)), Request: req}, nil
		default:
			return jsonResp(404, `{"detail":"not found"}`), nil
		}
	}))
	defer restore()

	// 4. Add & duplicate & delete extra service
	ra, ba := doReqWithHeaders(t, srv, "POST", "/api/drama-sources", f.tokenA, []byte(`{"name":"Alt","base":"http://192.168.31.96:8788"}`), nil)
	if ra.StatusCode != 200 {
		t.Fatalf("add drama source failed: %d %s", ra.StatusCode, ba)
	}
	rdDup, _ := doReqWithHeaders(t, srv, "POST", "/api/drama-sources", f.tokenA, []byte(`{"name":"Alt2","base":"http://192.168.31.96:8788"}`), nil)
	if rdDup.StatusCode != 409 {
		t.Fatalf("dup base expected 409, got %d", rdDup.StatusCode)
	}
	rdel, _ := doReqWithHeaders(t, srv, "DELETE", "/api/drama-sources/alt", f.tokenA, nil, nil)
	if rdel.StatusCode != 200 {
		t.Fatalf("delete drama source failed: %d", rdel.StatusCode)
	}

	// 5. Catalog (GET /api/drama-sources) includes hongguo + builtin bilibili
	rc, bc := doReqWithHeaders(t, srv, "GET", "/api/drama-sources?refresh=true", f.tokenA, nil, nil)
	if rc.StatusCode != 200 || !strings.Contains(string(bc), `"hongguo"`) || !strings.Contains(string(bc), `"bilibili"`) {
		t.Fatalf("drama catalog failed: %d %s", rc.StatusCode, bc)
	}

	// 6. Enable/Disable & Proxy
	ren, _ := doReqWithHeaders(t, srv, "PUT", "/api/drama-sources/enabled", f.tokenA, []byte(`{"enabled":[]}`), nil)
	if ren.StatusCode != 200 {
		t.Fatalf("set drama enabled failed: %d", ren.StatusCode)
	}
	rdis, _ := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo", f.tokenA, nil, nil)
	if rdis.StatusCode != 403 {
		t.Fatalf("disabled provider expected 403, got %d", rdis.StatusCode)
	}
	_, _ = doReqWithHeaders(t, srv, "PUT", "/api/drama-sources/enabled", f.tokenA, []byte(`{"enabled":["capy:hongguo"]}`), nil)
	rprx, _ := doReqWithHeaders(t, srv, "PUT", "/api/drama-sources/proxy", f.tokenA, []byte(`{"key":"capy:hongguo","proxy_mode":"direct"}`), nil)
	if rprx.StatusCode != 200 {
		t.Fatalf("set drama proxy failed: %d", rprx.StatusCode)
	}

	// 7. List & Cover proxy
	rl, bl := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo", f.tokenA, nil, nil)
	if rl.StatusCode != 200 {
		t.Fatalf("drama list failed: %d %s", rl.StatusCode, bl)
	}
	var listRes struct {
		Items []map[string]any `json:"items"`
		Total int              `json:"total"`
	}
	_ = json.Unmarshal(bl, &listRes)
	if listRes.Total != 100 || len(listRes.Items) != 1 {
		t.Fatalf("unexpected list result: %s", bl)
	}
	posterPath, _ := listRes.Items[0]["poster"].(string)
	if !strings.HasPrefix(posterPath, "/api/drama-cover?t=") {
		t.Fatalf("expected signed LAN cover url, got %s", posterPath)
	}
	rcov, bcov := doReqWithHeaders(t, srv, "GET", posterPath, f.tokenA, nil, nil)
	if rcov.StatusCode != 200 || rcov.Header.Get("Content-Type") != "image/png" || !bytes.Equal(bcov, pngCover) {
		t.Fatalf("drama cover failed: %d ct=%s len=%d", rcov.StatusCode, rcov.Header.Get("Content-Type"), len(bcov))
	}

	// 8. Detail (must NOT leak streamUrl!)
	rdet, bdet := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo/12345", f.tokenA, nil, nil)
	if rdet.StatusCode != 200 || strings.Contains(string(bdet), "ep1.m3u8") || !strings.Contains(string(bdet), `"title":"第1集"`) {
		t.Fatalf("drama detail failed: %d %s", rdet.StatusCode, bdet)
	}

	// 9. Playback probe & HLS rewriting & part proxy chain
	rpb1, bpb1 := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo/12345/playback/1", f.tokenA, nil, nil)
	if rpb1.StatusCode != 200 || strings.TrimSpace(string(bpb1)) != `{"format":"hls"}` || rpb1.Header.Get("Cache-Control") != "no-store" {
		t.Fatalf("playback ep1 expected hls, got %d cc=%s %s", rpb1.StatusCode, rpb1.Header.Get("Cache-Control"), bpb1)
	}
	rpb2, bpb2 := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo/12345/playback/2", f.tokenA, nil, nil)
	if rpb2.StatusCode != 200 || strings.TrimSpace(string(bpb2)) != `{"format":"progressive"}` {
		t.Fatalf("playback ep2 expected progressive, got %d %s", rpb2.StatusCode, bpb2)
	}

	rst1, bst1 := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo/12345/stream/1", f.tokenA, nil, nil)
	if rst1.StatusCode != 200 || rst1.Header.Get("X-Love-Stream") != "hls" || !strings.Contains(string(bst1), "/api/drama-part?t=") {
		t.Fatalf("stream ep1 hls failed: %d hdr=%s %s", rst1.StatusCode, rst1.Header.Get("X-Love-Stream"), bst1)
	}
	// Follow sub.m3u8 part link -> should rewrite key.bin & seg0.ts
	var subLink string
	for _, ln := range strings.Split(string(bst1), "\n") {
		if strings.HasPrefix(ln, "/api/drama-part?t=") {
			subLink = ln
			break
		}
	}
	rsub, bsub := doReqWithHeaders(t, srv, "GET", subLink, f.tokenA, nil, nil)
	if rsub.StatusCode != 200 || !strings.Contains(rsub.Header.Get("Content-Type"), "mpegurl") || !strings.Contains(string(bsub), "URI=\"/api/drama-part?t=") {
		t.Fatalf("sub playlist part failed: %d ct=%s %s", rsub.StatusCode, rsub.Header.Get("Content-Type"), bsub)
	}
	var segLink string
	for _, ln := range strings.Split(string(bsub), "\n") {
		if strings.HasPrefix(ln, "/api/drama-part?t=") {
			segLink = ln
			break
		}
	}
	rseg, bseg := doReqWithHeaders(t, srv, "GET", segLink, f.tokenA, nil, nil)
	if rseg.StatusCode != 200 || !bytes.Equal(bseg, segBytes) {
		t.Fatalf("segment part failed: %d len=%d", rseg.StatusCode, len(bseg))
	}

	// Tampered part token -> 403
	rbadp, _ := doReqWithHeaders(t, srv, "GET", "/api/drama-part?t="+url.QueryEscape("bad.tok"), f.tokenA, nil, nil)
	if rbadp.StatusCode != 403 {
		t.Fatalf("tampered part token expected 403, got %d", rbadp.StatusCode)
	}

	// Progressive MP4 stream with Range header
	rst2, bst2 := doReqWithHeaders(t, srv, "GET", "/api/dramas/capy/hongguo/12345/stream/2", f.tokenA, nil, map[string]string{"Range": "bytes=0-15"})
	if rst2.StatusCode != 206 || !bytes.Equal(bst2, mp4Bytes[:16]) || rst2.Header.Get("Content-Range") != "bytes 0-15/268" {
		t.Fatalf("progressive range stream failed: %d cr=%s len=%d", rst2.StatusCode, rst2.Header.Get("Content-Range"), len(bst2))
	}

	// 10. Diagnostics (probe=true) & Check source
	rdiag, bdiag := doReqWithHeaders(t, srv, "GET", "/api/drama-sources/diagnostics?probe=true", f.tokenA, nil, nil)
	if rdiag.StatusCode != 200 || !strings.Contains(string(bdiag), `"playable":true`) {
		t.Fatalf("drama diagnostics failed: %d %s", rdiag.StatusCode, bdiag)
	}
	rchk, bchk := doReqWithHeaders(t, srv, "GET", "/api/drama-check/capy/hongguo", f.tokenA, nil, nil)
	if rchk.StatusCode != 200 || !strings.Contains(string(bchk), `"播放探测":"HLS"`) || !strings.Contains(string(bchk), `"首片有数据"`) {
		t.Fatalf("drama check failed: %d %s", rchk.StatusCode, bchk)
	}
}

func jsonResp(code int, body string) *http.Response {
	return &http.Response{
		StatusCode: code,
		Header:     http.Header{"Content-Type": {"application/json"}},
		Body:       io.NopCloser(strings.NewReader(body)),
	}
}
