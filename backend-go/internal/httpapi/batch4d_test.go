package httpapi

import (
	"archive/zip"
	"bytes"
	"database/sql"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func readZipEntries(t *testing.T, raw []byte) map[string][]byte {
	t.Helper()
	zr, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		t.Fatalf("open zip failed: %v", err)
	}
	out := make(map[string][]byte, len(zr.File))
	for _, f := range zr.File {
		rc, err := f.Open()
		if err != nil {
			t.Fatalf("open zip entry %q failed: %v", f.Name, err)
		}
		b, err := io.ReadAll(rc)
		_ = rc.Close()
		if err != nil {
			t.Fatalf("read zip entry %q failed: %v", f.Name, err)
		}
		out[f.Name] = b
	}
	return out
}

func TestBatch4DExportsAndIsolation(t *testing.T) {
	f := setupFixture(t, true, false)

	// Place a real image file under media/inbox/2026-02/
	imgBytes := []byte("fake-jpeg-data-batch4d")
	imgDir := filepath.Join(f.dir, "media", "inbox", "2026-02")
	if err := os.MkdirAll(imgDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(imgDir, "img4d.jpg"), imgBytes, 0o644); err != nil {
		t.Fatal(err)
	}

	// Fixed timestamp: 2026-02-17 18:30:00 UTC+8 = 2026-02-17 10:30:00 UTC = 1771324200
	const ts = 1771324200.0

	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	mustExec := func(q string, args ...any) {
		t.Helper()
		if _, err := db.Exec(q, args...); err != nil {
			t.Fatalf("exec %q failed: %v", q, err)
		}
	}
	mustExec(`CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL)`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', '{"name":"测试空间","timezone":"Asia/Shanghai"}')`)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone) VALUES ('img4d','uA','sea & sky.jpg','image/jpeg',?,'.jpg',?,1,'inbox')`, len(imgBytes), ts)
	mustExec(`INSERT INTO records VALUES ('alb_pers_4d','album','uA','{"title":"A私密相册","lock_mode":"personal"}',?,?,NULL,?,NULL)`, ts-10, ts-10, ts-10)
	mustExec(`INSERT INTO records VALUES ('post_pers_4d','post','uA','{"title":"私密相册照","content":"SECRET_ALBUM_TEXT","album":"alb_pers_4d"}',?,?,NULL,?,NULL)`, ts-9, ts-9, ts-9)
	mustExec(`INSERT INTO records VALUES ('post_pub_4d','post','uA','{"title":"第一次看海","content":"和 TA 一起看 [[纪念日A]] It''s great","date":"2026-02-17","media":["img4d"]}',?,?,NULL,?,NULL)`, ts, ts, ts)
	mustExec(`INSERT INTO records VALUES ('ann_a_4d','anniversary','uA','{"title":"纪念日A","date":"2026-02-17","annual":true}',?,?,NULL,?,NULL)`, ts+1, ts+1, ts+1)
	mustExec(`INSERT INTO records VALUES ('diary_a_4d','diary','uA','{"title":"A的日记","content":"DIARY_SECRET_ONLY_A","date":"2026-02-17"}',?,?,NULL,?,NULL)`, ts+2, ts+2, ts+2)
	mustExec(`INSERT INTO records VALUES ('draft_a_4d','draft','uA','{"title":"A的草稿","content":"DRAFT_SECRET_ONLY_A","date":"2026-02-17"}',?,?,NULL,?,NULL)`, ts+3, ts+3, ts+3)
	mustExec(`INSERT INTO records VALUES ('surp_a_4d','surprise','uA','{"title":"A的惊喜","content":"SURPRISE_SECRET_ONLY_A","date":"2026-02-17"}',?,?,NULL,?,NULL)`, ts+4, ts+4, ts+4)
	mustExec(`INSERT INTO records VALUES ('pw_a_4d','personal_wish','uA','{"title":"带锁心愿","sealed":{"salt":"s","iv":"i","ct":"CIPHER_MUST_NOT_LEAK"}}',?,?,NULL,?,NULL)`, ts+5, ts+5, ts+5)
	mustExec(`INSERT INTO records VALUES ('chat_1_4d','chat','uA','{"content":"晚安呀"}',?,?,NULL,?,NULL)`, ts+6, ts+6, ts+6)
	mustExec(`INSERT INTO records VALUES ('chat_2_4d','chat','uB','{"content":"晚安！","media":["img4d"]}',?,?,NULL,?,NULL)`, ts+7, ts+7, ts+7)
	mustExec(`INSERT INTO records VALUES ('q_1_4d','question','uA','{"title":"今天开心吗"}',?,?,NULL,?,NULL)`, ts+8, ts+8, ts+8)
	mustExec(`INSERT INTO answers VALUES ('q_1_4d','uA','超开心')`)
	mustExec(`INSERT INTO records VALUES ('hab_1_4d','habit','uA','{"title":"喝水"}',?,?,NULL,?,NULL)`, ts+10, ts+10, ts+10)
	mustExec(`INSERT INTO checks VALUES ('hab_1_4d','uA','2026-02-17')`)
	mustExec(`INSERT INTO records VALUES ('led_1_4d','ledger','uA','{"title":"晚饭","amount":88.5,"category":"餐饮","date":"2026-02-17"}',?,?,NULL,?,NULL)`, ts+11, ts+11, ts+11)
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	pdb, err := sql.Open("sqlite", filepath.Join(f.dir, "period.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer pdb.Close()
	if _, err := pdb.Exec(`INSERT INTO period VALUES ('per_shared','period','uA','{"start":"2026-02-17","length":5,"shared":true,"symptoms":["腹痛"]}',?,?,NULL,NULL)`, ts+12, ts+12); err != nil {
		t.Fatal(err)
	}
	if _, err := pdb.Exec(`INSERT INTO period VALUES ('per_priv','period','uA','{"start":"2026-02-18","length":4,"shared":false}',?,?,NULL,NULL)`, ts+13, ts+13); err != nil {
		t.Fatal(err)
	}
	if err := pdb.Close(); err != nil {
		t.Fatal(err)
	}

	srv, _ := startTestServer(t, f.dir, false)

	// 1. Unauthenticated -> 401
	for _, p := range []string{"/api/export", "/api/export/markdown"} {
		resp, _ := doReq(t, srv, "GET", p, "")
		if resp.StatusCode != 401 {
			t.Fatalf("expected 401 for %s, got %d", p, resp.StatusCode)
		}
	}

	// 2. GET /api/export as User A
	respA, bodyA := doReq(t, srv, "GET", "/api/export", f.tokenA)
	if respA.StatusCode != 200 {
		t.Fatalf("export A failed: %d %s", respA.StatusCode, bodyA)
	}
	if !strings.Contains(respA.Header.Get("Content-Type"), "application/zip") {
		t.Fatalf("unexpected content-type: %s", respA.Header.Get("Content-Type"))
	}
	if !strings.Contains(respA.Header.Get("Content-Disposition"), "filename*=UTF-8''") {
		t.Fatalf("missing RFC 5987 Content-Disposition: %s", respA.Header.Get("Content-Disposition"))
	}
	entriesA := readZipEntries(t, bodyA)
	if string(entriesA["media/img4d.jpg"]) != string(imgBytes) {
		t.Fatalf("media bytes mismatch in export A")
	}
	htmlA := string(entriesA["回忆.html"])
	if !strings.Contains(htmlA, "It&#x27;s great") {
		t.Fatalf("expected Python-style HTML escape in 回忆.html: %s", htmlA)
	}
	if !strings.Contains(htmlA, "经期 2026-02-17") || !strings.Contains(htmlA, "经期 2026-02-18") {
		t.Fatalf("expected both shared and private period for author A")
	}
	if !strings.Contains(htmlA, `sea &amp; sky.jpg`) {
		t.Fatalf("expected escaped media filename in 回忆.html")
	}

	// 3. GET /api/export as User B (isolation check)
	respB, bodyB := doReq(t, srv, "GET", "/api/export", f.tokenB)
	if respB.StatusCode != 200 {
		t.Fatalf("export B failed: %d %s", respB.StatusCode, bodyB)
	}
	entriesB := readZipEntries(t, bodyB)
	recJSONB := string(entriesB["records.json"])
	htmlB := string(entriesB["回忆.html"])
	for _, secret := range []string{"DIARY_SECRET_ONLY_A", "DRAFT_SECRET_ONLY_A", "SURPRISE_SECRET_ONLY_A", "SECRET_ALBUM_TEXT"} {
		if strings.Contains(recJSONB, secret) || strings.Contains(htmlB, secret) {
			t.Fatalf("leak in export B for %q", secret)
		}
	}
	if !strings.Contains(recJSONB, "per_shared") || !strings.Contains(recJSONB, "per_priv") || !strings.Contains(recJSONB, "post_pub_4d") {
		t.Fatalf("expected period.db rows and public post in export B")
	}
	var parsedB struct {
		Version int              `json:"version"`
		Records []map[string]any `json:"records"`
	}
	if err := json.Unmarshal(entriesB["records.json"], &parsedB); err != nil {
		t.Fatal(err)
	}
	if parsedB.Version != 1 {
		t.Fatalf("expected version 1, got %d", parsedB.Version)
	}

	// 4. GET /api/export/markdown as User A
	rmA, bmA := doReq(t, srv, "GET", "/api/export/markdown", f.tokenA)
	if rmA.StatusCode != 200 {
		t.Fatalf("markdown export A failed: %d %s", rmA.StatusCode, bmA)
	}
	mdA := readZipEntries(t, bmA)
	root := "恋爱空间-第二大脑/"
	for _, required := range []string{
		root + "README.md",
		root + "索引/按月份.md",
		root + "索引/按类型.md",
		root + "2026/02/2026-02-17-聊天记录.md",
		root + "media/2026-02-17-img4d.jpg",
	} {
		if _, ok := mdA[required]; !ok {
			t.Fatalf("missing markdown entry %q", required)
		}
	}
	if string(mdA[root+"media/2026-02-17-img4d.jpg"]) != string(imgBytes) {
		t.Fatalf("media bytes mismatch in markdown export")
	}
	readme := string(mdA[root+"README.md"])
	if !strings.Contains(readme, "# 测试空间 · 恋爱第二大脑") {
		t.Fatalf("unexpected README header:\n%s", readme)
	}
	var postMD, wishMD, qMD, habMD, ledMD, perMD string
	for name, content := range mdA {
		s := string(content)
		switch {
		case strings.Contains(name, "第一次看海.md"):
			postMD = s
		case strings.Contains(name, "带锁心愿.md"):
			wishMD = s
		case strings.Contains(name, "今天开心吗.md"):
			qMD = s
		case strings.Contains(name, "喝水.md"):
			habMD = s
		case strings.Contains(name, "晚饭.md"):
			ledMD = s
		case strings.Contains(name, "经期 2026-02-17.md"):
			perMD = s
		}
	}
	if !strings.Contains(postMD, "[纪念日A](2026-02-17-1830-纪念日-纪念日A.md)") {
		t.Fatalf("expected wikilink resolved in postMD:\n%s", postMD)
	}
	if !strings.Contains(postMD, "![2026-02-17-img4d.jpg](../../media/2026-02-17-img4d.jpg)") {
		t.Fatalf("expected relative image link in postMD:\n%s", postMD)
	}
	if !strings.Contains(wishMD, "内容受独立密码保护") || strings.Contains(wishMD, "CIPHER_MUST_NOT_LEAK") {
		t.Fatalf("personal_wish leak or missing notice:\n%s", wishMD)
	}
	if !strings.Contains(qMD, "另一方的回答还没揭晓") || !strings.Contains(qMD, "超开心") {
		t.Fatalf("question markdown mismatch:\n%s", qMD)
	}
	if !strings.Contains(habMD, "打卡：1 次") || !strings.Contains(habMD, "2026-02-17") {
		t.Fatalf("habit markdown mismatch:\n%s", habMD)
	}
	if !strings.Contains(ledMD, "金额：¥88.50") {
		t.Fatalf("ledger markdown mismatch:\n%s", ledMD)
	}
	if !strings.Contains(perMD, "症状：腹痛") || !strings.Contains(perMD, "共享给 TA：是") {
		t.Fatalf("period markdown mismatch:\n%s", perMD)
	}

	// 5. GET /api/export/markdown as User B (isolation check)
	rmB, bmB := doReq(t, srv, "GET", "/api/export/markdown", f.tokenB)
	if rmB.StatusCode != 200 {
		t.Fatalf("markdown export B failed: %d %s", rmB.StatusCode, bmB)
	}
	mdB := readZipEntries(t, bmB)
	for name, content := range mdB {
		s := string(content)
		for _, secret := range []string{"DIARY_SECRET_ONLY_A", "DRAFT_SECRET_ONLY_A", "SURPRISE_SECRET_ONLY_A", "SECRET_ALBUM_TEXT"} {
			if strings.Contains(name, secret) || strings.Contains(s, secret) {
				t.Fatalf("leak in markdown B entry %q for %q", name, secret)
			}
		}
	}

	// 6. Temp zips cleaned up
	tmpEntries, err := os.ReadDir(filepath.Join(f.dir, "tmp"))
	if err != nil {
		t.Fatal(err)
	}
	for _, de := range tmpEntries {
		if strings.HasSuffix(de.Name(), ".zip") {
			t.Fatalf("leftover temp zip file: %s", de.Name())
		}
	}

	// 7. Rate limit: already made 4 calls on bucket "export" (2 zip + 2 md), 6 more succeed, 11th -> 429
	for i := 0; i < 6; i++ {
		r, _ := doReq(t, srv, "GET", "/api/export", f.tokenA)
		if r.StatusCode != 200 {
			t.Fatalf("call %d expected 200, got %d", i+5, r.StatusCode)
		}
	}
	r11, _ := doReq(t, srv, "GET", "/api/export/markdown", f.tokenA)
	if r11.StatusCode != 429 {
		t.Fatalf("11th export call expected 429, got %d", r11.StatusCode)
	}
}
