package httpapi

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	_ "modernc.org/sqlite"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

type fixture struct {
	dir     string
	rawKey  []byte
	nowSec  float64
	tokenA  string
	tokenB  string
	expired string
	dbPath  string
}

func setupFixture(t *testing.T, withPeriodDB bool, withPushTopicA bool) *fixture {
	t.Helper()
	dir := t.TempDir()
	rawKey := bytes.Repeat([]byte{0x33}, 32)
	if err := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(rawKey)), 0o600); err != nil {
		t.Fatal(err)
	}

	nowSec := float64(time.Now().Unix())
	dbPath := filepath.Join(dir, "love.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	schema := `
CREATE TABLE users(id TEXT PRIMARY KEY, username TEXT UNIQUE NOT NULL, name TEXT NOT NULL, password TEXT NOT NULL, admin INTEGER NOT NULL DEFAULT 0, avatar TEXT NOT NULL DEFAULT '', created REAL NOT NULL, bubble_skin TEXT NOT NULL DEFAULT '', bubble_fg TEXT NOT NULL DEFAULT '', bubble_swap INTEGER);
CREATE TABLE sessions(token TEXT PRIMARY KEY, user_id TEXT NOT NULL, expires REAL NOT NULL);
CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE records(id TEXT PRIMARY KEY, kind TEXT NOT NULL, author TEXT NOT NULL, body TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL, deleted REAL, published REAL, client_id TEXT, UNIQUE(author, client_id));
CREATE TABLE media(id TEXT PRIMARY KEY, owner TEXT NOT NULL, name TEXT NOT NULL, mime TEXT NOT NULL, size INTEGER NOT NULL, ext TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', preview TEXT, error TEXT, created REAL NOT NULL, attached INTEGER NOT NULL DEFAULT 0, zone TEXT NOT NULL DEFAULT '', duration REAL, transcript TEXT, taken_at REAL, gps_lat REAL, gps_lng REAL, gps_source TEXT, exif_scanned INTEGER NOT NULL DEFAULT 0);
CREATE TABLE likes(record_id TEXT NOT NULL, user_id TEXT NOT NULL, PRIMARY KEY(record_id,user_id));
CREATE TABLE comments(id TEXT PRIMARY KEY, record_id TEXT NOT NULL, author TEXT NOT NULL, content TEXT NOT NULL, created REAL NOT NULL);
CREATE TABLE answers(record_id TEXT NOT NULL, author TEXT NOT NULL, content TEXT NOT NULL, PRIMARY KEY(record_id,author));
CREATE TABLE checks(record_id TEXT NOT NULL, author TEXT NOT NULL, day TEXT NOT NULL, PRIMARY KEY(record_id,author,day));
CREATE TABLE notices(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, event TEXT NOT NULL, title TEXT NOT NULL, record_id TEXT, created REAL NOT NULL, seen INTEGER NOT NULL DEFAULT 0, dedupe TEXT UNIQUE);
CREATE TABLE push_topics(user_id TEXT PRIMARY KEY, topic TEXT UNIQUE NOT NULL, created REAL NOT NULL);
`
	if _, err := db.Exec(schema); err != nil {
		t.Fatal(err)
	}

	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}

	tokenA := "tok-user-a-valid"
	tokenB := "tok-user-b-valid"
	expired := "tok-user-a-expired"

	mustExec(`INSERT INTO users VALUES (?,?,?,?,?,?,?,?,?,?)`, "uA", "alice", "Alice", "hashA", 1, "m_av", nowSec-1000, "rose", "#fff", 1)
	mustExec(`INSERT INTO users VALUES (?,?,?,?,?,?,?,?,?,NULL)`, "uB", "bob", "Bob", "hashB", 0, "", nowSec-900, "", "")
	mustExec(`INSERT INTO sessions VALUES (?,?,?)`, crypto.DigestToken(tokenA), "uA", nowSec+3600)
	mustExec(`INSERT INTO sessions VALUES (?,?,?)`, crypto.DigestToken(tokenB), "uB", nowSec+3600)
	mustExec(`INSERT INTO sessions VALUES (?,?,?)`, crypto.DigestToken(expired), "uA", nowSec-10)
	mustExec(`INSERT INTO settings VALUES ('space', ?)`, `{"name":"Test Space","since":"2026-01-01","theme":"rose"}`)
	if withPushTopicA {
		mustExec(`INSERT INTO push_topics VALUES ('uA', 'topic-secret-a', ?)`, nowSec-100)
	}

	// Media rows
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,taken_at,gps_lat,gps_lng) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m1", "uA", "img1.jpg", "image/jpeg", 1024, ".jpg", "ready", "m1.preview.jpg", 200.0, 1700000200.0, 31.2, 121.5)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,taken_at,gps_lat,gps_lng) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m2", "uB", "img2.png", "image/png", 2048, ".png", "ready", nil, 300.0, nil, nil, nil)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,taken_at,gps_lat,gps_lng) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m3", "uA", "img3.jpg", "image/jpeg", 512, ".jpg", "ready", nil, 300.0, 1700000100.0, nil, nil)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,taken_at,gps_lat,gps_lng) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_vid", "uA", "clip.mp4", "video/mp4", 4096, ".mp4", "ready", "m_vid.preview.jpg", 400.0, nil, nil, nil)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,taken_at,gps_lat,gps_lng) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_sh", "uA", "shared.jpg", "image/jpeg", 111, ".jpg", "ready", nil, 500.0, nil, nil, nil)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,taken_at,gps_lat,gps_lng) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_pr", "uA", "priv.jpg", "image/jpeg", 222, ".jpg", "ready", nil, 600.0, nil, nil, nil)

	// Albums
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "alb_shared", "album", "uA", `{"title":"Shared Locked","lock_mode":"shared"}`, 100.0, 100.0, 100.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "alb_personal", "album", "uA", `{"title":"Alice Personal","lock_mode":"personal"}`, 105.0, 105.0, 105.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "alb_normal", "album", "uA", `{"title":"Normal"}`, 106.0, 106.0, 106.0)

	// Posts
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)`, "p_normal", "post", "uA", `{"content":"Hello World","date":"2026-12-01","media":["m1","m2"],"album":"alb_normal"}`, 150.0, 150.0, 150.0, "cid-1")
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "p_dup_media", "post", "uB", `{"content":"Second Ref","date":"2026-12-02","media":["m1","m3","m_vid"]}`, 160.0, 160.0, 160.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "p_album_only", "post", "uA", `{"content":"Album Only","album_only":true,"media":["m2"]}`, 165.0, 165.0, 165.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "p_in_shared", "post", "uA", `{"content":"In Shared Album","album":"alb_shared","media":["m_sh"]}`, 170.0, 170.0, 170.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "p_in_personal", "post", "uA", `{"content":"In Personal Album","album":"alb_personal","media":["m_pr"]}`, 175.0, 175.0, 175.0)

	// Likes & Comments on p_normal
	mustExec(`INSERT INTO likes VALUES ('p_normal','uA')`)
	mustExec(`INSERT INTO likes VALUES ('p_normal','uB')`)
	mustExec(`INSERT INTO comments VALUES ('c2','p_normal','uB','second',200.0)`)
	mustExec(`INSERT INTO comments VALUES ('c1','p_normal','uA','first',100.0)`)

	// Tie-breaking timestamps for pagination
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "tie_b", "note", "uA", `{"content":"tie B"}`, 180.0, 180.0, 180.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "tie_a", "note", "uA", `{"content":"tie A"}`, 180.0, 180.0, 180.0)

	// Chat (normal + recalled with reply_to)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "chat_ok", "chat", "uB", `{"content":"hi dear","reply_to":{"id":"x","text":"quoted needle"}}`, 185.0, 185.0, 185.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "chat_rec", "chat", "uB", `{"content":"hidden recalled needle","recalled":true}`, 186.0, 186.0, 186.0)

	// Encrypted private diary owned by uA
	diaryBody := encPrivJSON(t, rawKey, "diary_a", "diary", `{"title":"My Secret","content":"Alice secret diary","date":"2026-11-11"}`)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,NULL,NULL)`, "diary_a", "diary", "uA", diaryBody, 190.0, 190.0)

	// Personal ledger owned by uA vs shared ledger
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "led_priv", "ledger", "uA", `{"amount":99.5,"scope":"personal","content":"private buy"}`, 191.0, 191.0, 191.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "led_pub", "ledger", "uA", `{"amount":20.0,"scope":"shared","content":"coffee"}`, 192.0, 192.0, 192.0)

	// Personal wish (uA author, uB locked; second wish unlocked by uB)
	ownerSeal := encOwnerSeal(t, rawKey, "wish-secret-1")
	wishLocked := fmt.Sprintf(`{"title":"Locked Wish","owner_sealed":%q,"sealed":{"salt":"s","nonce":"n","ciphertext":"c"},"password_hash":"secret-hash"}`, ownerSeal)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "wish_1", "personal_wish", "uA", wishLocked, 193.0, 193.0, 193.0)

	ownerSeal2 := encOwnerSeal(t, rawKey, "wish-secret-2")
	readerSeal2 := encOwnerSeal(t, rawKey, "wish-secret-2")
	wishUnlocked := fmt.Sprintf(`{"title":"Unlocked Wish","owner_sealed":%q,"readers_sealed":{"uB":%q},"sealed":{"salt":"s2","nonce":"n2","ciphertext":"c2"},"password_hash":"secret-hash-2"}`, ownerSeal2, readerSeal2)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "wish_2", "personal_wish", "uA", wishUnlocked, 194.0, 194.0, 194.0)

	// Question with 1 answer vs 2 answers
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "q_one", "question", "uA", `{"title":"One Ans"}`, 195.0, 195.0, 195.0)
	mustExec(`INSERT INTO answers VALUES ('q_one','uA','only alice')`)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "q_two", "question", "uA", `{"title":"Two Ans"}`, 196.0, 196.0, 196.0)
	mustExec(`INSERT INTO answers VALUES ('q_two','uA','alice ans')`)
	mustExec(`INSERT INTO answers VALUES ('q_two','uB','bob ans')`)

	// Habit with checks
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,NULL)`, "hab_1", "habit", "uA", `{"title":"Water"}`, 197.0, 197.0, 197.0)
	mustExec(`INSERT INTO checks VALUES ('hab_1','uA','2026-12-01')`)
	mustExec(`INSERT INTO checks VALUES ('hab_1','uA','2026-12-03')`)

	// Trash rows (one for uA, one for uB)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,NULL)`, "trash_a", "post", "uA", `{"content":"alice trashed","date":"2026-10-10"}`, 198.0, 198.0, 199.0, 198.0)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,NULL)`, "trash_b", "post", "uB", `{"content":"bob trashed"}`, 199.0, 199.0, 200.0, 199.0)

	// Notices (isolation + ordering + seen int + limit 200)
	for i := 0; i < 205; i++ {
		seen := 0
		if i%2 == 0 {
			seen = 1
		}
		var recID any
		if i == 204 {
			recID = "p_normal"
		}
		mustExec(`INSERT INTO notices VALUES (?,?,?,?,?,?,?,?)`,
			fmt.Sprintf("nA_%03d", i), "uA", "activity", fmt.Sprintf("msg %d", i), recID, float64(1000+i), seen, nil)
	}
	mustExec(`INSERT INTO notices VALUES ('nA_chat','uA','chat','new chat',NULL,2000.0,0,'ded-1')`)
	mustExec(`INSERT INTO notices VALUES ('nB_1','uB','activity','bob only',NULL,3000.0,0,NULL)`)

	if withPeriodDB {
		pPath := filepath.Join(dir, "period.db")
		pdb, err := sql.Open("sqlite", pPath)
		if err != nil {
			t.Fatal(err)
		}
		defer pdb.Close()
		_, err = pdb.Exec(`
CREATE TABLE period(id TEXT PRIMARY KEY, kind TEXT NOT NULL DEFAULT 'period', author TEXT NOT NULL, body TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL, deleted REAL, client_id TEXT, UNIQUE(author, client_id));
`)
		if err != nil {
			t.Fatal(err)
		}
		pBody := encPrivJSON(t, rawKey, "per_1", "period", `{"start":"2026-12-05","length":5,"content":"period note"}`)
		if _, err := pdb.Exec(`INSERT INTO period VALUES ('per_1','period','uA',?,500.0,500.0,NULL,NULL)`, pBody); err != nil {
			t.Fatal(err)
		}
	}

	return &fixture{
		dir:     dir,
		rawKey:  rawKey,
		nowSec:  nowSec,
		tokenA:  tokenA,
		tokenB:  tokenB,
		expired: expired,
		dbPath:  dbPath,
	}
}

