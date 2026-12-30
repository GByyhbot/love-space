package httpapi

import (
	"database/sql"
	"encoding/json"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func TestBatch2CPeerReadEndpointsAndTrimming(t *testing.T) {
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
	mustExec(`CREATE TABLE peer_policy_audit(id TEXT PRIMARY KEY, user TEXT NOT NULL, ts REAL NOT NULL, action TEXT NOT NULL, detail TEXT NOT NULL)`)
	mustExec(`CREATE TABLE peer_events(id TEXT PRIMARY KEY, user TEXT NOT NULL, type TEXT NOT NULL, ts REAL NOT NULL, summary TEXT, pushed INTEGER NOT NULL DEFAULT 0, created REAL, source TEXT, scene TEXT, note TEXT, place_name TEXT, client_id TEXT, ack_by TEXT, ack_emoji TEXT, ack_at REAL, payload TEXT)`)

	loc := time.FixedZone("CST", 8*3600)
	nowLocal := time.Unix(int64(f.nowSec), 0).In(loc)
	todayStr := nowLocal.Format("2006-01-02")
	dayStart := float64(time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, loc).Unix())

	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', '{"name":"P","timezone":"Asia/Shanghai"}')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_home:uA', '{"lat":31.2,"lng":121.4,"last":100,"away":false}')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_collector_expected:uA', '{"expected":true,"sample_interval_min":60,"sampling_mode":"continuous","updated_at":1700000000}')`)
	mustExec(`INSERT INTO app_state VALUES ('peer_settings:uA', ?)`,
		`{"location":true,"track":true,"events":true,"usage":true,"policy":{"global_off":false,"paused_until":null,"location_level":"exact","usage_level":"full","app_level":"stream","network_level":"type_only","battery":false,"battery_alert":true,"sensitive_pkgs":["com.secret"],"fold_short":true}}`)
	mustExec(`INSERT INTO app_state VALUES ('peer_settings:uB', ?)`,
		`{"location":false,"track":false,"events":true,"usage":false,"policy":{"global_off":true,"location_level":"off","usage_level":"off","app_level":"off","network_level":"off","battery":true}}`)

	mustExec(`INSERT INTO peer_policy_audit VALUES ('pa1','uA',?,'network_level','把网络与 Wi-Fi调为仅网络类型')`, f.nowSec-20)
	mustExec(`INSERT INTO peer_policy_audit VALUES ('pa2','uB',?,'global_off','完全关闭了报备')`, f.nowSec-10)

	// Events for uA (seen by uB with uA's policy: type_only strips SSID, battery=false drops state.battery, usage.* hidden)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,payload) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"e_net", "uA", "state.net", dayStart+100, "连上 Wi-Fi（HomeWifi）", 0, dayStart+100, "auto", "", "", "", "c1", `{"net":"wifi","ssid":"HomeWifi"}`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,payload) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"e_bat", "uA", "state.battery", dayStart+110, "", 0, dayStart+110, "auto", "", "", "", "c2", `{"level":42,"charging":true}`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,payload) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"e_use", "uA", "usage.session", dayStart+120, "微信 5 分钟", 0, dayStart+120, "auto", "", "", "", "c3", `{"app":"微信","dur":300}`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,ack_by,ack_emoji,ack_at,payload) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"e_man", "uA", "manual_report", dayStart+130, "平安到家啦", 1, dayStart+130, "manual", "arrive_home", "刚到", "家", "c4", "uB", "❤️", dayStart+135, `{}`)
	mustExec(`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,payload) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"e_b1", "uB", "manual_report", dayStart+140, "出门", 1, dayStart+140, "manual", "depart", "", "", "cb1", `{}`)

	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Unauthenticated 401
	for _, p := range []string{
		"/api/peer/settings", "/api/peer/home", "/api/peer/collector-state",
		"/api/peer/policy-audit", "/api/peer/events", "/api/peer/report-presets",
	} {
		if resp, _ := doReq(t, srv, "GET", p, ""); resp.StatusCode != 401 {
			t.Fatalf("%s expected 401, got %d", p, resp.StatusCode)
		}
	}

	// 2. settings & home & collector-state & presets
	_, bSetA := doReq(t, srv, "GET", "/api/peer/settings", f.tokenA)
	var setA map[string]any
	_ = json.Unmarshal(bSetA, &setA)
	if setA["policy"].(map[string]any)["network_level"] != "type_only" {
		t.Fatalf("unexpected settings A: %+v", setA)
	}

	_, bHomeA := doReq(t, srv, "GET", "/api/peer/home", f.tokenA)
	_, bHomeB := doReq(t, srv, "GET", "/api/peer/home", f.tokenB)
	var homeA, homeB map[string]bool
	_ = json.Unmarshal(bHomeA, &homeA)
	_ = json.Unmarshal(bHomeB, &homeB)
	if !homeA["enabled"] || homeB["enabled"] {
		t.Fatalf("unexpected home A=%+v B=%+v", homeA, homeB)
	}

	_, bColA := doReq(t, srv, "GET", "/api/peer/collector-state", f.tokenA)
	_, bColB := doReq(t, srv, "GET", "/api/peer/collector-state", f.tokenB)
	var colA, colB map[string]any
	_ = json.Unmarshal(bColA, &colA)
	_ = json.Unmarshal(bColB, &colB)
	if colA["expected"] != true || int(colA["sample_interval_min"].(float64)) != 60 || colA["sampling_mode"] != "continuous" {
		t.Fatalf("unexpected colA: %+v", colA)
	}
	if colB["expected"] != nil || colB["updated_at"] != nil {
		t.Fatalf("unexpected colB: %+v", colB)
	}

	_, bPre := doReq(t, srv, "GET", "/api/peer/report-presets", f.tokenA)
	var pre map[string]any
	_ = json.Unmarshal(bPre, &pre)
	if len(pre["presets"].([]any)) != 6 {
		t.Fatalf("expected 6 default presets, got %+v", pre)
	}

	// 3. policy-audit
	_, bAud := doReq(t, srv, "GET", "/api/peer/policy-audit?limit=10", f.tokenA)
	var aud map[string]any
	_ = json.Unmarshal(bAud, &aud)
	items := aud["items"].([]any)
	if len(items) != 2 || aud["peer_id"] != "uB" {
		t.Fatalf("unexpected policy-audit: %+v", aud)
	}
	if items[0].(map[string]any)["mine"] != false || items[1].(map[string]any)["mine"] != true {
		t.Fatalf("unexpected mine flags: %+v", items)
	}

	// 4. events trimming & halted state
	if resp, _ := doReq(t, srv, "GET", "/api/peer/events?date=bad", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("expected 422 for bad date, got %d", resp.StatusCode)
	}
	// A sees B halted (global_off=true)
	_, bEvA := doReq(t, srv, "GET", "/api/peer/events?date="+todayStr, f.tokenA)
	var evA map[string]any
	_ = json.Unmarshal(bEvA, &evA)
	peerA := evA["peer"].(map[string]any)
	if peerA["closed_off"] != true || peerA["halted"].(map[string]any)["reason"] != "off" || len(peerA["events"].([]any)) != 0 {
		t.Fatalf("A should see B halted: %+v", peerA)
	}
	// B sees A trimmed: SSID stripped + summary updated, battery dropped, usage hidden, manual ack preserved
	_, bEvB := doReq(t, srv, "GET", "/api/peer/events?date="+todayStr, f.tokenB)
	var evB map[string]any
	_ = json.Unmarshal(bEvB, &evB)
	peerEventsB := evB["peer"].(map[string]any)["events"].([]any)
	if len(peerEventsB) != 2 {
		t.Fatalf("expected 2 trimmed events for B (manual_report + net), got %+v", peerEventsB)
	}
	netEv := peerEventsB[1].(map[string]any)
	if netEv["summary"] != "连上 Wi-Fi" || netEv["payload"].(map[string]any)["ssid"] != "" {
		t.Fatalf("SSID was not stripped in trimmed state.net: %+v", netEv)
	}
	manEv := peerEventsB[0].(map[string]any)
	if manEv["ack"] == nil || manEv["ack"].(map[string]any)["emoji"] != "❤️" {
		t.Fatalf("expected ack on manual_report, got %+v", manEv)
	}
}
