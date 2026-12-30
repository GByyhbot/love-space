package httpapi

import (
	"database/sql"
	"encoding/json"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func TestBatch2DEndpointsAndReconciliation(t *testing.T) {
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

	mustExec(`CREATE TABLE app_state(key TEXT PRIMARY KEY, value TEXT NOT NULL)`)
	mustExec(`CREATE TABLE peer_events(id TEXT PRIMARY KEY, user TEXT NOT NULL, type TEXT NOT NULL, ts REAL NOT NULL, summary TEXT, pushed INTEGER NOT NULL DEFAULT 0, created REAL, source TEXT, scene TEXT, note TEXT, place_name TEXT, client_id TEXT, ack_by TEXT, ack_emoji TEXT, ack_at REAL, payload TEXT)`)
	mustExec(`CREATE TABLE peer_location_latest(user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL, battery INTEGER, charging INTEGER, net TEXT, wifi TEXT, updated REAL NOT NULL, state_updated REAL, place_name TEXT NOT NULL DEFAULT '')`)
	mustExec(`CREATE TABLE peer_usage_daily(user TEXT NOT NULL, day TEXT NOT NULL, screen_sec INTEGER NOT NULL DEFAULT 0, unlocks INTEGER NOT NULL DEFAULT 0, top_apps TEXT NOT NULL DEFAULT '[]', updated REAL NOT NULL, PRIMARY KEY(user, day))`)
	mustExec(`CREATE TABLE peer_usage_snapshots(user TEXT NOT NULL, day TEXT NOT NULL, snapshot_end REAL NOT NULL, screen_sec INTEGER NOT NULL DEFAULT 0, unlocks INTEGER NOT NULL DEFAULT 0, hourly_json TEXT NOT NULL DEFAULT '[]', top_apps_json TEXT NOT NULL DEFAULT '[]', sessions_json TEXT NOT NULL DEFAULT '[]', screen_windows_json TEXT NOT NULL DEFAULT '[]', folded_count INTEGER NOT NULL DEFAULT 0, updated REAL NOT NULL, PRIMARY KEY(user, day))`)
	mustExec(`CREATE TABLE imports(id TEXT PRIMARY KEY, platform TEXT NOT NULL, title TEXT NOT NULL, author TEXT NOT NULL, participants TEXT NOT NULL DEFAULT '[]', me TEXT NOT NULL DEFAULT '', message_count INTEGER NOT NULL DEFAULT 0, start_at REAL, end_at REAL, created REAL NOT NULL)`)
	mustExec(`CREATE TABLE import_messages(id INTEGER PRIMARY KEY AUTOINCREMENT, import_id TEXT NOT NULL, sender TEXT NOT NULL, content TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text', sent_at REAL, day TEXT NOT NULL DEFAULT '', mine INTEGER NOT NULL DEFAULT 0, media_id TEXT NOT NULL DEFAULT '')`)
	mustExec(`CREATE TABLE webpush_subscriptions(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, endpoint_hash TEXT NOT NULL UNIQUE, payload TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL)`)
	mustExec(`CREATE TABLE channels(id TEXT PRIMARY KEY, owner TEXT NOT NULL, kind TEXT NOT NULL, name TEXT NOT NULL, config TEXT NOT NULL, events TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, quiet_start INTEGER NOT NULL DEFAULT 22, quiet_end INTEGER NOT NULL DEFAULT 8, interval INTEGER NOT NULL DEFAULT 300)`)
	mustExec(`CREATE TABLE deliveries(id TEXT PRIMARY KEY, notice_id TEXT NOT NULL, channel_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, sent_at REAL, error TEXT)`)

	loc := time.FixedZone("CST", 8*3600)
	nowLocal := time.Unix(int64(f.nowSec), 0).In(loc)
	todayStr := nowLocal.Format("2006-01-02")
	yestStr := nowLocal.AddDate(0, 0, -1).Format("2006-01-02")
	dayStart := float64(time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, loc).Unix())

	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', '{"name":"P","timezone":"Asia/Shanghai"}')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_revision', '7')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_map_places:uA', '{"work":{"lat":31.23,"lng":121.47}}')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_home:uA', '{"lat":31.20,"lng":121.40,"last":100,"away":false}')`)

	// uA: type_only + battery=false + stream; uB: halted (global_off=true)
	mustExec(`INSERT INTO app_state VALUES ('peer_settings:uA', ?)`,
		`{"location":true,"track":true,"events":true,"usage":true,"policy":{"global_off":false,"location_level":"exact","usage_level":"full","app_level":"stream","network_level":"type_only","battery":false,"fold_short":true}}`)
	mustExec(`INSERT INTO app_state VALUES ('peer_settings:uB', ?)`,
		`{"location":true,"track":true,"events":true,"usage":true,"policy":{"global_off":true,"location_level":"exact","usage_level":"full","app_level":"stream","network_level":"ssid","battery":true}}`)

	mustExec(`INSERT INTO peer_location_latest VALUES ('uA',31.21,121.41,10.0,1.2,88,1,'wifi','SecretSSID',?,?,'家')`, f.nowSec*1000, f.nowSec)
	mustExec(`INSERT INTO peer_location_latest VALUES ('uB',31.22,121.42,12.0,0.0,55,0,'cell','',?,?,'单位')`, f.nowSec, f.nowSec)

	// uA usage via snapshot + tail
	snapEnd := dayStart + 600
	mustExec(`INSERT INTO peer_usage_snapshots VALUES ('uA',?,?,300,3,'[]','[]',?,?,1,?)`,
		todayStr, snapEnd,
		`[{"app":"微信","start":`+itoa64(int64(dayStart+100))+`,"end":`+itoa64(int64(dayStart+400))+`,"masked":false}]`,
		`[[`+itoa64(int64(dayStart+100))+`,`+itoa64(int64(dayStart+400))+`]]`,
		snapEnd,
	)
	mustExec(`INSERT INTO peer_usage_daily VALUES ('uA',?,100,5,'[]',?)`, todayStr, f.nowSec)
	mustExec(`INSERT INTO peer_usage_daily VALUES ('uA',?,120,2,'[{"app":"B站","sec":60}]',?)`, yestStr, f.nowSec)
	// Tail event for uA after snapEnd + active usage.now right near nowSec
	mustExec(`INSERT INTO peer_events(id,user,type,ts,payload) VALUES ('u_t1','uA','state.screen',?,?)`,
		snapEnd+100, `{"session_sec":60}`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,payload) VALUES ('u_t2','uA','usage.session',?,?)`,
		snapEnd+100, `{"app":"抖音","start":`+itoa64(int64(snapEnd+40))+`,"end":`+itoa64(int64(snapEnd+100))+`}`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,payload) VALUES ('u_t3','uA','state.net',?,?)`,
		snapEnd+110, `{"net":"wifi","ssid":"HomeWiFi"}`)
	// uB usage via events (no snapshot)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,payload) VALUES ('b_s1','uB','state.screen',?,?)`,
		dayStart+200, `{"session_sec":120}`)
	mustExec(`INSERT INTO peer_usage_daily VALUES ('uB',?,0,4,'[]',?)`, todayStr, f.nowSec)

	// Imports
	mustExec(`INSERT INTO imports VALUES ('imp1','wechat','Chat 1','uA','["A","B"]','A',3,100,300,1000)`)
	mustExec(`INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id) VALUES ('imp1','A','first msg','text',100,'2026-12-28',1,'')`)
	mustExec(`INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id) VALUES ('imp1','B','hello world','text',200,'2026-12-29',0,'')`)
	mustExec(`INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id) VALUES ('imp1','A','last msg','text',300,'2026-12-29',1,'m1')`)

	// Webpush, channels, deliveries
	mustExec(`INSERT INTO webpush_subscriptions VALUES ('wp1','uA','hash1','sealed',100,100)`)
	mustExec(`INSERT INTO channels VALUES ('ch1','uA','wecom','Work','SUPER_SECRET_CFG','["chat","peer_alert"]',1,22,8,300)`)
	mustExec(`INSERT INTO notices(id,user_id,event,title,created,seen) VALUES ('n1','uA','chat','New Msg',500,0)`)
	mustExec(`INSERT INTO deliveries VALUES ('d1','n1','ch1','sent',1,500,505,NULL)`)

	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// Unauthenticated 401
	for _, p := range []string{
		"/api/peer/places", "/api/peer/status", "/api/peer/state-daily", "/api/peer/usage-daily",
		"/api/imports", "/api/imports/imp1/messages", "/api/webpush", "/api/channels", "/api/deliveries",
	} {
		if resp, _ := doReq(t, srv, "GET", p, ""); resp.StatusCode != 401 {
			t.Fatalf("%s expected 401, got %d", p, resp.StatusCode)
		}
	}

	// 1. /api/peer/places + Cache-Control header
	rPlaces, bPlaces := doReq(t, srv, "GET", "/api/peer/places", f.tokenA)
	if rPlaces.StatusCode != 200 || rPlaces.Header.Get("Cache-Control") != "private, no-store" {
		t.Fatalf("places header/status wrong: %d %q", rPlaces.StatusCode, rPlaces.Header.Get("Cache-Control"))
	}
	var places map[string]any
	_ = json.Unmarshal(bPlaces, &places)
	if places["arrival"] != true || places["home"] == nil || places["work"] == nil || places["center"] == nil {
		t.Fatalf("unexpected places: %+v", places)
	}

	// 2. /api/peer/status: A sees B halted; B sees A trimmed (wifi=nil, battery=nil, charging=nil)
	_, bStA := doReq(t, srv, "GET", "/api/peer/status", f.tokenA)
	var stA map[string]any
	_ = json.Unmarshal(bStA, &stA)
	if int(stA["revision"].(float64)) != 7 {
		t.Fatalf("unexpected revision: %+v", stA)
	}
	if stA["peer"].(map[string]any)["location"] != nil || stA["peer"].(map[string]any)["halted"].(map[string]any)["reason"] != "off" {
		t.Fatalf("A should see B halted with nil location: %+v", stA["peer"])
	}
	_, bStB := doReq(t, srv, "GET", "/api/peer/status", f.tokenB)
	var stB map[string]any
	_ = json.Unmarshal(bStB, &stB)
	peerLocB := stB["peer"].(map[string]any)["location"].(map[string]any)
	if peerLocB["wifi"] != nil || peerLocB["battery"] != nil || peerLocB["charging"] != nil || peerLocB["net"] != "wifi" {
		t.Fatalf("B did not get trimmed location for A: %+v", peerLocB)
	}

	// 3. /api/peer/state-daily
	_, bSdA := doReq(t, srv, "GET", "/api/peer/state-daily?date="+todayStr, f.tokenA)
	var sdA map[string]any
	_ = json.Unmarshal(bSdA, &sdA)
	if int(sdA["mine"].(map[string]any)["screen_sec"].(float64)) != 360 || int(sdA["mine"].(map[string]any)["unlocks"].(float64)) != 5 {
		t.Fatalf("unexpected state-daily mine: %+v", sdA)
	}
	if sdA["peer"].(map[string]any)["closed_off"] != true || int(sdA["peer"].(map[string]any)["screen_sec"].(float64)) != 0 {
		t.Fatalf("unexpected state-daily peer (halted): %+v", sdA["peer"])
	}

	// 4. /api/peer/usage-daily
	if resp, _ := doReq(t, srv, "GET", "/api/peer/usage-daily?date=bad", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("expected 422 for bad date, got %d", resp.StatusCode)
	}
	_, bUdA := doReq(t, srv, "GET", "/api/peer/usage-daily?date="+todayStr, f.tokenA)
	var udA map[string]any
	_ = json.Unmarshal(bUdA, &udA)
	mineUd := udA["mine"].(map[string]any)
	if int(mineUd["screen_sec"].(float64)) != 360 || int(mineUd["yesterday_screen_sec"].(float64)) != 120 || int(mineUd["folded_count"].(float64)) != 1 {
		t.Fatalf("unexpected usage-daily mine: %+v", mineUd)
	}
	if len(mineUd["top_apps"].([]any)) != 2 || len(mineUd["sessions"].([]any)) != 2 {
		t.Fatalf("expected 2 top_apps and 2 sessions, got %+v", mineUd)
	}

	// 5. /api/imports & /api/imports/{iid}/messages
	_, bImp := doReq(t, srv, "GET", "/api/imports", f.tokenA)
	var imps []map[string]any
	_ = json.Unmarshal(bImp, &imps)
	if len(imps) != 1 || imps[0]["last"] != "last msg" || imps[0]["participants"] != `["A","B"]` {
		t.Fatalf("unexpected imports: %+v", imps)
	}
	if resp, _ := doReq(t, srv, "GET", "/api/imports/missing/messages", f.tokenA); resp.StatusCode != 404 {
		t.Fatalf("expected 404 for missing import, got %d", resp.StatusCode)
	}
	_, bMsg := doReq(t, srv, "GET", "/api/imports/imp1/messages?limit=2", f.tokenA)
	var msgResp map[string]any
	_ = json.Unmarshal(bMsg, &msgResp)
	if int(msgResp["total"].(float64)) != 3 || msgResp["has_more"] != true || len(msgResp["messages"].([]any)) != 2 {
		t.Fatalf("unexpected import messages: %+v", msgResp)
	}

	// 6. /api/webpush
	_, bWp := doReq(t, srv, "GET", "/api/webpush", f.tokenA)
	var wp map[string]any
	_ = json.Unmarshal(bWp, &wp)
	if int(wp["devices"].(float64)) != 1 || wp["public_key"].(string) == "" {
		t.Fatalf("unexpected webpush: %+v", wp)
	}

	// 7. /api/channels (must omit config) & /api/deliveries
	_, bCh := doReq(t, srv, "GET", "/api/channels", f.tokenA)
	var chs []map[string]any
	_ = json.Unmarshal(bCh, &chs)
	if len(chs) != 1 {
		t.Fatalf("expected 1 channel, got %+v", chs)
	}
	if _, hasCfg := chs[0]["config"]; hasCfg {
		t.Fatalf("channel leaked secret config!")
	}
	if len(chs[0]["events"].([]any)) != 2 {
		t.Fatalf("expected parsed events array, got %+v", chs[0]["events"])
	}

	_, bDel := doReq(t, srv, "GET", "/api/deliveries", f.tokenA)
	var dels []map[string]any
	_ = json.Unmarshal(bDel, &dels)
	if len(dels) != 1 || dels[0]["id"] != "d1" || dels[0]["title"] != "New Msg" || dels[0]["name"] != "Work" {
		t.Fatalf("unexpected deliveries: %+v", dels)
	}
}

func itoa64(v int64) string {
	b, _ := json.Marshal(v)
	return string(b)
}
