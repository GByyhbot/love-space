package httpapi

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	_ "modernc.org/sqlite"
)

func doWriteReq(t *testing.T, srv *httptest.Server, method, path, token, body string, csrf bool, origin string) (*http.Response, []byte) {
	t.Helper()
	var rdr io.Reader
	if body != "" {
		rdr = bytes.NewBufferString(body)
	}
	req, err := http.NewRequest(method, srv.URL+path, rdr)
	if err != nil {
		t.Fatal(err)
	}
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	if csrf {
		req.Header.Set("X-Love-Space", "1")
	}
	if origin != "" {
		req.Header.Set("Origin", origin)
	}
	if token != "" {
		req.AddCookie(&http.Cookie{Name: "love_session", Value: token})
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp, b
}

func TestBatch3AWriteEndpoints(t *testing.T) {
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

	mustExec(`CREATE TABLE IF NOT EXISTS app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0)`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('content_revision', 1)`)
	mustExec(`INSERT OR REPLACE INTO app_state VALUES ('overview_revision', 1)`)
	mustExec(`CREATE TABLE IF NOT EXISTS webpush_subscriptions(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, endpoint_hash TEXT NOT NULL UNIQUE, payload TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS webpush_outbox(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL, subscription_id TEXT NOT NULL, user_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT, UNIQUE(notice_id,subscription_id))`)
	mustExec(`CREATE TABLE IF NOT EXISTS channels(id TEXT PRIMARY KEY, owner TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, config TEXT NOT NULL, events TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, quiet_start INTEGER NOT NULL DEFAULT 22, quiet_end INTEGER NOT NULL DEFAULT 8, interval INTEGER NOT NULL DEFAULT 300)`)
	mustExec(`CREATE TABLE IF NOT EXISTS deliveries(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL, channel_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT, UNIQUE(notice_id,channel_id))`)

	mustExec(`INSERT INTO webpush_subscriptions VALUES ('wp_a','uA','ha','s',1,1)`)
	mustExec(`INSERT INTO channels VALUES ('ch_a','uA','wecom','A','c','["comment","activity"]',1,22,8,300)`)

	mustExec(`INSERT INTO notices(id,user_id,event,title,record_id,created,seen,dedupe) VALUES ('n_act','uA','activity','t1','r_post',100,0,NULL)`)
	mustExec(`INSERT INTO notices(id,user_id,event,title,record_id,created,seen,dedupe) VALUES ('n_chat','uA','chat','c1','r_chat_ok',101,0,NULL)`)
	mustExec(`INSERT INTO notices(id,user_id,event,title,record_id,created,seen,dedupe) VALUES ('n_read','uA','activity','t2',NULL,102,1,NULL)`)

	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,attached,zone) VALUES ('m_rec1','uA','a.jpg','image/jpeg',1,'.jpg',?, 'ready',1,'chat')`, f.nowSec)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,attached,zone) VALUES ('m_rec2','uA','b.jpg','image/jpeg',1,'.jpg',?, 'ready',1,'chat')`, f.nowSec)

	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_post','post','uA','{"content":"hi"}',?,?)`, f.nowSec-10, f.nowSec-10)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('alb_lock','album','uA','{"name":"Secret","lock_mode":"personal"}',?,?)`, f.nowSec-10, f.nowSec-10)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_lockpost','post','uA','{"content":"nope","album":"alb_lock"}',?,?)`, f.nowSec-10, f.nowSec-10)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_other','post','uA','{"content":"shared","media":["m_rec2"]}',?,?)`, f.nowSec-10, f.nowSec-10)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_q','question','uA','{"title":"Q1"}',?,?)`, f.nowSec-10, f.nowSec-10)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_h','habit','uA','{"title":"Drink"}',?,?)`, f.nowSec-10, f.nowSec-10)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_chat_ok','chat','uA','{"content":"hello","media":["m_rec1","m_rec2"]}',?,?)`, f.nowSec-30, f.nowSec-30)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_chat_old','chat','uA','{"content":"old"}',?,?)`, f.nowSec-200, f.nowSec-200)

	var priorRead int
	if err := db.QueryRow("SELECT count(*) FROM notices WHERE user_id='uA' AND seen=1 AND event!='chat'").Scan(&priorRead); err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Unified CSRF / Origin enforcement on writes
	if r, _ := doWriteReq(t, srv, "POST", "/api/notices/n_act/read", f.tokenA, "", false, ""); r.StatusCode != 403 {
		t.Fatalf("missing X-Love-Space expected 403, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/notices/n_act/read", f.tokenA, "", true, "https://evil.example"); r.StatusCode != 403 {
		t.Fatalf("bad Origin expected 403, got %d", r.StatusCode)
	}

	// 2. Notices read & delete
	if r, _ := doWriteReq(t, srv, "POST", "/api/notices/n_chat/read", f.tokenA, "", true, ""); r.StatusCode != 404 {
		t.Fatalf("chat notice read-one expected 404, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/notices/n_act/read", f.tokenA, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("n_act read expected 200, got %d", r.StatusCode)
	}
	rDel, bDel := doWriteReq(t, srv, "DELETE", "/api/notices/read", f.tokenA, "", true, "")
	var delResp map[string]any
	_ = json.Unmarshal(bDel, &delResp)
	if rDel.StatusCode != 200 || int(delResp["deleted"].(float64)) != priorRead+1 {
		t.Fatalf("delete read notices unexpected: %d %s (want %d)", rDel.StatusCode, bDel, priorRead+1)
	}

	// 3. Like toggle + dedupe notice + fan-out + hidden personal album 404
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_lockpost/like", f.tokenB, "", true, ""); r.StatusCode != 404 {
		t.Fatalf("like hidden album post expected 404, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_post/like", f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("like expected 200, got %d", r.StatusCode)
	}
	// Toggle off then on again -> dedupe should keep only 1 like notice for uA
	_, _ = doWriteReq(t, srv, "POST", "/api/records/r_post/like", f.tokenB, "", true, "")
	_, _ = doWriteReq(t, srv, "POST", "/api/records/r_post/like", f.tokenB, "", true, "")

	// 4. Comments validation + add + delete ownership
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_post/comments", f.tokenB, `{"content":""}`, true, ""); r.StatusCode != 422 {
		t.Fatalf("empty comment expected 422, got %d", r.StatusCode)
	}
	rCom, bCom := doWriteReq(t, srv, "POST", "/api/records/r_post/comments", f.tokenB, `{"content":"nice post"}`, true, "")
	var comResp map[string]string
	_ = json.Unmarshal(bCom, &comResp)
	cid := comResp["id"]
	if rCom.StatusCode != 200 || cid == "" {
		t.Fatalf("comment failed: %d %s", rCom.StatusCode, bCom)
	}
	if r, _ := doWriteReq(t, srv, "DELETE", "/api/comments/"+cid, f.tokenA, "", true, ""); r.StatusCode != 404 {
		t.Fatalf("non-author delete comment expected 404, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "DELETE", "/api/comments/"+cid, f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("author delete comment expected 200, got %d", r.StatusCode)
	}

	// 5. Answer & Check
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_post/answer", f.tokenB, `{"content":"x"}`, true, ""); r.StatusCode != 422 {
		t.Fatalf("answer on post expected 422, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_q/answer", f.tokenB, `{"content":"ans1"}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("answer failed: %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_q/answer", f.tokenB, `{"content":"ans2"}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("answer update failed: %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_post/check", f.tokenB, "", true, ""); r.StatusCode != 422 {
		t.Fatalf("check on post expected 422, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_h/check", f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("check failed: %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_h/check", f.tokenB, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("duplicate check failed: %d", r.StatusCode)
	}

	// 6. Pin & Recall
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_chat_ok/pin", f.tokenB, "", true, ""); r.StatusCode != 403 {
		t.Fatalf("non-author pin expected 403, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_post/pin", f.tokenA, "", true, ""); r.StatusCode != 400 {
		t.Fatalf("pin non-chat expected 400, got %d", r.StatusCode)
	}
	_, bPin := doWriteReq(t, srv, "POST", "/api/records/r_chat_ok/pin", f.tokenA, "", true, "")
	var pinResp map[string]any
	_ = json.Unmarshal(bPin, &pinResp)
	if pinResp["pinned"] != true {
		t.Fatalf("expected pinned=true, got %s", bPin)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_chat_old/recall", f.tokenA, "", true, ""); r.StatusCode != 400 {
		t.Fatalf("old chat recall expected 400, got %d", r.StatusCode)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/records/r_chat_ok/recall", f.tokenA, "", true, ""); r.StatusCode != 200 {
		t.Fatalf("chat recall expected 200, got %d", r.StatusCode)
	}

	// Verify DB state
	vdb, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer vdb.Close()

	var m1, m2 int
	_ = vdb.QueryRow("SELECT attached FROM media WHERE id='m_rec1'").Scan(&m1)
	_ = vdb.QueryRow("SELECT attached FROM media WHERE id='m_rec2'").Scan(&m2)
	if m1 != 0 || m2 != 1 {
		t.Fatalf("expected m_rec1 attached=0, m_rec2 attached=1 (still used by r_other), got %d/%d", m1, m2)
	}
	var cRev, oRev int
	_ = vdb.QueryRow("SELECT value FROM app_state WHERE key='content_revision'").Scan(&cRev)
	_ = vdb.QueryRow("SELECT value FROM app_state WHERE key='overview_revision'").Scan(&oRev)
	if cRev != 5 || oRev != 5 {
		t.Fatalf("expected revisions 5/5 (3 likes + 1 comment), got %d/%d", cRev, oRev)
	}
	var likeNotices, commentNotices, ansNotices, checkNotices, deliveries, outbox int
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE user_id='uA' AND dedupe='like:r_post:uA'").Scan(&likeNotices)
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE user_id='uA' AND event='comment' AND dedupe IS NULL").Scan(&commentNotices)
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE user_id='uA' AND title='对方回答了情侣问答'").Scan(&ansNotices)
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE user_id='uA' AND title='对方完成了打卡「Drink」'").Scan(&checkNotices)
	_ = vdb.QueryRow("SELECT count(*) FROM deliveries").Scan(&deliveries)
	_ = vdb.QueryRow("SELECT count(*) FROM webpush_outbox").Scan(&outbox)
	if likeNotices != 1 || commentNotices != 1 || ansNotices != 1 || checkNotices != 1 {
		t.Fatalf("unexpected notice counts: like=%d comment=%d ans=%d check=%d", likeNotices, commentNotices, ansNotices, checkNotices)
	}
	if deliveries != 4 || outbox != 4 {
		t.Fatalf("expected 4 deliveries and 4 webpush_outbox rows, got %d/%d", deliveries, outbox)
	}
}