func encPrivJSON(t *testing.T, rawKey []byte, rid, kind, plain string) string {
	t.Helper()
	key, err := hkdf.Key(sha256.New, rawKey, nil, "love-space:private-record:v1", 32)
	if err != nil {
		t.Fatal(err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	nonce := bytes.Repeat([]byte{0x77}, gcm.NonceSize())
	aad := []byte("love-space:private-record:v1:" + kind + ":" + rid)
	ct := gcm.Seal(nil, nonce, []byte(plain), aad)
	env := map[string]any{
		"_private_record": map[string]any{
			"version":    1,
			"nonce":      base64.URLEncoding.EncodeToString(nonce),
			"ciphertext": base64.URLEncoding.EncodeToString(ct),
		},
	}
	b, _ := json.Marshal(env)
	return string(b)
}

func encOwnerSeal(t *testing.T, rawKey []byte, plain string) string {
	t.Helper()
	key, err := hkdf.Key(sha256.New, rawKey, nil, "love-space:owner-sealed:v1", 32)
	if err != nil {
		t.Fatal(err)
	}
	p := []byte(plain)
	padLen := aes.BlockSize - (len(p) % aes.BlockSize)
	padded := append(append([]byte{}, p...), bytes.Repeat([]byte{byte(padLen)}, padLen)...)
	block, _ := aes.NewCipher(key[16:32])
	iv := bytes.Repeat([]byte{0x55}, aes.BlockSize)
	ct := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(ct, padded)
	var buf bytes.Buffer
	buf.WriteByte(0x80)
	var ts [8]byte
	binary.BigEndian.PutUint64(ts[:], 1700000000)
	buf.Write(ts[:])
	buf.Write(iv)
	buf.Write(ct)
	h := hmac.New(sha256.New, key[:16])
	h.Write(buf.Bytes())
	buf.Write(h.Sum(nil))
	return base64.URLEncoding.EncodeToString(buf.Bytes())
}

func startTestServer(t *testing.T, dir string, ntfyEnabled bool) (*httptest.Server, *store.Store) {
	t.Helper()
	return startServerWithHPP(t, dir, ntfyEnabled, false)
}
func startServerWithHPP(t *testing.T, dir string, ntfyEnabled, hpp bool) (*httptest.Server, *store.Store) {
	t.Helper()
	cfg := &config.Config{
		WatchServerHPP: hpp,
		DataDir:        dir,
		ListenAddr:     "127.0.0.1:0",
		NtfyEnabled:    ntfyEnabled,
		NtfyServer:     config.DefaultNtfyServerURL,
		SetupToken:     os.Getenv("SETUP_TOKEN"),
		RequestTimeout: 5 * time.Second,
	}
	st, err := store.Open(context.Background(), dir)
	if err != nil {
		t.Fatalf("store.Open failed: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	keys := crypto.NewKeyStore(dir)
	svc := service.New(cfg, st, keys)
	srv := httptest.NewServer(NewRouter(cfg, st, svc))
	t.Cleanup(srv.Close)
	return srv, st
}

func doReq(t *testing.T, srv *httptest.Server, method, path, cookieToken string) (*http.Response, []byte) {
	t.Helper()
	req, err := http.NewRequest(method, srv.URL+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	if cookieToken != "" {
		req.AddCookie(&http.Cookie{Name: "love_session", Value: cookieToken})
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, body
}

func TestFailClosedMissingAndEmptyDB(t *testing.T) {
	emptyDir := t.TempDir()
	if _, err := store.Open(context.Background(), emptyDir); err == nil {
		t.Fatal("expected error when love.db is missing")
	}
	if _, err := os.Stat(filepath.Join(emptyDir, "love.db")); !os.IsNotExist(err) {
		t.Fatal("store.Open must never create love.db")
	}

	corruptDir := t.TempDir()
	badDB := filepath.Join(corruptDir, "love.db")
	if db, err := sql.Open("sqlite", badDB); err == nil {
		_, _ = db.Exec("CREATE TABLE only_one(id INT)")
		_ = db.Close()
	}
	if _, err := store.Open(context.Background(), corruptDir); err == nil {
		t.Fatal("expected error when required tables are missing")
	}
}

func TestReadOnlyEnforcementAndHealthz(t *testing.T) {
	fx := setupFixture(t, true, false)
	statBefore, err := os.Stat(fx.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	srv, st := startTestServer(t, fx.dir, false)

	resp, body := doReq(t, srv, "GET", "/healthz", "")
	if resp.StatusCode != 200 || string(bytes.TrimSpace(body)) != `{"ok":true}` {
		t.Fatalf("unexpected /healthz: %d %s", resp.StatusCode, body)
	}
	// Verify DB write is strictly rejected.
	if _, werr := st.MainDB().Exec("DELETE FROM users"); werr == nil {
		t.Fatal("expected write error on read-only connection")
	}
	statAfter, err := os.Stat(fx.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if statBefore.Size() != statAfter.Size() || !statBefore.ModTime().Equal(statAfter.ModTime()) {
		t.Fatalf("love.db was modified: before=(%d,%v) after=(%d,%v)", statBefore.Size(), statBefore.ModTime(), statAfter.Size(), statAfter.ModTime())
	}
}

func TestAuthUnknownRoutesAndHeaders(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, _ := startTestServer(t, fx.dir, false)

	for _, tok := range []string{"", "wrong-token", fx.expired} {
		resp, body := doReq(t, srv, "GET", "/api/me", tok)
		if resp.StatusCode != 401 {
			t.Fatalf("token=%q expected 401, got %d %s", tok, resp.StatusCode, body)
		}
		var e map[string]any
		_ = json.Unmarshal(body, &e)
		if e["detail"] != "请先登录" {
			t.Fatalf("unexpected detail: %v", e)
		}
		if resp.Header.Get("Cache-Control") != "no-store" || resp.Header.Get("X-Content-Type-Options") != "nosniff" || resp.Header.Get("X-Frame-Options") != "DENY" {
			t.Fatalf("missing security headers: %v", resp.Header)
		}
		if resp.Header.Get("Content-Security-Policy") == "" || resp.Header.Get("Referrer-Policy") != "same-origin" {
			t.Fatalf("missing CSP or Referrer-Policy: %v", resp.Header)
		}
	}

	resp, body := doReq(t, srv, "GET", "/api/unknown", fx.tokenA)
	if resp.StatusCode != 404 {
		t.Fatalf("expected 404 for unknown route, got %d %s", resp.StatusCode, body)
	}
	resp, body = doReq(t, srv, "PATCH", "/api/records", fx.tokenA)
	if resp.StatusCode != 403 {
		t.Fatalf("expected 403 for PATCH /api/records without CSRF header, got %d %s", resp.StatusCode, body)
	}
	req405, _ := http.NewRequest("PATCH", srv.URL+"/api/records", nil)
	req405.Header.Set("X-Love-Space", "1")
	req405.AddCookie(&http.Cookie{Name: "love_session", Value: fx.tokenA})
	resp405, err := http.DefaultClient.Do(req405)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp405.Body.Close()
	if resp405.StatusCode != 405 {
		t.Fatalf("expected 405 for PATCH /api/records with CSRF header, got %d", resp405.StatusCode)
	}
}

func TestGetMeAndNtfyWriteGuard(t *testing.T) {
	fx := setupFixture(t, false, false)
	srvOff, _ := startTestServer(t, fx.dir, false)

	resp, body := doReq(t, srvOff, "GET", "/api/me", fx.tokenA)
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200, got %d %s", resp.StatusCode, body)
	}
	var me map[string]any
	if err := json.Unmarshal(body, &me); err != nil {
		t.Fatal(err)
	}
	user := me["user"].(map[string]any)
	// Confirm admin is numeric 1 (not boolean).
	if !bytes.Contains(body, []byte(`"admin":1`)) {
		t.Fatalf("expected admin to be integer 1, body=%s", body)
	}
	if user["bubble_swap"] != true {
		t.Fatalf("expected bubble_swap true, got %v", user["bubble_swap"])
	}
	if me["ntfy_topic"] != nil || me["ntfy_server"] != nil {
		t.Fatalf("expected null ntfy fields when disabled, got %v %v", me["ntfy_topic"], me["ntfy_server"])
	}
	if int(me["unread"].(float64)) != 103 || int(me["chat_unread"].(float64)) != 1 {
		t.Fatalf("unexpected unread counts: unread=%v chat=%v", me["unread"], me["chat_unread"])
	}

	// Missing topic: commit one token, then reuse it without rewriting.
	srvOnNoTopic, st := startTestServer(t, fx.dir, true)
	if _, exists, err := st.GetPushTopic(t.Context(), "uA"); err != nil || exists {
		t.Fatal("disabled requests and startup must not create topics", err)
	}
	resp, body = doReq(t, srvOnNoTopic, "GET", "/api/me", fx.tokenA)
	var created struct {
		Topic  string `json:"ntfy_topic"`
		Server string `json:"ntfy_server"`
	}
	if resp.StatusCode != 200 || json.Unmarshal(body, &created) != nil || created.Server != config.DefaultNtfyServerURL {
		t.Fatalf("missing topic initialization: status %d", resp.StatusCode)
	}
	decoded, err := base64.RawURLEncoding.DecodeString(created.Topic)
	if err != nil || len(decoded) != 24 {
		t.Fatal("expected token_urlsafe(24)")
	}
	if topic, ok, err := st.GetPushTopic(t.Context(), "uA"); err != nil || !ok || topic != created.Topic {
		t.Fatal("response must match committed topic", err)
	}
	if _, err := st.MainDB().Exec("DELETE FROM push_topics"); err == nil {
		t.Fatal("main pool must stay read-only")
	}
	resp, again := doReq(t, srvOnNoTopic, "GET", "/api/me", fx.tokenA)
	if resp.StatusCode != 200 || !bytes.Equal(body, again) {
		t.Fatal("repeated /api/me changed")
	}

	// A failed insert must still fail closed with 503 and no transient token.
	writer, err := sql.Open("sqlite", fx.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()
	if _, err := writer.Exec(`CREATE TRIGGER reject_insert BEFORE INSERT ON push_topics
        BEGIN SELECT RAISE(ABORT, 'write rejected'); END`); err != nil {
		t.Fatal(err)
	}
	resp, body = doReq(t, srvOnNoTopic, "GET", "/api/me", fx.tokenB)
	if resp.StatusCode != 503 || bytes.Contains(body, []byte("ntfy_topic")) {
		t.Fatal("failed provisioning must return 503")
	}
	if _, exists, err := st.GetPushTopic(t.Context(), "uB"); err != nil || exists {
		t.Fatal("unexpected row after failed insert", err)
	}
	resp, _ = doReq(t, srvOnNoTopic, "GET", "/api/me", fx.tokenA)
	if resp.StatusCode != 200 {
		t.Fatal("existing topics should not need writes")
	}

	// NTFY enabled WITH existing topic returns topic and server.
	fxTopic := setupFixture(t, false, true)
	srvOnWithTopic, _ := startTestServer(t, fxTopic.dir, true)
	resp, body = doReq(t, srvOnWithTopic, "GET", "/api/me", fxTopic.tokenA)
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200 when topic exists, got %d %s", resp.StatusCode, body)
	}
	var me2 map[string]any
	_ = json.Unmarshal(body, &me2)
	if me2["ntfy_topic"] != "topic-secret-a" || me2["ntfy_server"] != config.DefaultNtfyServerURL {
		t.Fatalf("unexpected ntfy values: %v %v", me2["ntfy_topic"], me2["ntfy_server"])
	}
}

func TestRecordsSemanticsAndIsolation(t *testing.T) {
	fx := setupFixture(t, true, false)
	srv, _ := startTestServer(t, fx.dir, false)

	// Invalid query params -> 422
	for _, p := range []string{"/api/records?limit=abc", "/api/records?before=nan", "/api/records?before=inf", "/api/records?trash=maybe"} {
		resp, _ := doReq(t, srv, "GET", p, fx.tokenA)
		if resp.StatusCode != 422 {
			t.Fatalf("%s expected 422, got %d", p, resp.StatusCode)
		}
	}

	// Default list for uA includes merged period.db row (created 500.0 -> first), excludes album_only and private diary.
	resp, body := doReq(t, srv, "GET", "/api/records", fx.tokenA)
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200, got %d %s", resp.StatusCode, body)
	}
	var listA []map[string]any
	if err := json.Unmarshal(body, &listA); err != nil {
		t.Fatal(err)
	}
	if len(listA) == 0 || listA[0]["id"] != "per_1" {
		t.Fatalf("expected merged period record first, got %v", listA)
	}
	if _, hasPub := listA[0]["published"]; hasPub {
		t.Fatalf("period.db record must omit published field, got %v", listA[0])
	}
	idsA := indexByID(listA)
	if _, ok := idsA["diary_a"]; ok {
		t.Fatal("default list without kind must exclude private diary")
	}
	if _, ok := idsA["p_album_only"]; ok {
		t.Fatal("default list must exclude album_only post")
	}
	if _, ok := idsA["p_in_personal"]; !ok {
		t.Fatal("author should see post inside own personal album")
	}
	if _, ok := idsA["led_priv"]; !ok {
		t.Fatal("author should see own personal ledger")
	}

	// Wish checks for uA (author sees content + sealed, never password_hash/owner_sealed/readers_sealed).
	wish1A := idsA["wish_1"]["body"].(map[string]any)
	if wish1A["locked"] != false || wish1A["content"] != "wish-secret-1" {
		t.Fatalf("unexpected wish1 for author: %v", wish1A)
	}
	if _, leaked := wish1A["password_hash"]; leaked {
		t.Fatal("password_hash leaked")
	}
	if _, leaked := wish1A["owner_sealed"]; leaked {
		t.Fatal("owner_sealed leaked")
	}

	// Check likes, comments order, media, question answers, habit checks on uA
	pNormal := idsA["p_normal"]
	if len(pNormal["comments"].([]any)) != 2 || pNormal["comments"].([]any)[0].(map[string]any)["id"] != "c1" {
		t.Fatalf("comments not ordered ASC by created: %v", pNormal["comments"])
	}
	if _, hasPub := pNormal["published"]; !hasPub {
		t.Fatal("love.db record must include published field")
	}
	qOneA := idsA["q_one"]
	if int(qOneA["answer_count"].(float64)) != 1 || len(qOneA["answers"].([]any)) != 1 {
		t.Fatalf("unexpected q_one for author: %v", qOneA)
	}
	qTwoA := idsA["q_two"]
	if int(qTwoA["answer_count"].(float64)) != 2 || len(qTwoA["answers"].([]any)) != 2 {
		t.Fatalf("unexpected q_two for author: %v", qTwoA)
	}
	hab := idsA["hab_1"]
	if hab["checks"].([]any)[0].(map[string]any)["day"] != "2026-12-03" {
		t.Fatalf("habit checks not ordered DESC by day: %v", hab["checks"])
	}

	// Default list for uB: isolation checks!
	resp, body = doReq(t, srv, "GET", "/api/records", fx.tokenB)
	var listB []map[string]any
	_ = json.Unmarshal(body, &listB)
	idsB := indexByID(listB)
	for _, forbidden := range []string{"alb_personal", "p_in_personal", "led_priv", "diary_a", "trash_a", "trash_b"} {
		if _, ok := idsB[forbidden]; ok {
			t.Fatalf("uB must NOT see %s", forbidden)
		}
	}
	if _, ok := idsB["alb_shared"]; !ok {
		t.Fatal("uB should see shared locked album record")
	}
	qOneB := idsB["q_one"]
	if int(qOneB["answer_count"].(float64)) != 1 || len(qOneB["answers"].([]any)) != 0 {
		t.Fatalf("uB must not see alice's sole answer: %v", qOneB)
	}
	wish1B := idsB["wish_1"]["body"].(map[string]any)
	if wish1B["locked"] != true {
		t.Fatalf("wish_1 must be locked for uB: %v", wish1B)
	}
	if _, hasSealed := wish1B["sealed"]; hasSealed {
		t.Fatal("sealed must not be exposed to non-author")
	}
	wish2B := idsB["wish_2"]["body"].(map[string]any)
	if wish2B["locked"] != false || wish2B["content"] != "wish-secret-2" {
		t.Fatalf("wish_2 must be unlocked for uB via readers_sealed: %v", wish2B)
	}

	// include_album_only=true
	_, body = doReq(t, srv, "GET", "/api/records?kind=post&include_album_only=true", fx.tokenA)
	var incAlb []map[string]any
	_ = json.Unmarshal(body, &incAlb)
	if _, ok := indexByID(incAlb)["p_album_only"]; !ok {
		t.Fatal("include_album_only=true should include p_album_only")
	}

	// media_type=video
	_, body = doReq(t, srv, "GET", "/api/records?kind=post&media_type=video", fx.tokenA)
	var vids []map[string]any
	_ = json.Unmarshal(body, &vids)
	if len(vids) != 1 || vids[0]["id"] != "p_dup_media" {
		t.Fatalf("expected only p_dup_media for media_type=video, got %v", vids)
	}

	// Search q matches reply_to.text and skips recalled chat
	_, body = doReq(t, srv, "GET", "/api/records?kind=chat&q=needle", fx.tokenA)
	var chatSearch []map[string]any
	_ = json.Unmarshal(body, &chatSearch)
	if len(chatSearch) != 1 || chatSearch[0]["id"] != "chat_ok" {
		t.Fatalf("expected only chat_ok matching needle, got %v", chatSearch)
	}

	// Private diary decrypt + date filter
	_, body = doReq(t, srv, "GET", "/api/records?kind=diary&date=2026-11-11", fx.tokenA)
	var diaries []map[string]any
	_ = json.Unmarshal(body, &diaries)
	if len(diaries) != 1 || diaries[0]["body"].(map[string]any)["content"] != "Alice secret diary" {
		t.Fatalf("expected decrypted diary for uA, got %v", diaries)
	}
	_, body = doReq(t, srv, "GET", "/api/records?kind=diary", fx.tokenB)
	var diariesB []map[string]any
	_ = json.Unmarshal(body, &diariesB)
	if len(diariesB) != 0 {
		t.Fatalf("uB must see 0 diaries, got %v", diariesB)
	}

	// Tie-breaking pagination
	_, body = doReq(t, srv, "GET", "/api/records?kind=note&limit=1", fx.tokenA)
	var page1 []map[string]any
	_ = json.Unmarshal(body, &page1)
	if len(page1) != 1 || page1[0]["id"] != "tie_b" {
		t.Fatalf("expected tie_b first, got %v", page1)
	}
	_, body = doReq(t, srv, "GET", "/api/records?kind=note&limit=1&before=180&before_id=tie_b", fx.tokenA)
	var page2 []map[string]any
	_ = json.Unmarshal(body, &page2)
	if len(page2) != 1 || page2[0]["id"] != "tie_a" {
		t.Fatalf("expected tie_a second, got %v", page2)
	}

	// Trash isolation + date filter in trash
	_, body = doReq(t, srv, "GET", "/api/records?trash=true&date=2026-10-10", fx.tokenA)
	var trashA []map[string]any
	_ = json.Unmarshal(body, &trashA)
	if len(trashA) != 1 || trashA[0]["id"] != "trash_a" {
		t.Fatalf("unexpected trashA: %v", trashA)
	}

	// Record detail checks
	resp, _ = doReq(t, srv, "GET", "/api/records/diary_a", fx.tokenA)
	if resp.StatusCode != 200 {
		t.Fatalf("author diary detail expected 200, got %d", resp.StatusCode)
	}
	for _, hiddenForB := range []string{"diary_a", "alb_personal", "p_in_personal", "led_priv", "trash_b", "nonexistent"} {
		resp, _ = doReq(t, srv, "GET", "/api/records/"+hiddenForB, fx.tokenB)
		if resp.StatusCode != 404 {
			t.Fatalf("uB detail /api/records/%s expected 404, got %d", hiddenForB, resp.StatusCode)
		}
	}
	resp, body = doReq(t, srv, "GET", "/api/records/per_1", fx.tokenB)
	if resp.StatusCode != 200 || bytes.Contains(body, []byte(`"published"`)) {
		t.Fatalf("period detail expected 200 without published, got %d %s", resp.StatusCode, body)
	}
}

func TestPhotosPaginationAndLocks(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, _ := startTestServer(t, fx.dir, false)

	// Invalid sort -> 422
	resp, _ := doReq(t, srv, "GET", "/api/photos?sort=bad", fx.tokenA)
	if resp.StatusCode != 422 {
		t.Fatalf("expected 422 for bad sort, got %d", resp.StatusCode)
	}

	// Default (limit=0): returns array, excludes locked albums (shared & personal) and videos, deduplicates m1.
	resp, body := doReq(t, srv, "GET", "/api/photos", fx.tokenA)
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200, got %d %s", resp.StatusCode, body)
	}
	var all []map[string]any
	if err := json.Unmarshal(body, &all); err != nil {
		t.Fatal(err)
	}
	// Expected upload order: created DESC, id ASC -> m2 (300), m3 (300), m1 (200)
	if len(all) != 3 || all[0]["id"] != "m2" || all[1]["id"] != "m3" || all[2]["id"] != "m1" {
		t.Fatalf("unexpected upload order: %v", all)
	}
	if all[2]["has_gps"] != true || all[0]["has_gps"] != false {
		t.Fatalf("unexpected has_gps flags: m1=%v m2=%v", all[2]["has_gps"], all[0]["has_gps"])
	}
	// m1 first seen in p_dup_media (created 160 > 150)
	if all[2]["record_id"] != "p_dup_media" {
		t.Fatalf("expected m1 record_id=p_dup_media (first seen DESC), got %v", all[2]["record_id"])
	}

	// Paged sort=taken: m1 (taken 200), m3 (taken 100), m2 (taken null)
	resp, body = doReq(t, srv, "GET", "/api/photos?sort=taken&limit=2", fx.tokenA)
	var pg1 map[string]any
	_ = json.Unmarshal(body, &pg1)
	items1 := pg1["items"].([]any)
	if len(items1) != 2 || int(pg1["total"].(float64)) != 3 || pg1["has_more"] != true {
		t.Fatalf("unexpected pg1: %v", pg1)
	}
	if items1[0].(map[string]any)["id"] != "m1" || items1[1].(map[string]any)["id"] != "m3" {
		t.Fatalf("unexpected taken pg1 order: %v", items1)
	}
	cur := pg1["next_cursor"].(string)

	// Sort mismatch with cursor -> 422
	resp, _ = doReq(t, srv, "GET", "/api/photos?sort=upload&limit=2&cursor="+cur, fx.tokenA)
	if resp.StatusCode != 422 {
		t.Fatalf("expected 422 for cursor/sort mismatch, got %d", resp.StatusCode)
	}

	// Page 2 across taken_at null boundary
	resp, body = doReq(t, srv, "GET", "/api/photos?sort=taken&limit=2&cursor="+cur, fx.tokenA)
	var pg2 map[string]any
	_ = json.Unmarshal(body, &pg2)
	items2 := pg2["items"].([]any)
	if len(items2) != 1 || items2[0].(map[string]any)["id"] != "m2" || pg2["has_more"] != false || pg2["next_cursor"] != nil {
		t.Fatalf("unexpected pg2: %v", pg2)
	}

	// Invalid cursor -> 422
	resp, _ = doReq(t, srv, "GET", "/api/photos?limit=2&cursor=!!!notbase64!!!", fx.tokenA)
	if resp.StatusCode != 422 {
		t.Fatalf("expected 422 for invalid cursor, got %d", resp.StatusCode)
	}

	// Locked album visibility: shared album visible to both; personal visible only to author.
	_, body = doReq(t, srv, "GET", "/api/photos?album=alb_shared", fx.tokenB)
	var shB []map[string]any
	_ = json.Unmarshal(body, &shB)
	if len(shB) != 1 || shB[0]["id"] != "m_sh" {
		t.Fatalf("uB should see alb_shared photo, got %v", shB)
	}
	_, body = doReq(t, srv, "GET", "/api/photos?album=alb_personal", fx.tokenA)
	var prA []map[string]any
	_ = json.Unmarshal(body, &prA)
	if len(prA) != 1 || prA[0]["id"] != "m_pr" {
		t.Fatalf("uA should see own alb_personal photo, got %v", prA)
	}
	_, body = doReq(t, srv, "GET", "/api/photos?album=alb_personal", fx.tokenB)
	var prB []map[string]any
	_ = json.Unmarshal(body, &prB)
	if len(prB) != 0 {
		t.Fatalf("uB must NOT see alice's alb_personal photo, got %v", prB)
	}
}

func TestNoticesIsolationOrderAndLimit(t *testing.T) {
	fx := setupFixture(t, false, false)
	srv, _ := startTestServer(t, fx.dir, false)

	resp, body := doReq(t, srv, "GET", "/api/notices", fx.tokenA)
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200, got %d %s", resp.StatusCode, body)
	}
	var listA []map[string]any
	if err := json.Unmarshal(body, &listA); err != nil {
		t.Fatal(err)
	}
	if len(listA) != 200 {
		t.Fatalf("expected LIMIT 200, got %d", len(listA))
	}
	if listA[0]["id"] != "nA_chat" || listA[0]["dedupe"] != "ded-1" || listA[0]["record_id"] != nil {
		t.Fatalf("unexpected first notice for uA: %v", listA[0])
	}
	// Verify seen is integer 0/1
	if !bytes.Contains(body, []byte(`"seen":0`)) || !bytes.Contains(body, []byte(`"seen":1`)) {
		t.Fatalf("expected seen as integer 0/1")
	}

	resp, body = doReq(t, srv, "GET", "/api/notices", fx.tokenB)
	var listB []map[string]any
	_ = json.Unmarshal(body, &listB)
	if len(listB) != 1 || listB[0]["id"] != "nB_1" {
		t.Fatalf("unexpected notices for uB: %v", listB)
	}
}

func TestContextCancellation(t *testing.T) {
	fx := setupFixture(t, false, false)
	_, st := startTestServer(t, fx.dir, false)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := st.ListUsers(ctx); err == nil {
		t.Fatal("expected error when context is already cancelled")
	}
}

func indexByID(items []map[string]any) map[string]map[string]any {
	out := make(map[string]map[string]any, len(items))
	for _, it := range items {
		out[it["id"].(string)] = it
	}
	return out
}
