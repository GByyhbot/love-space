package httpapi

import (
	"bytes"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func TestMediaFailureDiagnostics(t *testing.T) {
	f := setupFixture(t, false, false)
	srv, _ := startTestServer(t, f.dir, false)
	s := service.New(&config.Config{DataDir: f.dir}, nil, crypto.NewKeyStore(f.dir))
	now := float64(time.Now().Unix())
	u := "https://example.org/clip?key=masked-secret"
	img, e := s.SignWatchToken(service.PurposeWatchImg, map[string]any{"u": u}, 300, now)
	if e != nil {
		t.Fatal(e)
	}
	part, e := s.SignDramaPart(u, "", false, now)
	if e != nil {
		t.Fatal(e)
	}
	var buf bytes.Buffer
	prev := log.Writer()
	log.SetOutput(&buf)
	defer log.SetOutput(prev)
	for _, tc := range []struct{ path, label string }{{"/api/watch/image?t=" + img, "watch_image"}, {"/api/drama-part?t=" + part, "drama_part"}} {
		for _, code := range []int{0, 403, 502} {
			buf.Reset()
			restore := service.SetWatchHTTPTransport(roundTripFunc(func(r *http.Request) (*http.Response, error) {
				if code == 0 {
					return nil, &net.DNSError{Name: "masked-secret", Err: "name resolution failed"}
				}
				return &http.Response{Request: r, StatusCode: code, Header: http.Header{}, Body: io.NopCloser(strings.NewReader("masked-secret"))}, nil
			}))
			res, body := doReqWithHeaders(t, srv, "GET", tc.path, f.tokenA, nil, map[string]string{"X-Media-Request-ID": "0123456789abcdef0123456789abcdef"})
			restore()
			kind := "http"
			if code == 0 {
				kind = "dns"
			}
			if res.StatusCode != 502 || !strings.Contains(buf.String(), "id=0123456789abcdef0123456789abcdef") || !strings.Contains(buf.String(), "route="+tc.label) || !strings.Contains(buf.String(), "kind="+kind) || strings.Contains(buf.String()+string(body), "masked-secret") {
				t.Fatalf("unexpected diagnostics %d %s", res.StatusCode, buf.String())
			}
		}
	}
}
