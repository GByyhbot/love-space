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

func TestBatch3EWriteEndpoints(t *testing.T) {
	f := setupFixture(t, true, false)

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

	coverInbox := mkFile(filepath.Join("media", "inbox", month, "m_cov.jpg"))
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_cov','uA','cov.jpg','image/jpeg',8,'.jpg','ready',?,0,'')`, ts)

	poseInbox := mkFile(filepath.Join("media", "inbox", month, "m_pose.png"))
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_pose','uA','pose.png','image/png',8,'.png','ready',?,0,'')`, ts)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_priv_b','uB','secret.jpg','image/jpeg',8,'.jpg','ready',?,1,'private')`, ts)
	privBody := encPrivJSON(t, f.rawKey, "d_b", "diary", `{"content":"secret","media":["m_priv_b"]}`)
	mustExec(`INSERT INTO records VALUES ('d_b','diary','uB',?,100,100,NULL,NULL,NULL)`, privBody)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_vid_e','uA','v.mp4','video/mp4',8,'.mp4','ready',?,1,'timeline')`, ts)

	exclOrig := mkFile(filepath.Join("media", "timeline", "image", month, "m_excl.jpg"))
	exclPrev := mkFile(filepath.Join("media", "timeline", "image", month, "m_excl.preview.jpg"))
	sharedOrig := mkFile(filepath.Join("media", "timeline", "image", month, "m_shr.jpg"))
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,preview,created,attached,zone) VALUES ('m_excl','uA','excl.jpg','image/jpeg',8,'.jpg','ready','m_excl.preview.jpg',?,1,'timeline')`, ts)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,status,created,attached,zone) VALUES ('m_shr','uA','shr.jpg','image/jpeg',8,'.jpg','ready',?,1,'timeline')`, ts)

	mustExec(`INSERT INTO records VALUES ('trip_e','trip','uA','{"title":"Trip","revision":3}',100,100,NULL,100,NULL)`)
	mustExec(`INSERT INTO records VALUES ('music_e','music','uA','{"title":"Song"}',100,100,NULL,100,NULL)`)
	mustExec(`INSERT INTO records VALUES ('alb_pub','album','uA','{"title":"Pub","lock_mode":"none"}',100,100,NULL,100,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_pub','post','uA','{"content":"hi","album":"alb_pub"}',101,101,NULL,101,NULL)`)
	mustExec(`INSERT INTO records VALUES ('alb_priv','album','uA','{"title":"Priv","lock_mode":"personal"}',100,100,NULL,100,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_priv','post','uA','{"content":"secret","album":"alb_priv"}',101,101,NULL,101,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_orphan_alb','post','uA','{"content":"orph","album":"no_such_alb"}',101,101,100,101,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_purge','post','uA','{"content":"del","media":["m_excl","m_shr"]}',101,101,100,101,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_keep','post','uA','{"content":"keep","media":["m_shr"]}',102,102,NULL,102,NULL)`)
	mustExec(`INSERT INTO records VALUES ('post_live','post','uA','{"content":"live"}',103,103,NULL,103,NULL)`)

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

	// 1. PUT /api/space
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{"name": "S", "timezone": "Invalid/Zone"}); code != 422 {
		t.Fatalf("bad timezone want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{"name": "S", "since": "2026-13-40"}); code != 422 {
		t.Fatalf("bad since want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{"name": "S", "theme": "custom", "custom_color": "red"}); code != 422 {
		t.Fatalf("bad custom color want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{"name": "S", "cover": "m_priv_b"}); code != 422 {
		t.Fatalf("foreign cover want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{
		"name":             "Our Space",
		"since":            "2024-05-20",
		"cover":            "m_cov",
		"cover_pos":        map[string]any{"x": 150, "y": -5, "z": 0.2},
		"theme":            "custom",
		"custom_color":     "#abcdef",
		"chat_bg":          "sakura",
		"chat_bg_dim":      40,
		"chat_bubble":      "p1/1000.png",
		"chat_bubble_fg":   "light",
		"chat_bubble_swap": false,
	}); code != 200 {
		t.Fatalf("valid space save want 200 got %d %s", code, body)
	}
	if _, err := os.Stat(coverInbox); !os.IsNotExist(err) {
		t.Fatalf("cover file should have moved out of inbox")
	}
	if _, err := os.Stat(filepath.Join(f.dir, "media", "space", month, "m_cov.jpg")); err != nil {
		t.Fatalf("cover file missing in media/space/%s: %v", month, err)
	}
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{
		"name":           "Our Space",
		"since":          "2024-05-20",
		"cover":          "m_cov",
		"theme":          "rose",
		"chat_bg_target": "missing",
		"chat_bg":        "night",
	}); code != 422 {
		t.Fatalf("unknown target want 422 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/space", f.tokenA, map[string]any{
		"name":           "Our Space",
		"since":          "2024-05-20",
		"cover":          "m_cov",
		"theme":          "rose",
		"chat_bg_target": "uB",
		"chat_bg":        "night",
		"chat_bg_dim":    20,
	}); code != 200 {
		t.Fatalf("target bg save want 200 got %d %s", code, body)
	}

	db, _ = sql.Open("sqlite", f.dbPath)
	var spaceRaw string
	if err := db.QueryRow("SELECT value FROM settings WHERE key='space'").Scan(&spaceRaw); err != nil {
		t.Fatal(err)
	}
	var spaceMap map[string]any
	_ = json.Unmarshal([]byte(spaceRaw), &spaceMap)
	if spaceMap["chat_bg"] != "sakura" || spaceMap["chat_bubble"] != "p1/1000.png" || spaceMap["chat_bubble_swap"] != false {
		t.Fatalf("space partial update lost defaults: %s", spaceRaw)
	}
	if spaceMap["custom_color"] != "" {
		t.Fatalf("non-custom theme should clear custom_color: %s", spaceRaw)
	}
	cp := spaceMap["cover_pos"].(map[string]any)
	if cp["x"] != 100.0 || cp["y"] != 0.0 || cp["z"] != 1.0 {
		t.Fatalf("cover_pos clamp mismatch: %+v", cp)
	}
	var covZone string
	var covAtt int
	_ = db.QueryRow("SELECT zone, attached FROM media WHERE id='m_cov'").Scan(&covZone, &covAtt)
	if covZone != "space" || covAtt != 1 {
		t.Fatalf("cover media not classified: zone=%s attached=%d", covZone, covAtt)
	}
	_ = db.Close()

	// 2. PUT /api/pose-ai/history
	big := strings.Repeat("x", 3900)
	var bigItems []map[string]any
	for i := 0; i < 30; i++ {
		bigItems = append(bigItems, map[string]any{
			"id": "i", "prompt": big, "provider": big[:2000], "model": big[:2000], "recipeSummary": big[:2000],
		})
	}
	if code, body := send("PUT", "/api/pose-ai/history", f.tokenA, map[string]any{"items": bigItems}); code != 413 {
		t.Fatalf("oversize pose-ai history want 413 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/pose-ai/history", f.tokenA, map[string]any{
		"items": []map[string]any{{"id": "p1", "imageUrl": "/media/m_priv_b"}},
	}); code != 403 {
		t.Fatalf("foreign image in pose-ai history want 403 got %d %s", code, body)
	}
	if code, body := send("PUT", "/api/pose-ai/history", f.tokenA, map[string]any{
		"items": []map[string]any{{"id": "p1", "imageUrl": "/media/m_vid_e"}},
	}); code != 403 {
		t.Fatalf("video in pose-ai history want 403 got %d %s", code, body)
	}
	validItems := []map[string]any{
		{"id": "p1", "createdAt": 123, "prompt": "hi", "imageUrl": "/media/m_pose?v=1"},
		{"id": "p2", "createdAt": 124, "imageUrl": "data:image/png;base64,AAAA"},
	}
	if code, body := send("PUT", "/api/pose-ai/history", f.tokenA, map[string]any{"items": validItems}); code != 200 {
		t.Fatalf("pose-ai history save want 200 got %d %s", code, body)
	}
	if _, err := os.Stat(poseInbox); !os.IsNotExist(err) {
		t.Fatalf("pose image should have moved out of inbox")
	}
	if _, err := os.Stat(filepath.Join(f.dir, "media", "space", month, "m_pose.png")); err != nil {
		t.Fatalf("pose image missing in media/space: %v", err)
	}
	if code, body := send("PUT", "/api/pose-ai/history", f.tokenA, map[string]any{"items": validItems}); code != 200 || !strings.Contains(body, `"unchanged":true`) {
		t.Fatalf("unchanged pose-ai history mismatch: %d %s", code, body)
	}
	if getCode, getBody := send("GET", "/api/pose-ai/history", f.tokenB, nil); getCode != 200 || !strings.Contains(getBody, "/media/m_pose?v=1") || strings.Contains(getBody, "data:image") {
		t.Fatalf("GET pose-ai history mismatch: %d %s", getCode, getBody)
	}

	// 3. DELETE /api/records/{rid} & /api/trips/{rid}/revisions/{revision}
	if code, body := send("DELETE", "/api/trips/trip_e/revisions/2", f.tokenA, nil); code != 409 {
		t.Fatalf("stale trip revision want 409 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/trips/music_e/revisions/1", f.tokenA, nil); code != 404 {
		t.Fatalf("non-trip revision delete want 404 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/trips/trip_e/revisions/3", f.tokenB, nil); code != 200 {
		t.Fatalf("matching trip revision want 200 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/records/music_e", f.tokenB, nil); code != 403 {
		t.Fatalf("non-author music delete want 403 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/records/alb_pub", f.tokenA, nil); code != 200 {
		t.Fatalf("delete pub album want 200 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/records/alb_priv", f.tokenA, nil); code != 200 {
		t.Fatalf("delete priv album want 200 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/records/per_1", f.tokenB, nil); code != 200 {
		t.Fatalf("delete period want 200 got %d %s", code, body)
	}

	db, _ = sql.Open("sqlite", f.dbPath)
	var postPubBody string
	_ = db.QueryRow("SELECT body FROM records WHERE id='post_pub'").Scan(&postPubBody)
	if !strings.Contains(postPubBody, `"album":""`) {
		t.Fatalf("pub album child post album should be cleared, got %s", postPubBody)
	}
	var postPrivDel sql.NullFloat64
	_ = db.QueryRow("SELECT deleted FROM records WHERE id='post_priv'").Scan(&postPrivDel)
	if !postPrivDel.Valid {
		t.Fatalf("priv album child post should be soft-deleted")
	}
	_ = db.Close()

	// 4. POST /api/records/{rid}/restore
	if code, body := send("POST", "/api/records/post_priv/restore", f.tokenB, nil); code != 404 {
		t.Fatalf("wrong author restore want 404 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/post_priv/restore", f.tokenA, nil); code != 409 {
		t.Fatalf("restore post under deleted personal album want 409 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/post_orphan_alb/restore", f.tokenA, nil); code != 409 {
		t.Fatalf("restore post with missing album want 409 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/per_1/restore", f.tokenB, nil); code != 404 {
		t.Fatalf("wrong author period restore want 404 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/per_1/restore", f.tokenA, nil); code != 200 {
		t.Fatalf("period restore want 200 got %d %s", code, body)
	}

	// 5. POST /api/records/{rid}/purge
	if code, body := send("POST", "/api/records/post_live/purge", f.tokenA, nil); code != 404 {
		t.Fatalf("purge live record want 404 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/post_purge/purge", f.tokenB, nil); code != 404 {
		t.Fatalf("wrong author purge want 404 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/alb_priv/purge", f.tokenA, nil); code != 409 {
		t.Fatalf("purge personal album with linked post want 409 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/post_purge/purge", f.tokenA, nil); code != 200 {
		t.Fatalf("purge post want 200 got %d %s", code, body)
	}
	if _, err := os.Stat(exclOrig); !os.IsNotExist(err) {
		t.Fatalf("exclusive media original should be deleted")
	}
	if _, err := os.Stat(exclPrev); !os.IsNotExist(err) {
		t.Fatalf("exclusive media preview should be deleted")
	}
	if _, err := os.Stat(sharedOrig); err != nil {
		t.Fatalf("shared media original must be kept: %v", err)
	}
	db, _ = sql.Open("sqlite", f.dbPath)
	var cnt int
	_ = db.QueryRow("SELECT count(*) FROM media WHERE id='m_excl'").Scan(&cnt)
	if cnt != 0 {
		t.Fatalf("m_excl row should be purged")
	}
	_ = db.QueryRow("SELECT count(*) FROM media WHERE id='m_shr'").Scan(&cnt)
	if cnt != 1 {
		t.Fatalf("m_shr row should be preserved")
	}
	_ = db.Close()

	// Period purge lifecycle
	if code, body := send("POST", "/api/records/per_1/purge", f.tokenA, nil); code != 404 {
		t.Fatalf("purge active period want 404 got %d %s", code, body)
	}
	if code, body := send("DELETE", "/api/records/per_1", f.tokenA, nil); code != 200 {
		t.Fatalf("re-delete period want 200 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/per_1/purge", f.tokenB, nil); code != 404 {
		t.Fatalf("wrong author period purge want 404 got %d %s", code, body)
	}
	if code, body := send("POST", "/api/records/per_1/purge", f.tokenA, nil); code != 200 {
		t.Fatalf("author period purge want 200 got %d %s", code, body)
	}
}
