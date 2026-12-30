package httpapi

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func TestBatch4BRoutesTypingAndSSE(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = db.Exec(`CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)`)
	_, _ = db.Exec(`CREATE TABLE IF NOT EXISTS user_revisions(user_id TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)`)
	_, _ = db.Exec(`INSERT OR REPLACE INTO app_state VALUES ('content_revision', 1)`)
	_, _ = db.Exec(`INSERT OR REPLACE INTO app_state VALUES ('chat_revision', 1)`)
	_, _ = db.Exec(`INSERT OR REPLACE INTO app_state VALUES ('other_revision', 1)`)
	_, _ = db.Exec(`INSERT OR REPLACE INTO app_state VALUES ('peer_revision', 1)`)
	_, _ = db.Exec(`INSERT OR REPLACE INTO app_state VALUES ('watch_revision', 1)`)
	_ = db.Close()

	srv, _ := startTestServer(t, f.dir, false)

	// 1. GET /api/routes (public, no auth required)
	rRoutes, bRoutes := doReq(t, srv, "GET", "/api/routes", "")
	if rRoutes.StatusCode != 200 || !strings.Contains(string(bRoutes), "love-space.iepose.cn") || !strings.Contains(string(bRoutes), "Cloudflare") {
		t.Fatalf("GET /api/routes failed: %d %s", rRoutes.StatusCode, bRoutes)
	}

	// 2. Open SSE stream for uA
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, "GET", srv.URL+"/api/events", nil)
	req.AddCookie(&http.Cookie{Name: "love_session", Value: f.tokenA})
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || !strings.HasPrefix(resp.Header.Get("Content-Type"), "text/event-stream") || resp.Header.Get("Cache-Control") != "no-cache" {
		t.Fatalf("SSE header mismatch: %d ct=%s cc=%s", resp.StatusCode, resp.Header.Get("Content-Type"), resp.Header.Get("Cache-Control"))
	}

	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 0, 8192), 16384)
	readEventLine := func(wantPrefix string) string {
		t.Helper()
		for scanner.Scan() {
			ln := scanner.Text()
			if strings.HasPrefix(ln, wantPrefix) {
				return ln
			}
		}
		t.Fatalf("SSE stream ended before %q (err=%v)", wantPrefix, scanner.Err())
		return ""
	}

	if got := readEventLine("retry:"); got != "retry: 3000" {
		t.Fatalf("expected retry: 3000, got %q", got)
	}
	if pad := readEventLine(": padding"); len(pad) < 2050 {
		t.Fatalf("expected >=2KB padding comment, got len=%d", len(pad))
	}

	// 3. uB sets typing=true -> uA receives instant SSE event (<500ms)
	start := time.Now()
	rTyp, bTyp := doWriteReq(t, srv, "POST", "/api/typing", f.tokenB, `{"typing":true}`, true, "")
	if rTyp.StatusCode != 200 {
		t.Fatalf("typing=true failed: %d %s", rTyp.StatusCode, bTyp)
	}
	dataLine := readEventLine("data: ")
	if time.Since(start) > 2*time.Second {
		t.Fatalf("typing wake took too long: %v", time.Since(start))
	}
	var ev map[string]any
	if err := json.Unmarshal([]byte(strings.TrimPrefix(dataLine, "data: ")), &ev); err != nil {
		t.Fatal(err)
	}
	if ev["typing"] != true || ev["refresh"] != false {
		t.Fatalf("unexpected typing=true event: %+v", ev)
	}
	if len(strings.Split(ev["rev"].(string), ":")) != 8 {
		t.Fatalf("expected 8-segment rev signature, got %q", ev["rev"])
	}

	// 4. uB sets typing=false -> uA receives typing:false
	if r, _ := doWriteReq(t, srv, "POST", "/api/typing", f.tokenB, `{"typing":false}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("typing=false failed: %d", r.StatusCode)
	}
	dataLine2 := readEventLine("data: ")
	var ev2 map[string]any
	_ = json.Unmarshal([]byte(strings.TrimPrefix(dataLine2, "data: ")), &ev2)
	if ev2["typing"] != false {
		t.Fatalf("expected typing=false event, got %+v", ev2)
	}

	// 5. uB creates a chat message -> instant write-commit wake with refresh:true!
	if r, b := doWriteReq(t, srv, "POST", "/api/records", f.tokenB, `{"kind":"chat","body":{"content":"hi sse"}}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("chat create failed: %d %s", r.StatusCode, b)
	}
	dataLine3 := readEventLine("data: ")
	var ev3 map[string]any
	_ = json.Unmarshal([]byte(strings.TrimPrefix(dataLine3, "data: ")), &ev3)
	if ev3["refresh"] != true {
		t.Fatalf("expected refresh=true on chat create, got %+v", ev3)
	}
}
