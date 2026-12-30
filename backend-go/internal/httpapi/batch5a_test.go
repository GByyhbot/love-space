package httpapi

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
	_ "modernc.org/sqlite"
)

func doReqWithHeaders(t *testing.T, srv *httptest.Server, method, path, token string, body []byte, hdrs map[string]string) (*http.Response, []byte) {
	t.Helper()
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, srv.URL+path, rd)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Love-Space", "1")
	if token != "" {
		req.Header.Set("Cookie", "love_session="+token)
	}
	if body != nil && hdrs["Content-Type"] == "" {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range hdrs {
		req.Header.Set(k, v)
	}
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return resp, data
}

func TestBatch5AProxyAndTrips(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL)`); err != nil {
		t.Fatal(err)
	}

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Auth 401 on all 6 routes
	for _, tc := range [][2]string{
		{"GET", "/api/admin/proxy-status"},
		{"POST", "/api/proxy"},
		{"POST", "/api/trips/road"},
		{"POST", "/api/trips/weather"},
		{"POST", "/api/trips/places"},
		{"POST", "/api/trips/plan"},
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

	// 2. GET /api/admin/proxy-status (non-admin -> 403, HTTP admin -> 403)
	r, _ := doReqWithHeaders(t, srv, "GET", "/api/admin/proxy-status", f.tokenB, nil, nil)
	if r.StatusCode != 403 {
		t.Fatalf("proxy-status non-admin expected 403, got %d", r.StatusCode)
	}
	r, _ = doReqWithHeaders(t, srv, "GET", "/api/admin/proxy-status", f.tokenA, nil, nil)
	if r.StatusCode != 403 {
		t.Fatalf("proxy-status HTTP admin expected 403, got %d", r.StatusCode)
	}

	// 3. GET /api/admin/proxy-status over trusted proxy HTTPS
	proxCfg := &config.Config{
		DataDir:         f.dir,
		ListenAddr:      "127.0.0.1:0",
		NtfyServer:      config.DefaultNtfyServerURL,
		RequestTimeout:  5 * time.Second,
		TrustedProxyIPs: map[netip.Addr]struct{}{netip.MustParseAddr("127.0.0.1"): {}},
		AllowedHosts:    []string{"love.test", "127.0.0.1"},
	}
	proxSt, err := store.Open(context.Background(), f.dir)
	if err != nil {
		t.Fatal(err)
	}
	defer proxSt.Close()
	proxSvc := service.New(proxCfg, proxSt, crypto.NewKeyStore(f.dir))
	srvProx := httptest.NewServer(NewRouter(proxCfg, proxSt, proxSvc))
	defer srvProx.Close()
	rp, bp := doReqWithHeaders(t, srvProx, "GET", "/api/admin/proxy-status", f.tokenA, nil, map[string]string{
		"X-Forwarded-Proto": "https",
		"X-Forwarded-Host":  "love.test",
		"X-Real-IP":         "203.0.113.9",
	})
	if rp.StatusCode != 200 {
		t.Fatalf("proxy-status trusted HTTPS expected 200, got %d %s", rp.StatusCode, bp)
	}
	var ps map[string]any
	_ = json.Unmarshal(bp, &ps)
	if ps["mode"] != "ip" || ps["scheme"] != "https" || ps["host"] != "love.test" || ps["client_source"] != "x-real-ip" {
		t.Fatalf("unexpected proxy-status payload: %+v", ps)
	}

	// 4. POST /api/proxy SSRF guards
	for _, tc := range []struct {
		target string
		want   int
	}{
		{"", 400},
		{"ftp://example.com/a", 400},
		{"http://user:pass@1.1.1.1/", 400},
		{"http://127.0.0.1:8080/", 403},
		{"http://192.168.1.1/", 403},
		{"http://100.100.100.200/latest/meta-data", 403},
	} {
		hdr := map[string]string{}
		if tc.target != "" {
			hdr["x-target-url"] = tc.target
		}
		rx, bx := doReqWithHeaders(t, srv, "POST", "/api/proxy", f.tokenA, []byte(`{}`), hdr)
		if rx.StatusCode != tc.want {
			t.Fatalf("proxy %q expected %d, got %d %s", tc.target, tc.want, rx.StatusCode, bx)
		}
	}
	t.Setenv("AI_PROXY_ALLOW_HOSTS", "api.openai.com")
	rx, _ := doReqWithHeaders(t, srv, "POST", "/api/proxy", f.tokenA, []byte(`{}`), map[string]string{"x-target-url": "https://1.1.1.1/v1"})
	if rx.StatusCode != 403 {
		t.Fatalf("proxy allowlist deny expected 403, got %d", rx.StatusCode)
	}
	t.Setenv("AI_PROXY_ALLOW_HOSTS", "")

	// 5. Trips validation (422) and missing env (503)
	t.Setenv("AMAP_WEB_KEY", "")
	t.Setenv("TRIP_AI_KEY", "")
	t.Setenv("TRIP_AI_URL", "")
	t.Setenv("TRIP_AI_MODEL", "")

	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/trips/weather", f.tokenA, []byte(`{"city":"bad"}`), nil); r.StatusCode != 422 {
		t.Fatalf("weather bad city expected 422, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/trips/weather", f.tokenA, []byte(`{"city":"110000"}`), nil); r.StatusCode != 503 {
		t.Fatalf("weather missing key expected 503, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/trips/road", f.tokenA, []byte(`{"origin":{"lng":121,"lat":31},"destination":{"lng":121.1,"lat":31.1},"mode":"步行"}`), nil); r.StatusCode != 503 {
		t.Fatalf("road missing key expected 503, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/trips/places", f.tokenA, []byte(`{"keyword":"西湖"}`), nil); r.StatusCode != 503 {
		t.Fatalf("places missing key expected 503, got %d", r.StatusCode)
	}
	if r, _ := doReqWithHeaders(t, srv, "POST", "/api/trips/plan", f.tokenA, []byte(`{"destination":"杭州","days":2}`), nil); r.StatusCode != 503 {
		t.Fatalf("plan missing env expected 503, got %d", r.StatusCode)
	}

	// 6. Mock Amap upstream happy paths
	amapSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/v5/direction/"):
			_, _ = w.Write([]byte(`{"status":"1","route":{"paths":[{"distance":"1200","cost":{"duration":"900"},"steps":[{"polyline":"121.0,31.0;121.01,31.01;"}]}]}}`))
		case r.URL.Path == "/v3/weather/weatherInfo":
			_, _ = w.Write([]byte(`{"status":"1","forecasts":[{"city":"杭州市","casts":[{"date":"2026-12-30","dayweather":"晴","nightweather":"多云","daytemp":"12","nighttemp":"4"}]}]}`))
		case r.URL.Path == "/v3/place/text":
			_, _ = w.Write([]byte(`{"status":"1","pois":[{"name":"西湖","adcode":"330106","cityname":"杭州市","adname":"西湖区","address":"西湖风景区","location":"120.15,30.25"}]}`))
		}
	}))
	defer amapSrv.Close()
	t.Setenv("AMAP_WEB_KEY", "test-key")
	t.Setenv("AMAP_API_BASE", amapSrv.URL)

	if r, b := doReqWithHeaders(t, srv, "POST", "/api/trips/road", f.tokenA, []byte(`{"origin":{"lng":121,"lat":31},"destination":{"lng":121.01,"lat":31.01},"mode":"步行"}`), nil); r.StatusCode != 200 || !strings.Contains(string(b), `"meters":1200`) {
		t.Fatalf("road mock failed: %d %s", r.StatusCode, b)
	}
	if r, b := doReqWithHeaders(t, srv, "POST", "/api/trips/weather", f.tokenA, []byte(`{"city":"330100"}`), nil); r.StatusCode != 200 || !strings.Contains(string(b), `"杭州市"`) {
		t.Fatalf("weather mock failed: %d %s", r.StatusCode, b)
	}
	if r, b := doReqWithHeaders(t, srv, "POST", "/api/trips/places", f.tokenA, []byte(`{"keyword":"西湖"}`), nil); r.StatusCode != 200 || !strings.Contains(string(b), `"330106"`) {
		t.Fatalf("places mock failed: %d %s", r.StatusCode, b)
	}

	// 7. Mock Trip AI upstream (normal with <think> + ```json, plus outline)
	aiSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		if strings.Contains(string(raw), "outline") {
			_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"{\"route\":[\"杭州—乌镇\",\"苏州—上海\"]}"}}]}`))
			return
		}
		resp := map[string]any{
			"choices": []map[string]any{
				{"message": map[string]any{
					"content": "<think>thinking</think>\n```json\n{\"stops\":[{\"day\":1,\"time\":\"9:00\",\"name\":\"西湖\",\"note\":\"早点去\",\"mode\":\"步行\",\"minutes\":15,\"stay\":120}]}\n```",
				}},
			},
		}
		_ = json.NewEncoder(w).Encode(resp)
	}))
	defer aiSrv.Close()
	t.Setenv("TRIP_AI_KEY", "sk-test")
	t.Setenv("TRIP_AI_URL", aiSrv.URL+"/v1")
	t.Setenv("TRIP_AI_MODEL", "gpt-test")
	t.Setenv("TRIP_AI_ALLOW_HTTP", "1")

	if r, b := doReqWithHeaders(t, srv, "POST", "/api/trips/plan", f.tokenA, []byte(`{"destination":"杭州","days":1}`), nil); r.StatusCode != 200 || !strings.Contains(string(b), `"time":"09:00"`) || !strings.Contains(string(b), `"source":"AI"`) {
		t.Fatalf("plan normal mock failed: %d %s", r.StatusCode, b)
	}
	if r, b := doReqWithHeaders(t, srv, "POST", "/api/trips/plan", f.tokenA, []byte(`{"destination":"江浙沪","days":7,"stage":"outline","total_days":10}`), nil); r.StatusCode != 200 || !strings.Contains(string(b), `"杭州—乌镇"`) {
		t.Fatalf("plan outline mock failed: %d %s", r.StatusCode, b)
	}
}
