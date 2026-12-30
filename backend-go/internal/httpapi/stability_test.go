package httpapi

import (
	"bufio"
	"context"
	"database/sql"
	"net/http"
	"net/http/httptest"
	"os"
	"runtime"
	"strings"
	"testing"
	"time"
)

// LOVE_TEST_SOAK=30m extends this beyond the default CI smoke test.
// The fixture sessions expire after one hour.
func TestIndependentLongSSE(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for _, sqlText := range []string{
		"CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)",
		"CREATE TABLE IF NOT EXISTS user_revisions(user_id TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)",
		"INSERT OR REPLACE INTO app_state VALUES ('content_revision',1),('chat_revision',1),('other_revision',1),('peer_revision',1),('watch_revision',1)",
	} {
		if _, err := db.Exec(sqlText); err != nil {
			t.Fatal(err)
		}
	}

	base, _ := startTestServer(t, f.dir, false)
	srv := httptest.NewUnstartedServer(base.Config.Handler)
	srv.Config.WriteTimeout = 30 * time.Second
	srv.Start()
	defer srv.Close()
	started := time.Now()
	duration := 34 * time.Second
	if raw := os.Getenv("LOVE_TEST_SOAK"); raw != "" {
		duration, err = time.ParseDuration(raw)
		if err != nil || duration < 34*time.Second || duration >= time.Hour {
			t.Fatal("invalid soak duration")
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), duration+25*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "GET", srv.URL+"/api/events", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.AddCookie(&http.Cookie{Name: "love_session", Value: f.tokenA})
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatal(resp.StatusCode)
	}
	sc := bufio.NewScanner(resp.Body)
	last := started
	for beats := 1; sc.Scan(); {
		if !strings.HasPrefix(sc.Text(), ": heartbeat") {
			continue
		}
		if time.Since(last) > 20*time.Second {
			t.Fatal("heartbeat stalled")
		}
		last = time.Now()
		for _, tok := range []string{f.tokenA, f.tokenB} {
			if r, _ := doReq(t, srv, "GET", "/api/me", tok); r.StatusCode != 200 {
				t.Fatal("session unavailable", r.StatusCode)
			}
		}
		if beats%12 == 0 || time.Since(started) >= duration {
			var m runtime.MemStats
			runtime.ReadMemStats(&m)
			t.Logf("elapsed=%v heartbeat=%d reads=%d goroutines=%d heap=%d", time.Since(started), beats, beats*2, runtime.NumGoroutine(), m.HeapAlloc)
		}
		if time.Since(started) >= duration {
			return
		}
		beats++
	}
	t.Fatal("SSE closed early", sc.Err())
}
