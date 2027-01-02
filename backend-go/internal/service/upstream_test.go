package service

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
)

func TestBackupChunkReadback(t *testing.T) {
	f, e := os.CreateTemp(t.TempDir(), "archive")
	if e != nil {
		t.Fatal(e)
	}
	defer f.Close()
	src := bytes.Repeat([]byte{33}, backupChunk+3)
	dst := make([]byte, len(src))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if writeBackupChunks(ctx, f, src) != nil || readBackupChunks(ctx, f, dst) != nil || !bytes.Equal(src, dst) {
		t.Fatal("chunk boundary")
	}
	if f.Truncate(backupChunk) != nil || readBackupChunks(ctx, f, dst) == nil {
		t.Fatal("short archive accepted")
	}
	cancel()
	if !errors.Is(writeBackupChunks(ctx, f, src), context.Canceled) || !errors.Is(readBackupChunks(ctx, f, dst), context.Canceled) {
		t.Fatal("cancellation ignored")
	}
}
func TestNotifyFailover(t *testing.T) {
	ctx := context.Background()
	ips := []netip.Addr{netip.MustParseAddr("2001:4860:4860::8888"), netip.MustParseAddr("8.8.8.8")}
	calls := 0
	dial := func(c context.Context, _, addr string) (net.Conn, error) {
		calls++
		if _, ok := c.Deadline(); !ok {
			t.Fatal("unbounded dial")
		}
		if addr == "8.8.8.8:443" {
			a, b := net.Pipe()
			b.Close()
			return a, nil
		}
		return nil, errors.New("unreachable")
	}
	c, e := dialResolved(ctx, "tcp", "443", ips, false, dial)
	if e != nil || calls != 2 {
		t.Fatal(e, calls)
	}
	c.Close()
	ips[1] = netip.MustParseAddr("127.0.0.1")
	if _, e = dialResolved(ctx, "tcp", "443", ips, false, dial); e == nil || calls != 2 {
		t.Fatal("mixed-address policy changed")
	}
}
func TestWebPushRequestAndRejection(t *testing.T) {
	dir := t.TempDir()
	if e := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(make([]byte, 32))), 0600); e != nil {
		t.Fatal(e)
	}
	svc := &Service{keys: crypto.NewKeyStore(dir)}
	k, e := ecdh.P256().GenerateKey(rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	enc := base64.RawURLEncoding.EncodeToString
	data, _ := json.Marshal(map[string]any{"endpoint": "https://fcm.googleapis.com/test", "keys": map[string]string{"auth": enc(make([]byte, 16)), "p256dh": enc(k.PublicKey().Bytes())}})
	token, e := svc.keys.SealWebPushSub(data)
	if e != nil {
		t.Fatal(e)
	}
	prev := notifyHTTP
	defer func() { notifyHTTP = prev }()
	t.Setenv("PUBLIC_URL", "https://example.org")
	for _, code := range []int{201, 410, 429, 503} {
		calls := 0
		notifyHTTP = &http.Client{Transport: workerTransport(func(r *http.Request) (*http.Response, error) {
			calls++
			b, _ := io.ReadAll(r.Body)
			if r.Method != "POST" || r.Header.Get("Content-Encoding") != "aes128gcm" || r.Header.Get("Authorization") == "" || len(b) == 0 || bytes.Contains(b, []byte("mock-content")) {
				t.Fatal("invalid request")
			}
			return &http.Response{StatusCode: code, Body: io.NopCloser(strings.NewReader(""))}, nil
		})}
		got, err := svc.webDelivery(context.Background(), token, "mock-content", "id")
		if got != code || calls != 1 || (err != nil) != (code >= 400) {
			t.Fatalf("status=%d calls=%d error=%v", got, calls, err)
		}
	}
}

func TestArchiveCopyWindow(t *testing.T) {
	d := t.TempDir()
	data := bytes.Repeat([]byte{0xa5}, backupChunk+93)
	src, e := os.CreateTemp(d, "src")
	if e != nil {
		t.Fatal(e)
	}
	defer src.Close()
	if _, e = src.WriteAt(data, 0); e != nil {
		t.Fatal(e)
	}
	out, e := os.CreateTemp(d, "dest")
	if e != nil {
		t.Fatal(e)
	}
	defer out.Close()
	w := &archiveWriter{file: out}
	n, e := copyArchiveFile(context.Background(), w, src)
	if e != nil || n != int64(len(data)) || w.synced != backupChunk {
		t.Fatal(n, e, w.synced)
	}
	got, e := os.ReadFile(out.Name())
	if e != nil || !bytes.Equal(data, got) {
		t.Fatal("replica mismatch", e)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, e = copyArchiveFile(ctx, w, src); !errors.Is(e, context.Canceled) {
		t.Fatal(e)
	}
	out.Close()
	if _, e = w.Write(data); e == nil {
		t.Fatal("write failure lost")
	}
}
