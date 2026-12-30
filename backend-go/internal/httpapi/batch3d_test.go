package httpapi

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func TestBatch3DPeerWriteEndpoints(t *testing.T) {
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
	mustExec(`CREATE TABLE IF NOT EXISTS peer_policy_audit(id TEXT PRIMARY KEY, user TEXT NOT NULL, ts REAL NOT NULL, action TEXT NOT NULL, detail TEXT NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_events(id TEXT PRIMARY KEY, user TEXT NOT NULL, type TEXT NOT NULL, ts REAL NOT NULL, summary TEXT, pushed INTEGER NOT NULL DEFAULT 0, created REAL, source TEXT, scene TEXT, note TEXT, place_name TEXT, client_id TEXT, ack_by TEXT, ack_emoji TEXT, ack_at REAL, payload TEXT)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_location_latest(user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL, battery INTEGER, charging INTEGER, net TEXT, wifi TEXT, place_name TEXT NOT NULL DEFAULT '', updated REAL NOT NULL, state_updated REAL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_usage_daily(user TEXT NOT NULL, day TEXT NOT NULL, screen_sec INTEGER NOT NULL DEFAULT 0, unlocks INTEGER NOT NULL DEFAULT 0, top_apps TEXT NOT NULL DEFAULT '[]', updated REAL NOT NULL, PRIMARY KEY(user, day))`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_usage_snapshots(user TEXT NOT NULL, day TEXT NOT NULL, snapshot_end REAL NOT NULL, screen_sec INTEGER NOT NULL DEFAULT 0, unlocks INTEGER NOT NULL DEFAULT 0, hourly_json TEXT NOT NULL DEFAULT '[]', top_apps_json TEXT NOT NULL DEFAULT '[]', sessions_json TEXT NOT NULL DEFAULT '[]', screen_windows_json TEXT NOT NULL DEFAULT '[]', folded_count INTEGER NOT NULL DEFAULT 0, updated REAL NOT NULL, PRIMARY KEY(user, day))`)

	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', '{"name":"P","timezone":"Asia/Shanghai"}')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_home:uA', '{"lat":31.2,"lng":121.4,"last":100,"away":false}')`)
	mustExec(`INSERT INTO peer_location_latest VALUES ('uA',31.2,121.4,10,0,80,0,'cell','', '家', ?, ?)`, f.nowSec, f.nowSec)

	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// 1. PUT /api/peer/settings: policy change -> audit + policy.change event + auto-disable arrival
	rSet, bSet := doWriteReq(t, srv, "PUT", "/api/peer/settings", f.tokenA, `{"policy":{"location_level":"off","network_level":"type_only","battery_alert":true}}`, true, "")
	var setResp map[string]any
	_ = json.Unmarshal(bSet, &setResp)
	if rSet.StatusCode != 200 || len(setResp["changes"].([]any)) != 2 {
		t.Fatalf("settings put failed: %d %s", rSet.StatusCode, bSet)
	}

	// Re-enable exact location for subsequent tests
	if r, b := doWriteReq(t, srv, "PUT", "/api/peer/settings", f.tokenA, `{"policy":{"location_level":"exact","network_level":"ssid"}}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("re-enable settings failed: %d %s", r.StatusCode, b)
	}

	// 2. POST /api/peer/report manual + idempotency + poke limit (6/hr)
	rMan1, bMan1 := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"scene":"meal","summary":"干饭啦","note":"火锅","client_id":"m1"}`, true, "")
	var man1 map[string]any
	_ = json.Unmarshal(bMan1, &man1)
	if rMan1.StatusCode != 200 || man1["created"] != true {
		t.Fatalf("manual report failed: %d %s", rMan1.StatusCode, bMan1)
	}
	_, bMan2 := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"scene":"meal","summary":"dup","client_id":"m1"}`, true, "")
	var man2 map[string]any
	_ = json.Unmarshal(bMan2, &man2)
	if man2["created"] != false || man2["peer_revision"] != nil {
		t.Fatalf("manual dedup failed: %s", bMan2)
	}
	for i := 0; i < 6; i++ {
		if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, fmt.Sprintf(`{"scene":"poke","summary":"戳你一下","client_id":"pk_%d"}`, i), true, ""); r.StatusCode != 200 {
			t.Fatalf("poke %d failed: %d %s", i, r.StatusCode, b)
		}
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"scene":"poke","summary":"over"}`, true, ""); r.StatusCode != 422 {
		t.Fatalf("7th poke expected 422, got %d", r.StatusCode)
	}

	// 3. Telemetry: battery low hysteresis, net, screen, unlock, usage.session
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"kind":"state.battery","client_id":"b1","payload":{"level":18,"charging":false,"tier":"eco"}}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("battery low 1 failed: %d %s", r.StatusCode, b)
	}
	// Second reading still <20 while disarmed -> should NOT send second notice
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"kind":"state.battery","client_id":"b2","payload":{"level":15,"charging":false}}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("battery low 2 failed: %d %s", r.StatusCode, b)
	}
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"kind":"state.net","client_id":"n1","payload":{"net":"wifi","ssid":"HomeNet"}}`, true, ""); r.StatusCode != 200 {
		t.Fatalf("net failed: %d %s", r.StatusCode, b)
	}
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, fmt.Sprintf(`{"kind":"state.screen","client_id":"s1","ts":%f,"payload":{"session_sec":120,"on":false}}`, f.nowSec), true, ""); r.StatusCode != 200 {
		t.Fatalf("screen failed: %d %s", r.StatusCode, b)
	}
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, fmt.Sprintf(`{"kind":"state.unlock","client_id":"u1","ts":%f,"payload":{"count":3,"window_sec":60}}`, f.nowSec), true, ""); r.StatusCode != 200 {
		t.Fatalf("unlock failed: %d %s", r.StatusCode, b)
	}
	if r, _ := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, `{"kind":"usage.session","client_id":"bad_mask","payload":{"pkg":"com.real","app":"Real","masked":true,"start":1,"end":10}}`, true, ""); r.StatusCode != 422 {
		t.Fatalf("masked pkg spoofing expected 422, got %d", r.StatusCode)
	}
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/report", f.tokenA, fmt.Sprintf(`{"kind":"usage.session","client_id":"us1","ts":%f,"payload":{"pkg":"com.tencent.mm","app":"微信","start":%f,"end":%f}}`, f.nowSec, f.nowSec-90, f.nowSec), true, ""); r.StatusCode != 200 {
		t.Fatalf("usage.session failed: %d %s", r.StatusCode, b)
	}

	// 4. POST /api/peer/usage-snapshot: upsert + older snapshot noop + screen_only stripping
	loc := time.FixedZone("CST", 8*3600)
	nowLocal := time.Unix(int64(f.nowSec), 0).In(loc)
	today := nowLocal.Format("2006-01-02")
	dayStart := float64(time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, loc).Unix())

	snapBody := fmt.Sprintf(`{"day":%q,"snapshot_end":%f,"screen_sec":300,"unlocks":5,"folded_count":1,"screen_windows":[[%f,%f]],"apps":[{"pkg":"com.tencent.mm","app":"微信","sec":200}],"sessions":[{"pkg":"com.tencent.mm","app":"微信","start":%f,"end":%f}]}`,
		today, dayStart+600, dayStart+100, dayStart+400, dayStart+100, dayStart+300)
	rSn1, bSn1 := doWriteReq(t, srv, "POST", "/api/peer/usage-snapshot", f.tokenA, snapBody, true, "")
	var sn1 map[string]any
	_ = json.Unmarshal(bSn1, &sn1)
	if rSn1.StatusCode != 200 || sn1["updated"] != true {
		t.Fatalf("snapshot 1 failed: %d %s", rSn1.StatusCode, bSn1)
	}
	// Older snapshot_end -> updated: false
	oldSnap := fmt.Sprintf(`{"day":%q,"snapshot_end":%f,"screen_sec":100,"unlocks":1}`, today, dayStart+300)
	_, bSn2 := doWriteReq(t, srv, "POST", "/api/peer/usage-snapshot", f.tokenA, oldSnap, true, "")
	var sn2 map[string]any
	_ = json.Unmarshal(bSn2, &sn2)
	if sn2["updated"] != false || sn2["peer_revision"] != nil {
		t.Fatalf("older snapshot should be ignored: %s", bSn2)
	}

	// Verify DB state
	vdb, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer vdb.Close()

	var auditCnt, homeCnt, battNotices, screenSec, unlocks int
	var wifi string
	_ = vdb.QueryRow("SELECT count(*) FROM peer_policy_audit WHERE user='uA'").Scan(&auditCnt)
	_ = vdb.QueryRow("SELECT count(*) FROM app_state WHERE key='peer_home:uA'").Scan(&homeCnt)
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE user_id='uB' AND event='peer_battery_low'").Scan(&battNotices)
	_ = vdb.QueryRow("SELECT wifi FROM peer_location_latest WHERE user='uA'").Scan(&wifi)
	_ = vdb.QueryRow("SELECT screen_sec, unlocks FROM peer_usage_daily WHERE user='uA' AND day=?", today).Scan(&screenSec, &unlocks)
	if auditCnt != 4 || homeCnt != 0 || battNotices != 1 || wifi != "HomeNet" || screenSec != 300 || unlocks != 5 {
		t.Fatalf("unexpected DB state: audit=%d home=%d battNotices=%d wifi=%q screen=%d unlocks=%d",
			auditCnt, homeCnt, battNotices, wifi, screenSec, unlocks)
	}
}
