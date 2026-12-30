package httpapi

import (
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/go-chi/chi/v5"
)

// The contract scanner consumes this same inventory. Walk the live router so
// adding a handler without a migration decision fails even if it has no tests.
func TestRouteInventoryAndSessionBoundary(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, st := startServerWithHPP(t, fx.dir, false, true)
	data, err := os.ReadFile("testdata/routes.txt")
	if err != nil {
		t.Fatal(err)
	}
	expected := strings.Split(strings.TrimSpace(strings.ReplaceAll(string(data), "\r", "")), "\n")
	var routes []string
	err = chi.Walk(srv.Config.Handler.(chi.Routes), func(method, path string, _ http.Handler, _ ...func(http.Handler) http.Handler) error {
		routes = append(routes, method+" "+path)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(routes)
	if !slices.Equal(routes, expected) {
		t.Fatalf("route inventory changed: %v", routes)
	}

	for _, route := range routes {
		method, path, _ := strings.Cut(route, " ")
		path = strings.ReplaceAll(path, "{rid}", "p_normal")
		for _, cookie := range []string{"", "love_session=" + fx.expired, "love_session=" + fx.tokenA + "; love_session=" + fx.expired} {
			r := httptest.NewRequest(method, "http://127.0.0.1"+path, nil)
			r.RemoteAddr = "127.0.0.1:1234"
			r.Header.Set("X-Love-Space", "1")
			if cookie != "" {
				r.Header.Set("Cookie", cookie)
			}
			w := httptest.NewRecorder()
			srv.Config.Handler.ServeHTTP(w, r)
			if path == "/healthz" || path == "/health" || path == "/api/routes" || path == "/api/status" {
				if w.Code != 200 {
					t.Fatalf("probe status %s -> %d", path, w.Code)
				}
				continue
			}
			if path == "/apk/download" {
				if w.Code != 302 {
					t.Fatalf("apk/download expected 302, got %d", w.Code)
				}
				continue
			}
			if path == "/" || path == "/manifest.webmanifest" ||
				path == "/static/*" || path == "/pose-gallery" || path == "/pose-gallery/*" ||
				path == "/assets/*" || path == "/data/*" || path == "/img/*" || path == "/thumbs/*" {
				if w.Code != 200 && w.Code != 404 {
					t.Fatalf("%s unexpected status %d", path, w.Code)
				}
				continue
			}
			if route == "POST /api/setup" || route == "POST /api/login" || route == "POST /api/join" {
				if w.Code != 422 || w.Header().Get("Cache-Control") != "no-store" {
					t.Fatalf("%s: expected 422 (no-store), got %d (%s)", route, w.Code, w.Header().Get("Cache-Control"))
				}
				continue
			}
			wantCC := "no-store"
			if path == "/api/events" {
				wantCC = "no-cache"
			} else if strings.HasPrefix(path, "/media/") {
				wantCC = "private, max-age=0, must-revalidate"
			}
			if w.Code != 401 || w.Header().Get("Cache-Control") != wantCC ||
				w.Body.String() != `{"detail":"请先登录"}` {
				t.Fatalf("%s: expected 401 (%s), got %d (%s)", route, wantCC, w.Code, w.Header().Get("Cache-Control"))
			}
		}
	}
	var token string
	var expires float64
	if err := st.MainDB().QueryRow("SELECT token,expires FROM sessions WHERE user_id=? ORDER BY expires DESC LIMIT 1", "uA").Scan(&token, &expires); err != nil {
		t.Fatal(err)
	}
	for _, delta := range []float64{-1, 0, 1} {
		user, err := st.AuthenticateSession(t.Context(), token, expires+delta)
		if err != nil || (user != nil) != (delta < 0) {
			t.Fatalf("expiry boundary %v: %v", delta, err)
		}
	}
}

func TestDisabledHPPInventory(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, _ := startTestServer(t, fx.dir, false)
	read := func(file string) []string {
		data, err := os.ReadFile("testdata/" + file)
		if err != nil {
			t.Fatal(err)
		}
		return strings.Split(strings.TrimSpace(strings.ReplaceAll(string(data), "\r", "")), "\n")
	}
	all, hpp := read("routes.txt"), read("hpp.txt")
	var expected, actual []string
	for _, key := range all {
		if !slices.Contains(hpp, key) {
			expected = append(expected, key)
		}
	}
	if len(expected)+len(hpp) != len(all) {
		t.Fatal("invalid HPP subset")
	}
	err := chi.Walk(srv.Config.Handler.(chi.Routes), func(method, path string, _ http.Handler, _ ...func(http.Handler) http.Handler) error {
		actual = append(actual, method+" "+path)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(actual)
	if !slices.Equal(actual, expected) {
		t.Fatalf("HPP off: %v", actual)
	}
	for _, key := range hpp {
		m, path, _ := strings.Cut(key, " ")
		r, _ := doWriteReq(t, srv, m, path, fx.tokenA, "", true, "")
		if r.StatusCode != 404 {
			t.Errorf("%s disabled: %d", key, r.StatusCode)
		}
	}
}

func TestWriteOriginBothUsers(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, _ := startServerWithHPP(t, fx.dir, false, true)
	checked := 0
	err := chi.Walk(srv.Config.Handler.(chi.Routes), func(method, path string, _ http.Handler, _ ...func(http.Handler) http.Handler) error {
		switch method {
		case "POST", "PUT", "DELETE", "PATCH":
		default:
			return nil
		}
		for _, token := range []string{fx.tokenA, fx.tokenB} {
			resp, b := doWriteReq(t, srv, method, path, token, "{}", true, "https://invalid.example")
			if resp.StatusCode != 403 || !strings.Contains(string(b), "来源校验失败") {
				t.Errorf("%s %s: origin %d", method, path, resp.StatusCode)
			}
			if path != "/api/proxy" {
				resp, b = doWriteReq(t, srv, method, path, token, "{}", false, "")
				if resp.StatusCode != 403 || !strings.Contains(string(b), "请求校验失败") {
					t.Errorf("%s %s: header %d", method, path, resp.StatusCode)
				}
			}
		}
		checked++
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if checked == 0 {
		t.Fatal("no writes")
	}
	t.Logf("checked %d write routes with two accounts", checked)
}
