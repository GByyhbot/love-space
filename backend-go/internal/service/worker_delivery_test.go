package service

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
)

type workerTransport func(*http.Request) (*http.Response, error)

func (w workerTransport) RoundTrip(r *http.Request) (*http.Response, error) { return w(r) }
func TestWorkerNotificationFormats(t *testing.T) {
	// The fake transport consumes every request; even negative cases never contact a provider.
	old := notifyHTTP
	defer func() { notifyHTTP = old }()
	t.Setenv("PUBLIC_URL", "https://example.invalid")
	for _, tc := range []struct{ kind, response string }{
		{"bark", "{\"code\":200}"}, {"serverchan", "{\"code\":0}"}, {"wecom", "{\"errcode\":0}"},
		{"pushplus", "{\"code\":200}"}, {"telegram", "{\"ok\":true}"}, {"dingtalk", "{\"errcode\":0}"},
		{"feishu", "{\"StatusCode\":0}"}, {"webhook", "{}"}, {"ntfy", "{}"},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			cfg := map[string]any{"host": "https://example.invalid", "topic": "unit", "token": "123:fake", "key": "demo", "secret": "SEC-test", "url": "https://example.invalid/send", "chat_id": "-1"}
			if tc.kind == "wecom" {
				cfg["url"] = "https://qyapi.weixin.qq.com/example"
			}
			called := false
			notifyHTTP = &http.Client{Transport: workerTransport(func(r *http.Request) (*http.Response, error) {
				called = true
				b, e := io.ReadAll(r.Body)
				if e != nil {
					t.Fatal(e)
				}
				if r.Header.Get("Idempotency-Key") != "id" || r.Method != "POST" || r.URL.Scheme != "https" {
					t.Fatal("missing request protection")
				}
				if tc.kind == "ntfy" {
					if string(b) != "title\nbody\nhttps://example.invalid" || r.Header.Get("Tags") != "heart" {
						t.Fatal("ntfy payload")
					}
				} else if !json.Valid(b) {
					t.Fatal("expected JSON")
				}
				if tc.kind == "webhook" && r.Header.Get("Authorization") != "Bearer 123:fake" {
					t.Fatal("webhook auth")
				}
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(tc.response))}, nil
			})}
			if e := sendChannel(context.Background(), tc.kind, cfg, "title", "body", "id"); e != nil || !called {
				t.Fatalf("%v", e)
			}
		})
	}
}

func TestWorkerChannelKeyRoundTrip(t *testing.T) {
	dir := t.TempDir()
	if e := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(make([]byte, 32))), 0600); e != nil {
		t.Fatal(e)
	}
	keys := crypto.NewKeyStore(dir)
	secret := []byte("{\"token\":\"test\"}")
	token, e := keys.SealChannelConfig(secret)
	if e != nil {
		t.Fatal(e)
	}
	got, e := keys.OpenChannel(token)
	if e != nil || string(got) != string(secret) {
		t.Fatal("channel key mismatch")
	}
	if _, e = keys.OpenWebPushSub(token); e == nil {
		t.Fatal("purpose confusion")
	}
}
func TestReapInterruptedIgnoresFreshAndForeign(t *testing.T) {
	dir := t.TempDir()
	s := Service{cfg: &config.Config{DataDir: dir}}
	for _, name := range []string{".building-123", ".building-456", ".building-personal", ".building-invalid!", ".building-abc12345", "keep"} {
		p := filepath.Join(dir, "backups", name)
		if e := os.MkdirAll(p, 0700); e != nil {
			t.Fatal(e)
		}
		if name != ".building-personal" {
			if e := os.WriteFile(filepath.Join(p, ".love-backup-lock"), nil, 0600); e != nil {
				t.Fatal(e)
			}
		}
		if name != ".building-456" {
			old := time.Now().Add(-2 * time.Hour)
			if e := os.Chtimes(p, old, old); e != nil {
				t.Fatal(e)
			}
		}
	}
	if e := s.reapInterrupted(); e != nil {
		t.Fatal(e)
	}
	list, e := os.ReadDir(filepath.Join(dir, "backups"))
	if e != nil || len(list) != 4 || list[0].Name() != ".building-456" || list[1].Name() != ".building-invalid!" || list[2].Name() != ".building-personal" {
		t.Fatalf("%v %v", list, e)
	}
}
