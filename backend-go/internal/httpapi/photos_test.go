package httpapi

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestJSONCompressionThreshold(t *testing.T) {
	for _, size := range []int{1023, 1024, 1025} {
		for _, accept := range []bool{false, true} {
			t.Run(fmt.Sprintf("%d/gzip=%t", size, accept), func(t *testing.T) {
				rr := httptest.NewRecorder()
				payload := strings.Repeat("x", size-2)
				writeJSON(jsonWriter{rr, accept}, 200, payload)
				if (rr.Header().Get("Vary") == "Accept-Encoding") != (size >= 1024) {
					t.Fatalf("vary: %v", rr.Header())
				}
				compressed := accept && size >= 1024
				if (rr.Header().Get("Content-Encoding") == "gzip") != compressed {
					t.Fatal(rr.Header())
				}
				var reader io.Reader = rr.Body
				if compressed {
					gz, err := gzip.NewReader(reader)
					if err != nil {
						t.Fatal(err)
					}
					defer gz.Close()
					reader = gz
				}
				data, err := io.ReadAll(reader)
				if err != nil || string(data) != fmt.Sprintf("%q", payload) {
					t.Fatalf("unexpected JSON length %d, err %v", len(data), err)
				}
			})
		}
	}
}

func TestPhotoContracts(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, _ := startTestServer(t, fx.dir, false)
	resp, data := doReq(t, srv, "GET", "/api/photos?sort=", fx.tokenA)
	if resp.StatusCode != 422 || string(data) != `{"detail":"sort 只支持 upload / taken"}` {
		t.Fatal(resp.StatusCode, string(data))
	}
	for query, want := range map[string]string{
		"?limit=1":            `{"s":"upload","ht":0,"t":null,"c":300.0,"id":"m2"}`,
		"?sort=taken&limit=1": `{"s":"taken","ht":1,"t":1700000200.0,"c":200.0,"id":"m1"}`,
	} {
		_, data = doReq(t, srv, "GET", "/api/photos"+query, fx.tokenA)
		var page struct {
			Cursor string `json:"next_cursor"`
		}
		if err := json.Unmarshal(data, &page); err != nil {
			t.Fatal(err)
		}
		decoded, err := base64.RawURLEncoding.DecodeString(page.Cursor)
		if err != nil || string(decoded) != want {
			t.Fatalf("%s: %s %v", query, decoded, err)
		}
	}
	_, data = doReq(t, srv, "GET", "/api/photos/map?zoom=16", fx.tokenB)
	for _, part := range []string{`"total_with_gps":1`, `"lat":31.1979666854059`, `"lng":121.5044286589165`, `"id":"p_m1"`} {
		if !bytes.Contains(data, []byte(part)) {
			t.Fatalf("missing %s in %s", part, data)
		}
	}
	for _, tc := range []struct {
		size     int
		complete bool
	}{{1024, false}, {222, true}, {111, true}} {
		payload := fmt.Sprintf(`{"files":[{"size":%d,"digest":"%s"}]}`, tc.size, strings.Repeat("a", 64))
		req, err := http.NewRequest("POST", srv.URL+"/api/photos/duplicates", strings.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Love-Space", "1")
		req.Header.Set("Origin", srv.URL)
		req.AddCookie(&http.Cookie{Name: "love_session", Value: fx.tokenB})
		res, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(res.Body)
		res.Body.Close()
		if err != nil || res.StatusCode != 200 || string(body) != fmt.Sprintf(`{"complete":%t,"duplicates":[]}`, tc.complete) {
			t.Fatalf("size %d: %s %v", tc.size, body, err)
		}
	}
}
