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
)

func TestBatch3HCreateAndUpdateRecords(t *testing.T) {
	f := setupFixture(t, true, false)

	ts := float64(time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC).Unix())
	month := "2026-12"
	mkFile := func(rel string) string {
		t.Helper()
		full := filepath.Join(f.dir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("imgbytes"), 0o644); err != nil {
			t.Fatal(err)
		}
		return full
	}

	_ = mkFile(filepath.Join("media", "inbox", month, "m_alb.jpg"))
	_ = mkFile(filepath.Join("media", "inbox", month, "m_tl.jpg"))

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
	mustExec(`CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('content_revision', 1)`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('overview_revision', 1)`)
	mustExec(`CREATE TABLE IF NOT EXISTS import_messages(id INTEGER PRIMARY KEY AUTOINCREMENT, import_id TEXT, sender TEXT, content TEXT, kind TEXT, sent_at REAL, day TEXT, mine INTEGER, media_id TEXT)`)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_alb','uA','alb.jpg','image/jpeg',8,'.jpg','ready',?,0,'')`, ts)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_tl','uA','tl.jpg','image/jpeg',8,'.jpg','ready',?,0,'')`, ts)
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

	// 1. POST album (personal & shared) + lock_mode guard on partner PUT
	code, albBody := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind": "album",
		"body": map[string]any{"title": "私密相册", "lock_mode": "personal"},
	})
	if code != 200 {
		t.Fatalf("create album failed: %d %s", code, albBody)
	}
	var albObj map[string]any
	_ = json.Unmarshal([]byte(albBody), &albObj)
	albID := albObj["id"].(string)
	// Partner cannot see personal album -> 404
	if c, b := send("PUT", "/api/records/"+albID, f.tokenB, map[string]any{
		"kind": "album",
		"body": map[string]any{"title": "私密相册", "lock_mode": "none"},
	}); c != 404 {
		t.Fatalf("partner modifying personal album want 404 got %d %s", c, b)
	}
	// Partner sees shared album, cannot downgrade lock_mode -> 403
	code, sAlbBody := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind": "album",
		"body": map[string]any{"title": "共享加密相册", "lock_mode": "shared"},
	})
	if code != 200 {
		t.Fatalf("create shared album failed: %d %s", code, sAlbBody)
	}
	var sAlbObj map[string]any
	_ = json.Unmarshal([]byte(sAlbBody), &sAlbObj)
	sAlbID := sAlbObj["id"].(string)
	if c, b := send("PUT", "/api/records/"+sAlbID, f.tokenB, map[string]any{
		"kind": "album",
		"body": map[string]any{"title": "共享加密相册", "lock_mode": "none"},
	}); c != 403 {
		t.Fatalf("partner changing shared album lock_mode want 403 got %d %s", c, b)
	}

	// 2. POST album_only post -> classifies media into 'album' zone
	code, postBody := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind":      "post",
		"client_id": "p-alb-1",
		"body":      map[string]any{"media": []string{"m_alb"}, "album": albID, "album_only": true},
	})
	if code != 200 {
		t.Fatalf("create album_only post failed: %d %s", code, postBody)
	}
	if _, err := os.Stat(filepath.Join(f.dir, "media", "album", "image", month, "m_alb.jpg")); err != nil {
		t.Fatalf("m_alb should move to media/album/image/%s: %v", month, err)
	}
	var postObj map[string]any
	_ = json.Unmarshal([]byte(postBody), &postObj)
	postID := postObj["id"].(string)
	// Idempotent client_id returns same post
	if c, b := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind":      "post",
		"client_id": "p-alb-1",
		"body":      map[string]any{"media": []string{"m_alb"}},
	}); c != 200 || !strings.Contains(b, postID) {
		t.Fatalf("idempotent post failed: %d %s", c, b)
	}

	// 3. PUT post removing media marks orphan media attached=0; preserves album_only when omitted
	if c, b := send("PUT", "/api/records/"+postID, f.tokenA, map[string]any{
		"kind": "post",
		"body": map[string]any{"content": "updated", "media": []string{}},
	}); c != 200 || !strings.Contains(b, `"album_only":true`) {
		t.Fatalf("update post should preserve album_only: %d %s", c, b)
	}
	db, _ = sql.Open("sqlite", f.dbPath)
	var att int
	_ = db.QueryRow("SELECT attached FROM media WHERE id='m_alb'").Scan(&att)
	_ = db.Close()
	if att != 0 {
		t.Fatalf("expected detached m_alb attached=0, got %d", att)
	}

	// 4. POST draft -> PUT publish to post + 3-way merge conflict
	code, drBody := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind": "draft",
		"body": map[string]any{"content": "draft text", "media": []string{"m_tl"}},
	})
	if code != 200 {
		t.Fatalf("create draft failed: %d %s", code, drBody)
	}
	var drObj map[string]any
	_ = json.Unmarshal([]byte(drBody), &drObj)
	drID := drObj["id"].(string)
	// Verify draft is encrypted in DB
	db, _ = sql.Open("sqlite", f.dbPath)
	var rawDraft string
	_ = db.QueryRow("SELECT body FROM records WHERE id=?", drID).Scan(&rawDraft)
	_ = db.Close()
	if !strings.Contains(rawDraft, `"_private_record"`) {
		t.Fatalf("draft must be encrypted in DB: %s", rawDraft)
	}
	// Publish draft -> post
	if c, b := send("PUT", "/api/records/"+drID, f.tokenA, map[string]any{
		"kind": "post",
		"body": map[string]any{"content": "published text", "media": []string{"m_tl"}},
	}); c != 200 || !strings.Contains(b, `"kind":"post"`) {
		t.Fatalf("publish draft failed: %d %s", c, b)
	}
	// 3-way merge conflict (base says "old", current is "published text", proposed says "mine")
	if c, b := send("PUT", "/api/records/"+drID, f.tokenA, map[string]any{
		"kind":      "post",
		"base_body": map[string]any{"content": "old", "media": []string{"m_tl"}},
		"body":      map[string]any{"content": "mine", "media": []string{"m_tl"}},
	}); c != 409 {
		t.Fatalf("3-way conflict want 409 got %d %s", c, b)
	}
	// Clean 3-way merge (only date changed while content stayed at base)
	if c, b := send("PUT", "/api/records/"+drID, f.tokenA, map[string]any{
		"kind":      "post",
		"base_body": map[string]any{"content": "old", "media": []string{"m_tl"}},
		"body":      map[string]any{"content": "old", "date": "2026-12-30", "media": []string{"m_tl"}},
	}); c != 200 || !strings.Contains(b, `"published text"`) || !strings.Contains(b, `"2026-12-30"`) {
		t.Fatalf("3-way clean merge failed: %d %s", c, b)
	}

	// 5. POST chat with watch_invite + reply_to
	if c, b := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind": "chat",
		"body": map[string]any{
			"watch_invite": map[string]any{"v": 1, "title": "电影", "source_label": "本地"},
			"reply_to":     map[string]any{"id": "x1", "text": "hello"},
		},
	}); c != 200 || !strings.Contains(b, `"watch_invite"`) || !strings.Contains(b, `"reply_to"`) {
		t.Fatalf("create chat watch_invite failed: %d %s", c, b)
	}

	// 6. POST & PUT trip with revision optimistic lock + planning update
	code, trBody := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind": "trip",
		"body": map[string]any{
			"title": "杭州两日游",
			"date":  "2026-12-30",
			"days":  2,
			"entries": []map[string]any{
				{"uid": "s1", "type": "stop", "name": "西湖", "day": 1},
				{"uid": "c1", "type": "cost", "name": "午饭", "day": 1, "cents": 12000},
			},
		},
	})
	if code != 200 || !strings.Contains(trBody, `"revision":1`) {
		t.Fatalf("create trip failed: %d %s", code, trBody)
	}
	var trObj map[string]any
	_ = json.Unmarshal([]byte(trBody), &trObj)
	trID := trObj["id"].(string)
	// Stale revision -> 409
	if c, b := send("PUT", "/api/records/"+trID, f.tokenB, map[string]any{
		"kind": "trip",
		"body": map[string]any{"title": "杭州", "date": "2026-12-30", "days": 2, "revision": 0, "entries": []any{}},
	}); c != 409 {
		t.Fatalf("stale trip revision want 409 got %d %s", c, b)
	}
	// Planning update: set my_plan
	if c, b := send("PUT", "/api/records/"+trID, f.tokenB, map[string]any{
		"kind": "trip",
		"body": map[string]any{
			"base_plan": nil,
			"my_plan":   map[string]any{"start": "2026-12-29", "end": "2027-01-02", "pace": "轻松"},
		},
	}); c != 200 || !strings.Contains(b, `"revision":2`) {
		t.Fatalf("trip planning update failed: %d %s", c, b)
	}

	// 7. POST & PUT period (period.db)
	code, perBody := send("POST", "/api/records", f.tokenA, map[string]any{
		"kind":      "period",
		"client_id": "per-c1",
		"body":      map[string]any{"start": "2026-12-28", "length": 5, "flow": 3, "sex": []any{2}},
	})
	if code != 200 || !strings.Contains(perBody, `"start":"2026-12-28"`) {
		t.Fatalf("create period failed: %d %s", code, perBody)
	}
	var perObj map[string]any
	_ = json.Unmarshal([]byte(perBody), &perObj)
	perID := perObj["id"].(string)
	if c, b := send("PUT", "/api/records/"+perID, f.tokenB, map[string]any{
		"kind": "period",
		"body": map[string]any{"start": "2026-12-28", "length": 6, "content": "updated"},
	}); c != 200 || !strings.Contains(b, `"length":6`) {
		t.Fatalf("update period failed: %d %s", c, b)
	}

	// 8. Reject personal_wish via /api/records
	if c, b := send("POST", "/api/records", f.tokenA, map[string]any{"kind": "personal_wish", "body": map[string]any{"title": "x"}}); c != 422 {
		t.Fatalf("personal_wish via /api/records want 422 got %d %s", c, b)
	}
}
