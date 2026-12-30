package httpapi

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"testing"

	_ "modernc.org/sqlite"
)

func TestBatch2AEndpointsAndIsolation(t *testing.T) {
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
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', ?)`,
		`{"name":"TestSpace","since":"2026-01-01","timezone":"Asia/Shanghai","cover":"m_cover","chat_bg_media":"m_bg"}`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('album_lock_shared_hash', '"pbkdf2_sha256$200000$aa$bb"')`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('album_lock_personal_hash_uA', '"pbkdf2_sha256$200000$cc$dd"')`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('pose_ai_media', '["m_pose"]')`)

	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"r_mood_1", "mood", "uA", `{"emoji":"😊","text":"happy"}`, f.nowSec-200, f.nowSec-200, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"r_wish_done", "wish", "uA", `{"text":"done","done":true}`, f.nowSec-190, f.nowSec-190, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"r_wish_open", "wish", "uB", `{"text":"open","done":false}`, f.nowSec-180, f.nowSec-180, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"r_post_pub", "post", "uA", `{"content":"shared","media":["m_post_img","m_post_img"]}`, f.nowSec-170, f.nowSec-170, nil, nil, nil)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"r_post_pers_a", "post", "uA", `{"content":"pers","album":"album_a","media":["m_pers_img"]}`, f.nowSec-160, f.nowSec-160, nil, nil, nil)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('albums', ?)`,
		`[{"id":"album_a","name":"Secret","lock":"personal","owner":"uA"}]`)

	secretBody := encPrivJSON(t, f.rawKey, "r_diary_a", "diary", `{"text":"only A","media":["m_secret_img"]}`)
	mustExec(`INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?)`,
		"r_diary_a", "diary", "uA", secretBody, f.nowSec-150, f.nowSec-150, nil, nil, nil)

	mustExec(`INSERT INTO likes VALUES ('r_post_pub','uB')`)
	mustExec(`INSERT INTO comments VALUES ('c_pub','r_post_pub','uB','nice',?)`, f.nowSec-140)
	mustExec(`INSERT INTO likes VALUES ('r_post_pers_a','uA')`)

	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_av", "uA", "avatar.jpg", "image/jpeg", 10, ".jpg", "ready", nil, nil, f.nowSec-50, 1, "space", nil, nil, nil, nil, nil, nil, 1)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_cover", "uA", "cover.jpg", "image/jpeg", 10, ".jpg", "ready", nil, nil, f.nowSec-40, 1, "space", nil, nil, nil, nil, nil, nil, 1)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_pose", "uA", "pose.jpg", "image/jpeg", 10, ".jpg", "ready", nil, nil, f.nowSec-30, 1, "space", nil, nil, nil, nil, nil, nil, 1)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_post_img", "uA", "post.jpg", "image/jpeg", 10, ".jpg", "ready", nil, nil, f.nowSec-25, 1, "album", nil, nil, nil, nil, nil, nil, 1)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_secret_img", "uA", "secret.jpg", "image/jpeg", 10, ".jpg", "ready", nil, nil, f.nowSec-20, 1, "diary", nil, nil, nil, nil, nil, nil, 1)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_vid_a_priv", "uA", "priv.mp4", "video/mp4", 100, ".mp4", "ready", nil, nil, f.nowSec-15, 0, "inbox", nil, nil, nil, nil, nil, nil, 1)
	mustExec(`INSERT OR REPLACE INTO media VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
		"m_vid_b_own", "uB", "bob.mp4", "video/mp4", 100, ".mp4", "pending", nil, nil, f.nowSec-10, 0, "inbox", nil, nil, nil, nil, nil, nil, 1)
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	packDir := filepath.Join(f.dir, "bubbles", "pink")
	if err := os.MkdirAll(packDir, 0o755); err != nil {
		t.Fatal(err)
	}
	pngBytes := []byte("\x89PNG\r\n\x1a\nfake-png")
	if err := os.WriteFile(filepath.Join(packDir, "a.png"), pngBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(packDir, "a-r.png"), pngBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(packDir, "b.png"), pngBytes, 0o644); err != nil {
		t.Fatal(err)
	}

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Unauthenticated 401 on all 6 routes
	for _, path := range []string{
		"/api/dashboard",
		"/api/album-lock/status",
		"/api/media/images",
		"/api/media/videos",
		"/api/bubbles",
		"/api/bubbles/pink/a.png",
	} {
		resp, _ := doReq(t, srv, "GET", path, "")
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s unauth expected 401, got %d", path, resp.StatusCode)
		}
	}

	// 2. GET /api/dashboard for A vs B (isolation + counts)
	respDashA, bodyDashA := doReq(t, srv, "GET", "/api/dashboard", f.tokenA)
	respDashB, bodyDashB := doReq(t, srv, "GET", "/api/dashboard", f.tokenB)
	if respDashA.StatusCode != 200 || respDashB.StatusCode != 200 {
		t.Fatalf("dashboard codes A=%d B=%d", respDashA.StatusCode, respDashB.StatusCode)
	}
	var dashA, dashB map[string]any
	_ = json.Unmarshal(bodyDashA, &dashA)
	_ = json.Unmarshal(bodyDashB, &dashB)
	if int(dashA["total"].(float64)) <= int(dashB["total"].(float64)) {
		t.Fatalf("expected user A to see more records (diary + personal album) than B: A=%v B=%v", dashA["total"], dashB["total"])
	}
	if dashA["days_together"] == nil || int(dashA["days_together"].(float64)) < 1 {
		t.Fatalf("expected valid days_together, got %v", dashA["days_together"])
	}
	if int(dashA["wishes_total"].(float64)) != 2 || int(dashA["wishes_done"].(float64)) != 1 {
		t.Fatalf("unexpected wish counts: total=%v done=%v", dashA["wishes_total"], dashA["wishes_done"])
	}

	// 3. GET /api/album-lock/status (no hash leak, per-user personal status)
	_, bodyLockA := doReq(t, srv, "GET", "/api/album-lock/status", f.tokenA)
	_, bodyLockB := doReq(t, srv, "GET", "/api/album-lock/status", f.tokenB)
	if bytes.Contains(bodyLockA, []byte("pbkdf2")) {
		t.Fatalf("album-lock/status leaked hash: %s", string(bodyLockA))
	}
	var lockA, lockB map[string]bool
	_ = json.Unmarshal(bodyLockA, &lockA)
	_ = json.Unmarshal(bodyLockB, &lockB)
	if !lockA["shared_configured"] || !lockA["personal_configured"] {
		t.Fatalf("unexpected lockA: %+v", lockA)
	}
	if !lockB["shared_configured"] || lockB["personal_configured"] {
		t.Fatalf("unexpected lockB: %+v", lockB)
	}

	// 4. GET /api/media/images (visibility + 422 limit)
	if resp, _ := doReq(t, srv, "GET", "/api/media/images?limit=abc", f.tokenA); resp.StatusCode != 422 {
		t.Fatalf("expected 422 for bad limit, got %d", resp.StatusCode)
	}
	respImgB, bodyImgB := doReq(t, srv, "GET", "/api/media/images?limit=50", f.tokenB)
	if respImgB.StatusCode != 200 {
		t.Fatalf("media/images B expected 200, got %d", respImgB.StatusCode)
	}
	var imgsB []map[string]any
	_ = json.Unmarshal(bodyImgB, &imgsB)
	seenB := map[string]bool{}
	for _, it := range imgsB {
		seenB[it["id"].(string)] = true
	}
	for _, want := range []string{"m_av", "m_cover", "m_pose", "m_post_img"} {
		if !seenB[want] {
			t.Fatalf("expected B to see %s, got %+v", want, seenB)
		}
	}
	if seenB["m_secret_img"] {
		t.Fatalf("B MUST NOT see A's private diary image m_secret_img")
	}

	// 5. GET /api/media/videos (B sees own video + shared m_vid from setupFixture, NOT A's unattached m_vid_a_priv)
	respVidB, bodyVidB := doReq(t, srv, "GET", "/api/media/videos?limit=10", f.tokenB)
	if respVidB.StatusCode != 200 {
		t.Fatalf("media/videos B expected 200, got %d", respVidB.StatusCode)
	}
	var vidsB []map[string]any
	_ = json.Unmarshal(bodyVidB, &vidsB)
	vidSeenB := map[string]bool{}
	for _, it := range vidsB {
		vidSeenB[it["id"].(string)] = true
	}
	if !vidSeenB["m_vid_b_own"] || !vidSeenB["m_vid"] || vidSeenB["m_vid_a_priv"] {
		t.Fatalf("unexpected videos visible to B: %+v", vidSeenB)
	}

	// 6. GET /api/bubbles & GET /api/bubbles/{pack}/{name}
	respBub, bodyBub := doReq(t, srv, "GET", "/api/bubbles", f.tokenA)
	if respBub.StatusCode != 200 {
		t.Fatalf("bubbles expected 200, got %d", respBub.StatusCode)
	}
	var bub struct {
		Groups []struct {
			ID    string   `json:"id"`
			Count int      `json:"count"`
			Items []string `json:"items"`
		} `json:"groups"`
	}
	_ = json.Unmarshal(bodyBub, &bub)
	if len(bub.Groups) != 1 || bub.Groups[0].ID != "pink" || bub.Groups[0].Count != 2 {
		t.Fatalf("expected pink pack with 2 non-mirror items, got %+v", bub.Groups)
	}
	respImgBub, bodyImgBub := doReq(t, srv, "GET", "/api/bubbles/pink/a-r.png", f.tokenB)
	if respImgBub.StatusCode != 200 || !bytes.Equal(bodyImgBub, pngBytes) {
		t.Fatalf("expected mirror bubble a-r.png 200, got %d", respImgBub.StatusCode)
	}
	if ct := respImgBub.Header.Get("Content-Type"); ct != "image/png" {
		t.Fatalf("expected image/png, got %q", ct)
	}
	if cc := respImgBub.Header.Get("Cache-Control"); cc != "private, max-age=31536000, immutable" {
		t.Fatalf("unexpected Cache-Control: %q", cc)
	}
	if respBad, _ := doReq(t, srv, "GET", "/api/bubbles/pink/missing.png", f.tokenA); respBad.StatusCode != 404 {
		t.Fatalf("expected 404 for missing bubble, got %d", respBad.StatusCode)
	}
	if respTrav, _ := doReq(t, srv, "GET", "/api/bubbles/bad..pack/a.png", f.tokenA); respTrav.StatusCode != 404 {
		t.Fatalf("expected 404 for invalid pack name, got %d", respTrav.StatusCode)
	}
}
