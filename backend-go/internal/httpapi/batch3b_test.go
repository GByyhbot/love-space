package httpapi

import (
	"database/sql"
	"encoding/json"
	"testing"

	_ "modernc.org/sqlite"
)

func TestBatch3BWriteEndpoints(t *testing.T) {
	f := setupFixture(t, false, false)

	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	dbClosed := false
	defer func() {
		if !dbClosed {
			_ = db.Close()
		}
	}()
	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}

	mustExec(`CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value TEXT NOT NULL)`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('peer_revision', '1')`)
	mustExec(`CREATE TABLE IF NOT EXISTS invites(token TEXT PRIMARY KEY, expires REAL NOT NULL, used INTEGER NOT NULL DEFAULT 0)`)
	mustExec(`CREATE TABLE IF NOT EXISTS imports(id TEXT PRIMARY KEY, platform TEXT NOT NULL, title TEXT NOT NULL, author TEXT NOT NULL, participants TEXT NOT NULL DEFAULT '[]', me TEXT NOT NULL DEFAULT '', message_count INTEGER NOT NULL DEFAULT 0, start_at REAL, end_at REAL, created REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS import_messages(id INTEGER PRIMARY KEY AUTOINCREMENT, import_id TEXT NOT NULL REFERENCES imports(id) ON DELETE CASCADE, sender TEXT NOT NULL, content TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text', sent_at REAL, day TEXT NOT NULL DEFAULT '', mine INTEGER NOT NULL DEFAULT 0, media_id TEXT NOT NULL DEFAULT '')`)
	mustExec(`CREATE TABLE IF NOT EXISTS webpush_subscriptions(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, endpoint_hash TEXT NOT NULL UNIQUE, payload TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS channels(id TEXT PRIMARY KEY, owner TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, config TEXT NOT NULL, events TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, quiet_start INTEGER NOT NULL DEFAULT 22, quiet_end INTEGER NOT NULL DEFAULT 8, interval INTEGER NOT NULL DEFAULT 300)`)
	mustExec(`CREATE TABLE IF NOT EXISTS deliveries(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL, channel_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_events(id TEXT PRIMARY KEY, user TEXT NOT NULL, type TEXT NOT NULL, ts REAL NOT NULL, summary TEXT, pushed INTEGER NOT NULL DEFAULT 0, created REAL, source TEXT, scene TEXT, note TEXT, place_name TEXT, client_id TEXT, ack_by TEXT, ack_emoji TEXT, ack_at REAL, payload TEXT)`)

	mustExec(`INSERT INTO imports VALUES ('imp1','wechat','Chat','uA','[]','A',1,100,100,100)`)
	mustExec(`INSERT INTO import_messages(import_id,sender,content) VALUES ('imp1','A','hi')`)
	mustExec(`INSERT INTO channels VALUES ('ch1','uA','wecom','A','c','["peer"]',1,22,8,300)`)
	mustExec(`INSERT INTO channels VALUES ('ch2','uB','wecom','B','c','["peer"]',1,22,8,300)`)
	mustExec(`INSERT INTO deliveries VALUES ('d1','n1','ch1','failed',3,100,NULL,'boom')`)
	mustExec(`INSERT INTO deliveries VALUES ('d2','n1','ch2','failed',3,100,NULL,'boom')`)
	// endpoint_hash = sha256("https://push.example/ep1")
	mustExec(`INSERT INTO webpush_subscriptions VALUES ('wp1','uA','3a27b33a511e7d538bf4488022719d70615d2394ef51cf7717ff82bc9b3b4e01','sealed',1,1)`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene) VALUES ('ev_a','uA','manual_report',100,'平安到家啦',1,100,'manual','arrive_home')`)

	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// 1. /api/invite rejects when 2 users already bound
	if r, _ := doWriteReq(t, srv, "POST", "/api/invite", f.tokenA, "", true, ""); r.StatusCode != 409 {
		t.Fatalf("invite with 2 users expected 409, got %d", r.StatusCode)
	}

	// 2. /api/imports delete + 404
	if r, _ := doWriteReq(t, srv, "DELETE", "/api/imports/missing", f.tokenA, "", true, ""); r.StatusCode != 404 {
		t.Fatalf("missing import delete expected 404, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "DELETE", "/api/imports/imp1", f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("shared import delete expected 200, got %d", r.StatusCode)
	}

	// 3. /api/deliveries/{did}/retry (owner only) & /api/channels/{cid} delete (owner only)
	if r, _ := doWriteReq(t, srv, "POST", "/api/deliveries/d1/retry", f.tokenA, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("retry delivery expected 200, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/deliveries/d2/retry", f.tokenA, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("retry other user delivery expected 200 noop, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "DELETE", "/api/channels/ch1", f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("delete other channel expected 200 noop, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "DELETE", "/api/channels/ch2", f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("delete own channel expected 200, got %d", r.StatusCode)
	}

	// 4. /api/webpush/unsubscribe
	if r, _ := doWriteReq(t, srv, "POST", "/api/webpush/unsubscribe", f.tokenA, `{"endpoint":""}`, true, ""); r.StatusCode != 422 {
		t.Fatalf("empty endpoint expected 422, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/webpush/unsubscribe", f.tokenA, `{"endpoint":"https://push.example/other"}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("unsub other expected 200, got %d", r.StatusCode)
	}

	// 5. /api/peer/collector-state (validation + expected=true + expected=false resets stale state)
	if r, _ := doWriteReq(t, srv, "PUT", "/api/peer/collector-state", f.tokenA, `{"expected":"yes"}`, true, ""); r.StatusCode != 422 {
		t.Fatalf("non-bool expected -> 422, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "PUT", "/api/peer/collector-state", f.tokenA, `{"expected":true,"sample_interval_min":60,"sampling_mode":"continuous"}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("collector-state true failed: %d", r.StatusCode)
	}
	_, bCol := doWriteReq(t, srv, "PUT", "/api/peer/collector-state", f.tokenA, `{"expected":false}`, true, "")
	var col map[string]any
	_ = json.Unmarshal(bCol, &col)
	if col["expected"] != false || int(col["sample_interval_min"].(float64)) != 60 || col["sampling_mode"] != "continuous" {
		t.Fatalf("unexpected collector-state response: %s", bCol)
	}

	// 6. /api/peer/report-presets
	_, bPre := doWriteReq(t, srv, "PUT", "/api/peer/report-presets", f.tokenA, `{"presets":[{"scene":"coffee","label":"喝咖啡","emoji":"☕"},{"scene":"","label":"skip"}]}`, true, "")
	var pre map[string]any
	_ = json.Unmarshal(bPre, &pre)
	if len(pre["presets"].([]any)) != 1 || int(pre["peer_revision"].(float64)) != 2 {
		t.Fatalf("unexpected presets response: %s", bPre)
	}

	// 7. /api/peer/sos
	rSos, bSos := doWriteReq(t, srv, "POST", "/api/peer/sos", f.tokenA, "", true, "")
	var sos map[string]any
	_ = json.Unmarshal(bSos, &sos)
	if rSos.StatusCode != 200 || sos["id"].(string) == "" {
		t.Fatalf("sos failed: %d %s", rSos.StatusCode, bSos)
	}

	// 8. /api/peer/events/{event_id}/ack
	if r, _ := doWriteReq(t, srv, "POST", "/api/peer/events/missing/ack", f.tokenB, `{"emoji":"👍"}`, true, ""); r.StatusCode != 404 {
		t.Fatalf("missing ack expected 404, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/peer/events/ev_a/ack", f.tokenA, `{"emoji":"👍"}`, true, ""); r.StatusCode != 400 {
		t.Fatalf("self ack expected 400, got %d", r.StatusCode)
	}
	rAck, bAck := doWriteReq(t, srv, "POST", "/api/peer/events/ev_a/ack", f.tokenB, `{"emoji":"💗"}`, true, "")
	var ack map[string]any
	_ = json.Unmarshal(bAck, &ack)
	if rAck.StatusCode != 200 || int(ack["peer_revision"].(float64)) != 4 {
		t.Fatalf("ack failed: %d %s", rAck.StatusCode, bAck)
	}

	// 9. /api/logout clears session cookie and invalidates session
	rOut, _ := doWriteReq(t, srv, "POST", "/api/logout", f.tokenB, "", true, "")
	if rOut.StatusCode != 200 {
		t.Fatalf("logout failed: %d", rOut.StatusCode)
	}
	if rMe, _ := doReq(t, srv, "GET", "/api/me", f.tokenB); rMe.StatusCode != 401 {
		t.Fatalf("after logout /api/me should return 401, got %d", rMe.StatusCode)
	}

	// Verify DB side effects
	vdb, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer vdb.Close()

	var d1Status, d2Status, staleState string
	_ = vdb.QueryRow("SELECT status FROM deliveries WHERE id='d1'").Scan(&d1Status)
	_ = vdb.QueryRow("SELECT status FROM deliveries WHERE id='d2'").Scan(&d2Status)
	_ = vdb.QueryRow("SELECT value FROM app_state WHERE key='peer_loc_stale_state:uA'").Scan(&staleState)
	if d1Status != "pending" || d2Status != "failed" {
		t.Fatalf("delivery retry ownership mismatch: d1=%s d2=%s", d1Status, d2Status)
	}
	if staleState != `{"armed":true,"outage_since":null,"alerted_at":null,"reminded_at":null}` {
		t.Fatalf("stale state not reset: %q", staleState)
	}
	var chCount, sosCount, ackNotices int
	_ = vdb.QueryRow("SELECT count(*) FROM channels").Scan(&chCount)
	_ = vdb.QueryRow("SELECT count(*) FROM peer_events WHERE type='sos' AND pushed=2").Scan(&sosCount)
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE event='peer_report_ack' AND user_id='uA'").Scan(&ackNotices)
	if chCount != 1 || sosCount != 1 || ackNotices != 1 {
		t.Fatalf("unexpected DB counts: ch=%d sos=%d ackNotices=%d", chCount, sosCount, ackNotices)
	}
}
