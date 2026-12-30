package httpapi

import (
	"net/http"
	"strings"
	"testing"
)

func TestProxyOriginBeforeAuth(t *testing.T) {
	f := setupFixture(t, false, false)
	srv, _ := startTestServer(t, f.dir, false)
	for _, tc := range []struct {
		origins []string
		code    int
	}{
		{nil, 401}, {[]string{srv.URL}, 401}, {[]string{"https://invalid.example"}, 403}, {[]string{srv.URL, srv.URL}, 403},
	} {
		req, err := http.NewRequest("POST", srv.URL+"/api/proxy", nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header["Origin"] = tc.origins
		resp, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != tc.code {
			t.Errorf("origins %q: got %d want %d", tc.origins, resp.StatusCode, tc.code)
		}
	}
	for _, token := range []string{f.tokenA, f.tokenB} {
		r, b := doWriteReq(t, srv, "POST", "/api/proxy", token, "{}", true, "https://invalid.example")
		if r.StatusCode != 403 || !strings.Contains(string(b), "来源校验失败") {
			t.Error("invalid origin was not rejected before dispatch")
		}
	}
}
