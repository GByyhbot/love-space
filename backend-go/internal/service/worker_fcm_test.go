package service

import (
	"bytes"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func TestFCMConfig(t *testing.T) {
	t.Setenv("WEBPUSH_FCM_PROXY", "")
	t.Setenv("WEBPUSH_FCM_FALLBACK", "")
	t.Setenv("HTTPS_PROXY", "http://invalid.invalid:3128")
	if c, e := webPushClient(fcmHost); e != nil || c != notifyHTTP {
		t.Fatal("default changed")
	}
	for _, v := range []string{"ftp://invalid", "http://a:0", "https://a:65536", "http://a/path", "https://secret@", "http://name:password@a", "http://a?key=abc", "http://a#secret"} {
		t.Setenv("WEBPUSH_FCM_PROXY", v)
		if _, e := webPushClient(fcmHost); e != errFCMConfig {
			t.Fatal("invalid config accepted")
		}
	}
	if c, e := webPushClient("x.push.services.mozilla.com"); e != nil || c != notifyHTTP {
		t.Fatal("unrelated provider changed")
	}
	t.Setenv("WEBPUSH_FCM_PROXY", "https://test:example@proxy.test:443")
	c, e := webPushClient(fcmHost)
	if e != nil {
		t.Fatal(e)
	}
	for _, v := range []string{"https://other.example/", "http://fcm.googleapis.com/", "https://fcm.googleapis.com:444/"} {
		req, _ := http.NewRequest("POST", v, nil)
		if _, e := c.Transport.(*http.Transport).Proxy(req); e == nil {
			t.Fatal("destination not restricted")
		}
	}
	t.Setenv("WEBPUSH_FCM_FALLBACK", "yes")
	if _, e := webPushClient(fcmHost); e == nil {
		t.Fatal("bad mode")
	}
}
func TestFCMTunnelPolicy(t *testing.T) {
	for _, tc := range []struct {
		mode      string
		status    int
		wantCalls int
	}{
		{"off", 503, 0}, {"", 502, 0}, {"direct", 407, 0}, {"direct", 403, 0}, {"direct", 502, 1}, {"direct", 503, 1}, {"direct", 504, 1}, {"direct", 0, 1},
	} {
		var hits atomic.Int32
		proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			hits.Add(1)
			if r.Method != "CONNECT" || r.Host != "fcm.googleapis.com:443" || r.Header.Get("Authorization") != "" || r.ContentLength > 0 {
				t.Error("proxy saw unexpected request")
			}
			w.WriteHeader(tc.status)
		}))
		if tc.status == 0 {
			proxy.Close()
		}
		t.Setenv("WEBPUSH_FCM_PROXY", proxy.URL)
		t.Setenv("WEBPUSH_FCM_FALLBACK", tc.mode)
		c, e := webPushClient(fcmHost)
		if e != nil {
			t.Fatal(e)
		}
		calls := 0
		if f, ok := c.Transport.(fcmFallback); ok {
			f.direct = workerTransport(func(r *http.Request) (*http.Response, error) {
				calls++
				b, _ := io.ReadAll(r.Body)
				r.Body.Close()
				if string(b) != "content" || r.Header.Get("Proxy-Authorization") != "" {
					t.Fatal("bad replay")
				}
				return &http.Response{StatusCode: 201, Body: http.NoBody}, nil
			})
			c.Transport = f
		}
		res, e := c.Post("https://fcm.googleapis.com/test", "application/octet-stream", bytes.NewBufferString("content"))
		proxy.Close()
		if res != nil {
			res.Body.Close()
		}
		wantHits := int32(1)
		if tc.status == 0 {
			wantHits = 0
		}
		if hits.Load() != wantHits || calls != tc.wantCalls || (e == nil) != (calls == 1) {
			t.Fatalf("CONNECT %d mode %q calls %d err %v", tc.status, tc.mode, calls, e)
		}
	}
}
func TestFCMNoReplay(t *testing.T) {
	for _, err := range []error{nil, io.ErrUnexpectedEOF, errors.New("timeout")} {
		req, _ := http.NewRequest("POST", "https://fcm.googleapis.com/send", strings.NewReader("content"))
		f := fcmFallback{workerTransport(func(r *http.Request) (*http.Response, error) {
			r.Body.Close()
			if err != nil {
				return nil, err
			}
			return &http.Response{StatusCode: 503, Body: http.NoBody}, nil
		}), workerTransport(func(*http.Request) (*http.Response, error) { t.Fatal("post repeated"); return nil, nil })}
		f.RoundTrip(req)
	}
}
