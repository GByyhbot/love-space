package httpapi

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func encryptPoseAIToken(t *testing.T, rawKey []byte, plaintext []byte) string {
	t.Helper()
	key32, err := hkdf.Key(sha256.New, rawKey, nil, "love-space:pose-ai-config:v1", 32)
	if err != nil {
		t.Fatal(err)
	}
	padLen := aes.BlockSize - (len(plaintext) % aes.BlockSize)
	padded := append(append([]byte{}, plaintext...), bytes.Repeat([]byte{byte(padLen)}, padLen)...)
	block, err := aes.NewCipher(key32[16:32])
	if err != nil {
		t.Fatal(err)
	}
	iv := bytes.Repeat([]byte{0x33}, aes.BlockSize)
	ct := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(ct, padded)
	var buf bytes.Buffer
	buf.WriteByte(0x80)
	var ts [8]byte
	binary.BigEndian.PutUint64(ts[:], 1700000000)
	buf.Write(ts[:])
	buf.Write(iv)
	buf.Write(ct)
	h := hmac.New(sha256.New, key32[:16])
	h.Write(buf.Bytes())
	buf.Write(h.Sum(nil))
	return base64.URLEncoding.EncodeToString(buf.Bytes())
}

func TestBatch2EHealthMediaAndPoseAI(t *testing.T) {
	f := setupFixture(t, false, false)

	// Read raw secret key bytes for Fernet encryption
	rawB64, err := os.ReadFile(filepath.Join(f.dir, "secret.key"))
	if err != nil {
		t.Fatal(err)
	}
	rawKey, err := base64.URLEncoding.DecodeString(string(bytes.TrimSpace(rawB64)))
	if err != nil {
		t.Fatal(err)
	}

	// Prepare media files on disk under UTC month folder
	created := float64(time.Date(2026, 12, 15, 0, 0, 0, 0, time.UTC).Unix())
	month := "2026-12"
	albumImgDir := filepath.Join(f.dir, "media", "album", "image", month)
	albumVidDir := filepath.Join(f.dir, "media", "album", "video", month)
	spaceDir := filepath.Join(f.dir, "media", "space", month)
	chatImgDir := filepath.Join(f.dir, "media", "chat", "image", month)
	if err := os.MkdirAll(albumImgDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(albumVidDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(spaceDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(chatImgDir, 0o755); err != nil {
		t.Fatal(err)
	}
	origBytes := []byte("0123456789ABCDEF")
	prevBytes := []byte("PREVIEW-JPG")
	posterBytes := []byte("POSTER-JPG")
	_ = os.WriteFile(filepath.Join(albumImgDir, "m_shared.jpg"), origBytes, 0o644)
	_ = os.WriteFile(filepath.Join(albumImgDir, "m_shared.preview.jpg"), prevBytes, 0o644)
	_ = os.WriteFile(filepath.Join(albumImgDir, "m_priv.jpg"), []byte("PRIVATE"), 0o644)
	_ = os.WriteFile(filepath.Join(albumImgDir, "m_locked.jpg"), []byte("LOCKED"), 0o644)
	_ = os.WriteFile(filepath.Join(spaceDir, "m_cover.jpg"), []byte("COVER"), 0o644)
	_ = os.WriteFile(filepath.Join(spaceDir, "m_pose.jpg"), []byte("POSE"), 0o644)
	_ = os.WriteFile(filepath.Join(chatImgDir, "m_imp.jpg"), []byte("IMP"), 0o644)
	_ = os.WriteFile(filepath.Join(spaceDir, "m_av.jpg"), []byte("AVATAR"), 0o644)
	_ = os.WriteFile(filepath.Join(albumVidDir, "m_v2e.preview.jpg"), posterBytes, 0o644)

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

	mustExec(`CREATE TABLE IF NOT EXISTS import_messages(id INTEGER PRIMARY KEY AUTOINCREMENT, import_id TEXT NOT NULL, sender TEXT NOT NULL, content TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text', sent_at REAL, day TEXT NOT NULL DEFAULT '', mine INTEGER NOT NULL DEFAULT 0, media_id TEXT NOT NULL DEFAULT '')`)
	mustExec(`INSERT INTO import_messages(import_id,sender,content,media_id) VALUES ('i1','A','img','m_imp')`)

	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_shared','uA','合影.jpg','image/jpeg',16,'.jpg',?,'ready','m_shared.preview.jpg',1,'album')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_priv','uA','secret.jpg','image/jpeg',7,'.jpg',?,'ready',NULL,0,'album')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_locked','uA','locked.jpg','image/jpeg',6,'.jpg',?,'ready',NULL,1,'album')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_cover','uA','cover.jpg','image/jpeg',5,'.jpg',?,'ready',NULL,1,'space')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_pose','uA','pose.jpg','image/jpeg',4,'.jpg',?,'ready',NULL,1,'space')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_imp','uA','imp.jpg','image/jpeg',3,'.jpg',?,'ready',NULL,1,'chat')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_av','uA','av.jpg','image/jpeg',6,'.jpg',?,'ready',NULL,1,'space')`, created)
	mustExec(`INSERT INTO media(id,owner,name,mime,size,ext,created,status,preview,attached,zone) VALUES ('m_v2e','uA','clip.mp4','video/mp4',10,'.mp4',?,'ready',NULL,0,'album')`, created)
	mustExec(`UPDATE users SET avatar='m_av' WHERE id='uA'`)

	// Shared post references m_shared; personal locked album + post references m_locked
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_pub','post','uA','{"content":"hi","media":["m_shared"]}',?,?)`, created, created)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('alb_p','album','uA','{"name":"MyLock","lock_mode":"personal"}',?,?)`, created, created)
	mustExec(`INSERT INTO records(id,kind,author,body,created,updated) VALUES ('r_lock','post','uA','{"content":"hidden","album":"alb_p","media":["m_locked"]}',?,?)`, created, created)

	mustExec(`INSERT OR REPLACE INTO settings VALUES ('space', '{"name":"P","cover":"m_cover"}')`)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('pose_ai_media', '["m_pose"]')`)

	cfgTok := encryptPoseAIToken(t, rawKey, []byte(`{"config":{"provider":"gemini","temp":0.5},"saved":1700000001000}`))
	hisTok := encryptPoseAIToken(t, rawKey, []byte(`{"items":[{"id":"h1","createdAt":100,"prompt":"cat","imageUrl":"/media/m_pose"},{"id":"h2","createdAt":200,"imageUrl":"data:image/png;base64,AAA"},{"noId":true}],"saved":1700000002000}`))
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('pose_ai_config', ?)`, cfgTok)
	mustExec(`INSERT OR REPLACE INTO settings VALUES ('pose_ai_history', ?)`, hisTok)

	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	dbClosed = true

	srv, _ := startTestServer(t, f.dir, false)

	// 1. /health (public)
	rHealth, bHealth := doReq(t, srv, "GET", "/health", "")
	if rHealth.StatusCode != 200 || string(bHealth) != `{"status":"ok"}` {
		t.Fatalf("health unexpected: %d %s", rHealth.StatusCode, bHealth)
	}

	// 2. Auth guards
	for _, p := range []string{"/media/m_shared", "/api/pose-ai/config", "/api/pose-ai/history"} {
		if resp, _ := doReq(t, srv, "GET", p, ""); resp.StatusCode != 401 {
			t.Fatalf("%s expected 401, got %d", p, resp.StatusCode)
		}
	}

	// 3. /media/{mid} headers, body, preview, poster, download, 304, 206
	rShared, bShared := doReq(t, srv, "GET", "/media/m_shared", f.tokenB)
	if rShared.StatusCode != 200 || !bytes.Equal(bShared, origBytes) {
		t.Fatalf("shared media mismatch: %d %q", rShared.StatusCode, bShared)
	}
	if rShared.Header.Get("Cache-Control") != "private, max-age=0, must-revalidate" {
		t.Fatalf("bad Cache-Control: %q", rShared.Header.Get("Cache-Control"))
	}
	etag := rShared.Header.Get("ETag")
	if etag == "" {
		t.Fatal("missing ETag")
	}

	// 304 Not Modified
	req304, _ := http.NewRequest("GET", srv.URL+"/media/m_shared", nil)
	req304.AddCookie(&http.Cookie{Name: "love_session", Value: f.tokenB})
	req304.Header.Set("If-None-Match", etag)
	resp304, err := http.DefaultClient.Do(req304)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp304.Body.Close()
	if resp304.StatusCode != 304 {
		t.Fatalf("expected 304, got %d", resp304.StatusCode)
	}

	// 206 Partial Content
	req206, _ := http.NewRequest("GET", srv.URL+"/media/m_shared", nil)
	req206.AddCookie(&http.Cookie{Name: "love_session", Value: f.tokenB})
	req206.Header.Set("Range", "bytes=0-3")
	resp206, err := http.DefaultClient.Do(req206)
	if err != nil {
		t.Fatal(err)
	}
	b206, _ := io.ReadAll(resp206.Body)
	_ = resp206.Body.Close()
	if resp206.StatusCode != 206 || string(b206) != "0123" {
		t.Fatalf("expected 206 '0123', got %d %q", resp206.StatusCode, b206)
	}

	// Preview, poster, download
	rPrev, bPrev := doReq(t, srv, "GET", "/media/m_shared?preview=true", f.tokenB)
	if rPrev.StatusCode != 200 || !bytes.Equal(bPrev, prevBytes) || rPrev.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("preview failed: %d %q %q", rPrev.StatusCode, bPrev, rPrev.Header.Get("Content-Type"))
	}
	rPost, bPost := doReq(t, srv, "GET", "/media/m_v2e?poster=true", f.tokenA)
	if rPost.StatusCode != 200 || !bytes.Equal(bPost, posterBytes) || rPost.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("poster failed: %d %q %q", rPost.StatusCode, bPost, rPost.Header.Get("Content-Type"))
	}
	rDl, _ := doReq(t, srv, "GET", "/media/m_shared?download=true", f.tokenB)
	if rDl.StatusCode != 200 || rDl.Header.Get("Content-Disposition") == "inline" {
		t.Fatalf("download Content-Disposition wrong: %q", rDl.Header.Get("Content-Disposition"))
	}

	// Visibility rules for partner B
	for _, mid := range []string{"m_cover", "m_pose", "m_imp", "m_av"} {
		if r, _ := doReq(t, srv, "GET", "/media/"+mid, f.tokenB); r.StatusCode != 200 {
			t.Fatalf("partner B should see %s, got %d", mid, r.StatusCode)
		}
	}
	for _, mid := range []string{"m_priv", "m_locked", "m_missing"} {
		if r, _ := doReq(t, srv, "GET", "/media/"+mid, f.tokenB); r.StatusCode != 404 {
			t.Fatalf("partner B should get 404 on %s, got %d", mid, r.StatusCode)
		}
	}
	if r, _ := doReq(t, srv, "GET", "/media/m_locked", f.tokenA); r.StatusCode != 200 {
		t.Fatalf("owner A should see m_locked, got %d", r.StatusCode)
	}

	// 4. /api/pose-ai/config & /api/pose-ai/history
	_, bCfg := doReq(t, srv, "GET", "/api/pose-ai/config", f.tokenA)
	var cfgResp map[string]any
	_ = json.Unmarshal(bCfg, &cfgResp)
	if cfgResp["config"].(map[string]any)["provider"] != "gemini" || int64(cfgResp["saved"].(float64)) != 1700000001000 {
		t.Fatalf("unexpected pose-ai config: %+v", cfgResp)
	}

	_, bHis := doReq(t, srv, "GET", "/api/pose-ai/history", f.tokenA)
	var hisResp map[string]any
	_ = json.Unmarshal(bHis, &hisResp)
	items := hisResp["items"].([]any)
	if len(items) != 2 {
		t.Fatalf("expected 2 cleaned history items, got %+v", hisResp)
	}
	if items[0].(map[string]any)["imageUrl"] != "/media/m_pose" {
		t.Fatalf("expected imageUrl on h1, got %+v", items[0])
	}
	if _, hasData := items[1].(map[string]any)["imageUrl"]; hasData {
		t.Fatalf("data: imageUrl should be stripped on h2: %+v", items[1])
	}
}
