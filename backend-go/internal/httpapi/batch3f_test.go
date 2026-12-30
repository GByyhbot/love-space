package httpapi

import (
	"database/sql"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
)

func TestBatch3FWriteEndpoints(t *testing.T) {
	f := setupFixture(t, false, false)

	// Prepare bubbles, tmp resume files, auth_attempts, channels, deliveries, webpush tables.
	bubbleDir := filepath.Join(f.dir, "bubbles", "p1")
	if err := os.MkdirAll(bubbleDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bubbleDir, "1000.png"), []byte("png"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bubbleDir, "1000-r.png"), []byte("png"), 0o644); err != nil {
		t.Fatal(err)
	}

	tmpDir := filepath.Join(f.dir, "tmp")
	if err := os.MkdirAll(tmpDir, 0o755); err != nil {
		t.Fatal(err)
	}
	staleHex := strings.Repeat("a", 64)
	freshHex := strings.Repeat("b", 64)
	stalePart := filepath.Join(tmpDir, "resume-"+staleHex+".part")
	staleDone := filepath.Join(tmpDir, "resume-"+staleHex+".done")
	freshPart := filepath.Join(tmpDir, "resume-"+freshHex+".part")
	_ = os.WriteFile(stalePart, []byte("1234567890"), 0o644)
	_ = os.WriteFile(staleDone, []byte("done"), 0o644)
	_ = os.WriteFile(freshPart, []byte("1234"), 0o644)
	oldTime := time.Now().Add(-2 * time.Hour)
	_ = os.Chtimes(stalePart, oldTime, oldTime)
	_ = os.Chtimes(staleDone, oldTime, oldTime)

	hashB, err := crypto.PasswordHash("oldpassword12", 10)
	if err != nil {
		t.Fatal(err)
	}

	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}
	mustExec(`CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS webpush_subscriptions(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, endpoint_hash TEXT NOT NULL UNIQUE, payload TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS webpush_outbox(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL, subscription_id TEXT NOT NULL, user_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT, UNIQUE(notice_id,subscription_id))`)
	mustExec(`CREATE TABLE IF NOT EXISTS channels(id TEXT PRIMARY KEY, owner TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, config TEXT NOT NULL, events TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, quiet_start INTEGER NOT NULL DEFAULT 22, quiet_end INTEGER NOT NULL DEFAULT 8, interval INTEGER NOT NULL DEFAULT 300)`)
	mustExec(`CREATE TABLE IF NOT EXISTS deliveries(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL, channel_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT, UNIQUE(notice_id, channel_id))`)
	mustExec(`CREATE TABLE IF NOT EXISTS push_outbox(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL UNIQUE, user_id TEXT NOT NULL, topic TEXT NOT NULL, title TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT)`)
	mustExec(`UPDATE users SET password=? WHERE id='uB'`, hashB)
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	srv, _ := startTestServer(t, f.dir, false)
	send := func(method, path, token string, payload any) (int, string) {
		t.Helper()
		raw := ""
		if payload != nil {
			b, _ := json.Marshal(payload)
			raw = string(b)
		}
		resp, body := doWriteReq(t, srv, method, path, token, raw, true, "")
		return resp.StatusCode, string(body)
	}

	// 1. PUT /api/profile
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob", "bubble_skin": "p1/1000-r.png"}); code != 422 {
		t.Fatalf("mirrored bubble skin want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob", "bubble_fg": "pink"}); code != 422 {
		t.Fatalf("bad bubble fg want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob2", "bubble_skin": "p1/1000.png", "bubble_fg": "light", "bubble_swap": true}); code != 200 {
		t.Fatalf("profile bubble save want 200 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob2", "bubble_skin": ""}); code != 200 {
		t.Fatalf("profile bubble clear want 200 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob2", "old_password": "wrong", "new_password": "newpassword123"}); code != 403 {
		t.Fatalf("wrong old password want 403 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob2", "old_password": "oldpassword12", "new_password": "short"}); code != 422 {
		t.Fatalf("short new password want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/profile", f.tokenB, map[string]any{"name": "Bob2", "old_password": "oldpassword12", "new_password": "newpassword123"}); code != 200 || !strings.Contains(body, `"login_required":true`) {
		t.Fatalf("password change mismatch: %d %s", code, body)
	}
	// Session wiped after password change.
	if code, _ := send("POST", "/api/webpush/test", f.tokenB, nil); code != 401 {
		t.Fatalf("expected session wiped (401) got %d", code)
	}

	// Re-insert session for uB for remaining tests.
	db, _ = sql.Open("sqlite", f.dbPath)
	_, _ = db.Exec(`INSERT INTO sessions VALUES (?,?,?)`, crypto.DigestToken(f.tokenB), "uB", f.nowSec+3600)
	_ = db.Close()

	// 2. Album lock password & verify
	if code, body := send("POST", "/api/album-lock/verify", f.tokenA, map[string]any{"scope": "shared", "password": "1234"}); code != 422 {
		t.Fatalf("verify unset album lock want 422 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/album-lock/password", f.tokenA, map[string]any{"scope": "bogus", "password": "1234"}); code != 422 {
		t.Fatalf("bad scope want 422 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/album-lock/password", f.tokenA, map[string]any{"scope": "shared", "password": "12"}); code != 422 {
		t.Fatalf("short lock password want 422 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/album-lock/password", f.tokenA, map[string]any{"scope": "shared", "password": "2468"}); code != 200 || !strings.Contains(body, `"shared_configured":true`) {
		t.Fatalf("set album lock want 200 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/album-lock/password", f.tokenA, map[string]any{"scope": "shared", "password": "9999", "old_password": "wrong"}); code != 403 {
		t.Fatalf("change lock wrong old want 403 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/album-lock/verify", f.tokenA, map[string]any{"scope": "shared", "password": "0000"}); code != 200 || !strings.Contains(body, `"ok":false`) {
		t.Fatalf("verify wrong want 200 ok:false got %d %s", code, body)
	}
	if code, body := send("POST", "/api/album-lock/verify", f.tokenA, map[string]any{"scope": "shared", "password": "2468"}); code != 200 || !strings.Contains(body, `"ok":true`) {
		t.Fatalf("verify correct want 200 ok:true got %d %s", code, body)
	}

	// 3. Personal wishes create & unlock
	code, wishBody := send("POST", "/api/personal-wishes", f.tokenA, map[string]any{
		"title": "旅行心愿", "content": "一起去看极光", "password": "wishpw1", "client_id": "cw-1",
	})
	if code != 200 {
		t.Fatalf("create wish want 200 got %d %s", code, wishBody)
	}
	var wishObj map[string]any
	_ = json.Unmarshal([]byte(wishBody), &wishObj)
	wishID := wishObj["id"].(string)

	// Duplicate client_id returns same wish.
	if c2, b2 := send("POST", "/api/personal-wishes", f.tokenA, map[string]any{
		"title": "旅行心愿", "content": "一起去看极光", "password": "wishpw1", "client_id": "cw-1",
	}); c2 != 200 || !strings.Contains(b2, wishID) {
		t.Fatalf("idempotent wish mismatch: %d %s", c2, b2)
	}
	// Duplicate password across wishes rejected.
	if c2, b2 := send("POST", "/api/personal-wishes", f.tokenB, map[string]any{
		"title": "另一条", "content": "内容", "password": "wishpw1",
	}); c2 != 422 {
		t.Fatalf("dup wish password want 422 got %d %s", c2, b2)
	}
	// Unlock wrong password -> 403, then right password -> 200 & cached for partner.
	if c2, b2 := send("POST", "/api/personal-wishes/"+wishID+"/unlock", f.tokenB, map[string]any{"password": "wrongpw"}); c2 != 403 {
		t.Fatalf("wrong wish unlock want 403 got %d %s", c2, b2)
	}
	if c2, b2 := send("POST", "/api/personal-wishes/"+wishID+"/unlock", f.tokenB, map[string]any{"password": "wishpw1"}); c2 != 200 || !strings.Contains(b2, "一起去看极光") {
		t.Fatalf("wish unlock want 200 got %d %s", c2, b2)
	}
	// Subsequent unlock by uB works without correct password (readers_sealed).
	if c2, b2 := send("POST", "/api/personal-wishes/"+wishID+"/unlock", f.tokenB, map[string]any{"password": "any"}); c2 != 200 || !strings.Contains(b2, "一起去看极光") {
		t.Fatalf("cached wish unlock want 200 got %d %s", c2, b2)
	}

	// 4. POST /api/storage/clear-partials
	if c2, b2 := send("POST", "/api/storage/clear-partials", f.tokenB, nil); c2 != 403 {
		t.Fatalf("non-admin clear-partials want 403 got %d %s", c2, b2)
	}
	if c2, b2 := send("POST", "/api/storage/clear-partials", f.tokenA, nil); c2 != 200 || !strings.Contains(b2, `"removed":10`) || !strings.Contains(b2, `"count":1`) {
		t.Fatalf("admin clear-partials mismatch: %d %s", c2, b2)
	}
	if _, err := os.Stat(stalePart); !os.IsNotExist(err) {
		t.Fatalf("stale part should be removed")
	}
	if _, err := os.Stat(staleDone); !os.IsNotExist(err) {
		t.Fatalf("stale done should be removed")
	}
	if _, err := os.Stat(freshPart); err != nil {
		t.Fatalf("fresh part must stay: %v", err)
	}

	// 5. POST /api/channels & /api/channels/{cid}/test
	if c2, b2 := send("POST", "/api/channels", f.tokenA, map[string]any{"kind": "wecom", "name": "Bad", "config": map[string]any{"url": "https://evil.example/hook"}}); c2 != 422 {
		t.Fatalf("bad wecom host want 422 got %d %s", c2, b2)
	}
	cCh, bCh := send("POST", "/api/channels", f.tokenA, map[string]any{
		"kind":   "wecom",
		"name":   "群机器人",
		"config": map[string]any{"url": "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=dummy"},
		"events": []string{"chat", "comment"},
	})
	if cCh != 200 {
		t.Fatalf("create wecom channel want 200 got %d %s", cCh, bCh)
	}
	var chResp map[string]string
	_ = json.Unmarshal([]byte(bCh), &chResp)
	cid := chResp["id"]
	if c2, b2 := send("POST", "/api/channels/"+cid+"/test", f.tokenB, nil); c2 != 404 {
		t.Fatalf("foreign channel test want 404 got %d %s", c2, b2)
	}
	if c2, b2 := send("POST", "/api/channels/"+cid+"/test", f.tokenA, nil); c2 != 200 {
		t.Fatalf("channel test want 200 got %d %s", c2, b2)
	}

	// 6. POST /api/webpush/test & POST /api/native-push/test
	if c2, b2 := send("POST", "/api/webpush/test", f.tokenA, nil); c2 != 409 {
		t.Fatalf("webpush test without sub want 409 got %d %s", c2, b2)
	}
	db, _ = sql.Open("sqlite", f.dbPath)
	_, _ = db.Exec(`INSERT INTO webpush_subscriptions VALUES ('sub1','uA','eh1','sealed',?,?)`, f.nowSec, f.nowSec)
	_ = db.Close()
	if c2, b2 := send("POST", "/api/webpush/test", f.tokenA, nil); c2 != 200 {
		t.Fatalf("webpush test with sub want 200 got %d %s", c2, b2)
	}
	if c2, b2 := send("POST", "/api/native-push/test", f.tokenA, nil); c2 != 503 {
		t.Fatalf("native push test disabled want 503 got %d %s", c2, b2)
	}
}
