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

func TestBatch3GAuthAndAutoLedger(t *testing.T) {
	// Part 1: Fresh empty DB for setup -> invite -> join -> login lifecycle.
	emptyDir := t.TempDir()
	dbPath := filepath.Join(emptyDir, "love.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	schema := `
CREATE TABLE users(id TEXT PRIMARY KEY, username TEXT UNIQUE NOT NULL, name TEXT NOT NULL, password TEXT NOT NULL, admin INTEGER NOT NULL DEFAULT 0, avatar TEXT NOT NULL DEFAULT '', created REAL NOT NULL, bubble_skin TEXT NOT NULL DEFAULT '', bubble_fg TEXT NOT NULL DEFAULT '', bubble_swap INTEGER);
CREATE TABLE sessions(token TEXT PRIMARY KEY, user_id TEXT NOT NULL, expires REAL NOT NULL);
CREATE TABLE invites(token TEXT PRIMARY KEY, expires REAL NOT NULL, used INTEGER NOT NULL DEFAULT 0);
CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE records(id TEXT PRIMARY KEY, kind TEXT NOT NULL, author TEXT NOT NULL, body TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL, deleted REAL, published REAL, client_id TEXT, UNIQUE(author, client_id));
CREATE TABLE media(id TEXT PRIMARY KEY, owner TEXT NOT NULL, name TEXT NOT NULL, mime TEXT NOT NULL, size INTEGER NOT NULL, ext TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', preview TEXT, error TEXT, created REAL NOT NULL, attached INTEGER NOT NULL DEFAULT 0, zone TEXT NOT NULL DEFAULT '', duration REAL, transcript TEXT, taken_at REAL, gps_lat REAL, gps_lng REAL, gps_source TEXT, exif_scanned INTEGER NOT NULL DEFAULT 0);
CREATE TABLE likes(record_id TEXT NOT NULL, user_id TEXT NOT NULL, PRIMARY KEY(record_id,user_id));
CREATE TABLE comments(id TEXT PRIMARY KEY, record_id TEXT NOT NULL, author TEXT NOT NULL, content TEXT NOT NULL, created REAL NOT NULL);
CREATE TABLE answers(record_id TEXT NOT NULL, author TEXT NOT NULL, content TEXT NOT NULL, PRIMARY KEY(record_id,author));
CREATE TABLE checks(record_id TEXT NOT NULL, author TEXT NOT NULL, day TEXT NOT NULL, PRIMARY KEY(record_id,author,day));
CREATE TABLE notices(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, event TEXT NOT NULL, title TEXT NOT NULL, record_id TEXT, created REAL NOT NULL, seen INTEGER NOT NULL DEFAULT 0, dedupe TEXT UNIQUE);
CREATE TABLE auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL);
CREATE TABLE app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0);
INSERT INTO app_state VALUES ('content_revision', 1);
INSERT INTO app_state VALUES ('overview_revision', 1);
INSERT INTO settings VALUES ('space', '{"name":"S","timezone":"Asia/Shanghai"}');
`
	if _, err := db.Exec(schema); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(emptyDir, "secret.key"), []byte("MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="), 0o600); err != nil {
		t.Fatal(err)
	}

	t.Setenv("SETUP_TOKEN", "init-secret-token")
	srv, _ := startTestServer(t, emptyDir, false)
	send := func(method, path, token string, payload any) (int, string, string) {
		t.Helper()
		raw := ""
		if payload != nil {
			b, _ := json.Marshal(payload)
			raw = string(b)
		}
		resp, body := doWriteReq(t, srv, method, path, token, raw, true, "")
		cookieTok := ""
		for _, ck := range resp.Cookies() {
			if ck.Name == "love_session" {
				cookieTok = ck.Value
			}
		}
		return resp.StatusCode, string(body), cookieTok
	}

	// Setup wrong token -> 403
	if code, body, _ := send("POST", "/api/setup", "", map[string]any{"username": "Alice", "password": "password1234", "name": "Alice", "token": "bad"}); code != 403 {
		t.Fatalf("setup wrong token want 403 got %d %s", code, body)
	}
	// Setup valid -> 200 + session cookie
	code, body, tokA := send("POST", "/api/setup", "", map[string]any{"username": "Alice", "password": "password1234", "name": "Alice", "token": "init-secret-token"})
	if code != 200 || tokA == "" {
		t.Fatalf("setup valid failed: %d %s tok=%q", code, body, tokA)
	}
	// Setup second time -> 409
	if code, body, _ := send("POST", "/api/setup", "", map[string]any{"username": "Bob", "password": "password1234", "name": "Bob", "token": "init-secret-token"}); code != 409 {
		t.Fatalf("setup again want 409 got %d %s", code, body)
	}
	// Login wrong password -> 401
	if code, body, _ := send("POST", "/api/login", "", map[string]any{"username": "alice", "password": "wrongpassword"}); code != 401 {
		t.Fatalf("login wrong pw want 401 got %d %s", code, body)
	}
	// Login valid -> 200 + session cookie
	code, body, tokA2 := send("POST", "/api/login", "", map[string]any{"username": "ALICE", "password": "password1234"})
	if code != 200 || tokA2 == "" {
		t.Fatalf("login valid failed: %d %s", code, body)
	}
	// Invite + Join
	code, invBody, _ := send("POST", "/api/invite", tokA2, nil)
	if code != 200 {
		t.Fatalf("invite failed: %d %s", code, invBody)
	}
	var invResp map[string]any
	_ = json.Unmarshal([]byte(invBody), &invResp)
	invTok := invResp["token"].(string)

	if code, body, _ := send("POST", "/api/join", "", map[string]any{"username": "bob", "password": "password5678", "name": "Bob", "token": "invalid"}); code != 403 {
		t.Fatalf("join bad invite want 403 got %d %s", code, body)
	}
	if code, body, _ := send("POST", "/api/join", "", map[string]any{"username": "alice", "password": "password5678", "name": "Bob", "token": invTok}); code != 409 {
		t.Fatalf("join dup username want 409 got %d %s", code, body)
	}
	code, body, tokB := send("POST", "/api/join", "", map[string]any{"username": "Bob", "password": "password5678", "name": "Bob", "token": invTok})
	if code != 200 || tokB == "" {
		t.Fatalf("join valid failed: %d %s", code, body)
	}
	// Confirm tokB authenticates /api/me
	if code, body, _ := send("GET", "/api/me", tokB, nil); code != 200 || !strings.Contains(body, `"username":"bob"`) {
		t.Fatalf("me with joined tokB failed: %d %s", code, body)
	}

	// Verify scrypt hash persisted in DB
	db, _ = sql.Open("sqlite", dbPath)
	var pwHash string
	_ = db.QueryRow("SELECT password FROM users WHERE username='bob'").Scan(&pwHash)
	_ = db.Close()
	if !crypto.PasswordOK("password5678", pwHash) {
		t.Fatalf("stored bob scrypt hash does not verify")
	}

	// Part 2: Auto-ledger parse & auto dedup/enrichment/personal isolation.
	if code, body, _ := send("POST", "/api/ledger/parse", tokA, map[string]any{"text": "没有金额的普通文字"}); code != 200 || !strings.Contains(body, `"matched":false`) {
		t.Fatalf("parse no amount mismatch: %d %s", code, body)
	}
	billText := "美团外卖 帮我付 实付 ¥38.50 订单号：202612301234567890 商品：霸王茶姬伯牙绝弦 店铺：霸王茶姬"
	code, pBody, _ := send("POST", "/api/ledger/parse", tokA, map[string]any{"text": billText})
	if code != 200 || !strings.Contains(pBody, `"matched":true`) || !strings.Contains(pBody, `"pay_mode":"meituan_daifu"`) || !strings.Contains(pBody, `"amount":38.5`) {
		t.Fatalf("parse meituan bill mismatch: %d %s", code, pBody)
	}

	nowSec := float64(time.Now().Unix())
	// Create initial shared ledger WITHOUT order_no (like notification capture)
	code, a1, _ := send("POST", "/api/ledger/auto", tokA, map[string]any{
		"amount":      38.5,
		"merchant":    "霸王茶姬",
		"scope":       "shared",
		"occurred_at": nowSec,
		"client_id":   "l-1",
	})
	if code != 200 || !strings.Contains(a1, `"duplicate":false`) {
		t.Fatalf("auto ledger 1 failed: %d %s", code, a1)
	}
	// Duplicate by client_id
	if code, a2, _ := send("POST", "/api/ledger/auto", tokA, map[string]any{
		"amount":    38.5,
		"scope":     "shared",
		"client_id": "l-1",
	}); code != 200 || !strings.Contains(a2, `"reason":"client_id"`) {
		t.Fatalf("auto ledger client_id dedup failed: %d %s", code, a2)
	}
	// Duplicate by time_window -> enriches missing order_no & item_name
	if code, a3, _ := send("POST", "/api/ledger/auto", tokB, map[string]any{
		"amount":      38.5,
		"order_no":    "202612301234567890",
		"merchant":    "霸王茶姬",
		"item_name":   "伯牙绝弦",
		"pay_mode":    "meituan_daifu",
		"daifu_role":  "payer",
		"scope":       "shared",
		"occurred_at": nowSec + 10,
	}); code != 200 || !strings.Contains(a3, `"reason":"time_window"`) || !strings.Contains(a3, `"enriched":true`) {
		t.Fatalf("auto ledger time_window enrich failed: %d %s", code, a3)
	}
	// Duplicate by order_no across time
	if code, a4, _ := send("POST", "/api/ledger/auto", tokB, map[string]any{
		"amount":      38.5,
		"order_no":    "202612301234567890",
		"scope":       "shared",
		"occurred_at": nowSec + 5000,
	}); code != 200 || !strings.Contains(a4, `"reason":"order_no"`) {
		t.Fatalf("auto ledger order_no dedup failed: %d %s", code, a4)
	}
	// Personal scope isolation: Alice & Bob can both record personal 12.00
	if code, p1, _ := send("POST", "/api/ledger/auto", tokA, map[string]any{"amount": 12, "item_name": "咖啡", "scope": "personal", "occurred_at": nowSec}); code != 200 || !strings.Contains(p1, `"duplicate":false`) {
		t.Fatalf("personal A failed: %d %s", code, p1)
	}
	if code, p2, _ := send("POST", "/api/ledger/auto", tokB, map[string]any{"amount": 12, "item_name": "咖啡", "scope": "personal", "occurred_at": nowSec}); code != 200 || !strings.Contains(p2, `"duplicate":false`) {
		t.Fatalf("personal B should be isolated: %d %s", code, p2)
	}
}
