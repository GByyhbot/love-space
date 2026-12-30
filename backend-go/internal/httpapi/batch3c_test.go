package httpapi

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math"
	"testing"

	_ "modernc.org/sqlite"
)

func generateValidWebPushKeys(t *testing.T) (p256dh, auth string) {
	t.Helper()
	priv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	p256dh = base64.RawURLEncoding.EncodeToString(priv.PublicKey().Bytes())
	authBytes := bytes.Repeat([]byte{0x12}, 16)
	auth = base64.RawURLEncoding.EncodeToString(authBytes)
	return p256dh, auth
}

func TestBatch3CWriteEndpoints(t *testing.T) {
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
	mustExec(`CREATE TABLE IF NOT EXISTS webpush_subscriptions(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, endpoint_hash TEXT NOT NULL UNIQUE, payload TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_events(id TEXT PRIMARY KEY, user TEXT NOT NULL, type TEXT NOT NULL, ts REAL NOT NULL, summary TEXT, pushed INTEGER NOT NULL DEFAULT 0, created REAL, source TEXT, scene TEXT, note TEXT, place_name TEXT, client_id TEXT, ack_by TEXT, ack_emoji TEXT, ack_at REAL, payload TEXT)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_location_points(id TEXT PRIMARY KEY, user TEXT NOT NULL, ts REAL NOT NULL, lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL, backfill INTEGER NOT NULL DEFAULT 0, place_name TEXT NOT NULL DEFAULT '', src TEXT NOT NULL DEFAULT 'native', trigger TEXT NOT NULL DEFAULT '', created REAL NOT NULL)`)
	mustExec(`CREATE TABLE IF NOT EXISTS peer_location_latest(user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL, battery INTEGER, charging INTEGER, net TEXT, wifi TEXT, place_name TEXT NOT NULL DEFAULT '', updated REAL NOT NULL, state_updated REAL)`)

	// uB has street-level location policy
	mustExec(`INSERT INTO app_state VALUES ('peer_settings:uB', ?)`,
		`{"location":true,"track":true,"events":true,"usage":true,"policy":{"location_level":"street","usage_level":"full","app_level":"stream","network_level":"ssid"}}`)

	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// 1. PUT /api/pose-ai/config (save + unchanged + 413)
	rCfg1, bCfg1 := doWriteReq(t, srv, "PUT", "/api/pose-ai/config", f.tokenA, `{"config":{"provider":"gemini","model":"v1"}}`, true, "")
	var cfg1 map[string]any
	_ = json.Unmarshal(bCfg1, &cfg1)
	if rCfg1.StatusCode != 200 || cfg1["ok"] != true {
		t.Fatalf("pose-ai config put failed: %d %s", rCfg1.StatusCode, bCfg1)
	}
	_, bCfg2 := doWriteReq(t, srv, "PUT", "/api/pose-ai/config", f.tokenA, `{"config":{"provider":"gemini","model":"v1"}}`, true, "")
	var cfg2 map[string]any
	_ = json.Unmarshal(bCfg2, &cfg2)
	if cfg2["unchanged"] != true || cfg2["saved"] != cfg1["saved"] {
		t.Fatalf("expected unchanged=true on identical config: %s", bCfg2)
	}
	_, bCfgGet := doReq(t, srv, "GET", "/api/pose-ai/config", f.tokenA)
	var cfgGet map[string]any
	_ = json.Unmarshal(bCfgGet, &cfgGet)
	if cfgGet["config"].(map[string]any)["provider"] != "gemini" {
		t.Fatalf("pose-ai config round-trip failed: %s", bCfgGet)
	}

	// 2. PUT /api/webpush/subscription (validation + save + re-claim by user B)
	p256dh, auth := generateValidWebPushKeys(t)
	if r, _ := doWriteReq(t, srv, "PUT", "/api/webpush/subscription", f.tokenA, fmt.Sprintf(`{"endpoint":"https://evil.example/push","keys":{"p256dh":%q,"auth":%q}}`, p256dh, auth), true, ""); r.StatusCode != 422 {
		t.Fatalf("untrusted push endpoint expected 422, got %d", r.StatusCode)
	}
	subBody := fmt.Sprintf(`{"endpoint":"https://fcm.googleapis.com/fcm/send/test1","keys":{"p256dh":%q,"auth":%q}}`, p256dh, auth)
	rSubA, bSubA := doWriteReq(t, srv, "PUT", "/api/webpush/subscription", f.tokenA, subBody, true, "")
	var subA map[string]any
	_ = json.Unmarshal(bSubA, &subA)
	if rSubA.StatusCode != 200 || int(subA["devices"].(float64)) != 1 {
		t.Fatalf("sub A failed: %d %s", rSubA.StatusCode, bSubA)
	}
	// Re-claim by uB removes uA's subscription
	rSubB, bSubB := doWriteReq(t, srv, "PUT", "/api/webpush/subscription", f.tokenB, subBody, true, "")
	var subB map[string]any
	_ = json.Unmarshal(bSubB, &subB)
	if rSubB.StatusCode != 200 || int(subB["devices"].(float64)) != 1 {
		t.Fatalf("sub B re-claim failed: %d %s", rSubB.StatusCode, bSubB)
	}

	// 3. POST /api/peer/location (exact + street grid rounding + ms ts + idempotent + peer_home arrival!)
	pt1TS := (f.nowSec - 100) * 1000 // ms input
	locBody := fmt.Sprintf(`{"points":[{"id":"p1","ts":%f,"lat":31.2001,"lng":121.4001,"acc":10,"speed":0,"provider":"amap","place_name":"家","trigger":"manual"},{"id":"p1","ts":%f,"lat":31.2001,"lng":121.4001,"acc":10}],"latest":{"ts":%f,"lat":31.2001,"lng":121.4001,"acc":10,"battery":90,"charging":1,"net":"wifi","wifi":"Home"}}`,
		pt1TS, pt1TS, f.nowSec-100)
	rLoc, bLoc := doWriteReq(t, srv, "POST", "/api/peer/location", f.tokenA, locBody, true, "")
	var locResp map[string]any
	_ = json.Unmarshal(bLoc, &locResp)
	if rLoc.StatusCode != 200 || int(locResp["accepted"].(float64)) != 1 {
		t.Fatalf("location exact failed: %d %s", rLoc.StatusCode, bLoc)
	}

	// Street level rounds coordinates to 0.005 grid
	streetBody := fmt.Sprintf(`{"points":[{"id":"pb1","ts":%f,"lat":31.2031,"lng":121.4071,"acc":10}]}`, f.nowSec-10)
	if r, _ := doWriteReq(t, srv, "POST", "/api/peer/location", f.tokenB, streetBody, true, ""); r.StatusCode != 200 {
		t.Fatalf("location street failed: %d", r.StatusCode)
	}

	// 4. PUT /api/peer/home + PUT /api/peer/places + Cache-Control header
	rHomeOn, _ := doWriteReq(t, srv, "PUT", "/api/peer/home", f.tokenA, `{"enabled":true}`, true, "")
	if rHomeOn.StatusCode != 200 {
		t.Fatalf("peer/home enable failed: %d", rHomeOn.StatusCode)
	}
	rPl, bPl := doWriteReq(t, srv, "PUT", "/api/peer/places", f.tokenA, `{"kind":"work","point":{"lat":31.23,"lng":121.47}}`, true, "")
	if rPl.StatusCode != 200 || rPl.Header.Get("Cache-Control") != "private, no-store" {
		t.Fatalf("peer/places failed: %d %q %s", rPl.StatusCode, rPl.Header.Get("Cache-Control"), bPl)
	}

	// 5. POST /api/peer/events (dedup + push notice)
	evBody := fmt.Sprintf(`{"events":[{"id":"ev1","type":"arrive_place","ts":%f,"summary":"到达公司"},{"id":"ev1","type":"arrive_place","ts":%f,"summary":"dup"},{"id":"ev2","type":"custom","ts":%f,"summary":"quiet"}]}`,
		f.nowSec-5, f.nowSec-5, f.nowSec-4)
	rEv, bEv := doWriteReq(t, srv, "POST", "/api/peer/events", f.tokenA, evBody, true, "")
	var evResp map[string]any
	_ = json.Unmarshal(bEv, &evResp)
	if rEv.StatusCode != 200 || int(evResp["accepted"].(float64)) != 2 {
		t.Fatalf("peer/events failed: %d %s", rEv.StatusCode, bEv)
	}

	// 6. Geofence observation: rewind peer_home.last to simulate 100s elapsed, then depart (>=30s) & return home (>=30s) -> arrive_place notice!
	tdb, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tdb.Exec("UPDATE app_state SET value=? WHERE key='peer_home:uA'", fmt.Sprintf(`{"lat":31.2001,"lng":121.4001,"last":%f,"away":false}`, f.nowSec-100)); err != nil {
		_ = tdb.Close()
		t.Fatal(err)
	}
	_ = tdb.Close()
	awayBody := fmt.Sprintf(`{"points":[{"id":"pa1","ts":%f,"lat":31.2100,"lng":121.4001,"acc":10,"speed":1},{"id":"pa2","ts":%f,"lat":31.2100,"lng":121.4001,"acc":10,"speed":1},{"id":"pr1","ts":%f,"lat":31.2001,"lng":121.4001,"acc":10,"speed":0},{"id":"pr2","ts":%f,"lat":31.2001,"lng":121.4001,"acc":10,"speed":0}]}`,
		f.nowSec-90, f.nowSec-50, f.nowSec-40, f.nowSec-5)
	if r, b := doWriteReq(t, srv, "POST", "/api/peer/location", f.tokenA, awayBody, true, ""); r.StatusCode != 200 {
		t.Fatalf("geofence location failed: %d %s", r.StatusCode, b)
	}

	// Verify DB state
	vdb, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer vdb.Close()

	var p1TS float64
	var p1Src string
	_ = vdb.QueryRow("SELECT ts, src FROM peer_location_points WHERE id='p1'").Scan(&p1TS, &p1Src)
	if p1TS > 1e11 || p1Src != "amap" {
		t.Fatalf("p1 normalization failed: ts=%f src=%s", p1TS, p1Src)
	}
	var pbLat, pbLng float64
	_ = vdb.QueryRow("SELECT lat, lng FROM peer_location_points WHERE id='pb1'").Scan(&pbLat, &pbLng)
	if math.Abs(pbLat-31.205) > 1e-9 || math.Abs(pbLng-121.405) > 1e-9 {
		t.Fatalf("street grid rounding failed: lat=%f lng=%f", pbLat, pbLng)
	}
	var arriveNotices int
	_ = vdb.QueryRow("SELECT count(*) FROM notices WHERE user_id='uB' AND title='TA 已到家（自动提醒）'").Scan(&arriveNotices)
	if arriveNotices != 1 {
		t.Fatalf("expected 1 geofence arrive notice for uB, got %d", arriveNotices)
	}
	var wpA, wpB int
	_ = vdb.QueryRow("SELECT count(*) FROM webpush_subscriptions WHERE user_id='uA'").Scan(&wpA)
	_ = vdb.QueryRow("SELECT count(*) FROM webpush_subscriptions WHERE user_id='uB'").Scan(&wpB)
	if wpA != 0 || wpB != 1 {
		t.Fatalf("expected webpush re-claim uA=0 uB=1, got %d/%d", wpA, wpB)
	}
}
