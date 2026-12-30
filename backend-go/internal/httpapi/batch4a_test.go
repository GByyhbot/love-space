package httpapi

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func makeTinyPNG(t *testing.T) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, 2, 2))
	img.Set(0, 0, color.RGBA{255, 0, 0, 255})
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func doMultipart(t *testing.T, url, token string, fields map[string]string, fileField, filename, contentType string, data []byte) (int, string) {
	t.Helper()
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	for k, v := range fields {
		if err := mw.WriteField(k, v); err != nil {
			t.Fatal(err)
		}
	}
	h := make(textproto.MIMEHeader)
	h.Set("Content-Disposition", fmt.Sprintf(`form-data; name="%s"; filename="%s"`, fileField, filename))
	h.Set("Content-Type", contentType)
	fw, err := mw.CreatePart(h)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fw.Write(data); err != nil {
		t.Fatal(err)
	}
	if err := mw.Close(); err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest("POST", url, &buf)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())
	req.Header.Set("X-Love-Space", "1")
	req.AddCookie(&http.Cookie{Name: "love_session", Value: token})
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(body)
}

func TestBatch4AMediaUploadAndChunking(t *testing.T) {
	f := setupFixture(t, false, false)
	db, err := sql.Open("sqlite", f.dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = db.Exec(`CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY, count INTEGER NOT NULL, start REAL NOT NULL)`)
	_ = db.Close()

	srv, _ := startTestServer(t, f.dir, false)
	pngBytes := makeTinyPNG(t)

	// 1. Direct upload: PNG + client GPS -> 200, mediastore GPS stored
	code, body := doMultipart(t, srv.URL+"/api/media", f.tokenA, map[string]string{"gps_lat": "31.2304", "gps_lng": "121.4737"}, "file", "test.png", "image/png", pngBytes)
	if code != 200 || !strings.Contains(body, `"status":"pending"`) {
		t.Fatalf("upload png failed: %d %s", code, body)
	}
	var up map[string]any
	_ = json.Unmarshal([]byte(body), &up)
	mid1 := up["id"].(string)

	db, _ = sql.Open("sqlite", f.dbPath)
	var lat, lng sql.NullFloat64
	var src sql.NullString
	var zone string
	_ = db.QueryRow("SELECT gps_lat, gps_lng, gps_source, zone FROM media WHERE id=?", mid1).Scan(&lat, &lng, &src, &zone)
	_ = db.Close()
	if !lat.Valid || !lng.Valid || src.String != "mediastore" || zone != "" {
		t.Fatalf("expected mediastore gps & empty zone, got lat=%v lng=%v src=%v zone=%q", lat, lng, src, zone)
	}

	// 2. Reject unsupported MIME, empty file, corrupted JPEG, spoofed MP4
	if c, b := doMultipart(t, srv.URL+"/api/media", f.tokenA, nil, "file", "a.txt", "text/plain", []byte("hi")); c != 422 {
		t.Fatalf("unsupported mime want 422 got %d %s", c, b)
	}
	if c, b := doMultipart(t, srv.URL+"/api/media", f.tokenA, nil, "file", "a.png", "image/png", nil); c != 422 {
		t.Fatalf("empty file want 422 got %d %s", c, b)
	}
	if c, b := doMultipart(t, srv.URL+"/api/media", f.tokenA, nil, "file", "bad.jpg", "image/jpeg", []byte("not-a-jpeg")); c != 422 {
		t.Fatalf("corrupted jpeg want 422 got %d %s", c, b)
	}
	if c, b := doMultipart(t, srv.URL+"/api/media", f.tokenA, nil, "file", "fake.mp4", "video/mp4", []byte("not-an-mp4-data")); c != 422 {
		t.Fatalf("spoofed mp4 want 422 got %d %s", c, b)
	}

	// 3. Valid MP4 magic bytes -> 200
	mp4Bytes := append([]byte{0, 0, 0, 0x18}, []byte("ftypmp42\x00\x00\x00\x00mp42isom")...)
	if c, b := doMultipart(t, srv.URL+"/api/media", f.tokenA, nil, "file", "clip.mp4", "video/mp4", mp4Bytes); c != 200 {
		t.Fatalf("valid mp4 want 200 got %d %s", c, b)
	}

	// 4. Chunked resumable upload (2 chunks) + status + idempotent receipt
	sum := sha256.Sum256(pngBytes)
	digest := hex.EncodeToString(sum[:])
	total := len(pngBytes)
	half := total / 2

	stReq := func() (int, string) {
		raw, _ := json.Marshal(map[string]any{"digest": digest, "total": total, "mime": "image/png", "filename": "chunked.png"})
		r, b := doWriteReq(t, srv, "POST", "/api/media/chunk/status", f.tokenA, string(raw), true, "")
		return r.StatusCode, string(b)
	}
	if c, b := stReq(); c != 200 || !strings.Contains(b, `"offset":0`) {
		t.Fatalf("initial chunk status mismatch: %d %s", c, b)
	}
	// First chunk
	if c, b := doMultipart(t, srv.URL+"/api/media/chunk", f.tokenA, map[string]string{
		"digest": digest, "total": fmt.Sprint(total), "offset": "0",
	}, "file", "chunked.png", "image/png", pngBytes[:half]); c != 200 || !strings.Contains(b, fmt.Sprintf(`"offset":%d`, half)) {
		t.Fatalf("chunk 1 failed: %d %s", c, b)
	}
	// Mismatched offset returns current offset without mutating
	if c, b := doMultipart(t, srv.URL+"/api/media/chunk", f.tokenA, map[string]string{
		"digest": digest, "total": fmt.Sprint(total), "offset": "0",
	}, "file", "chunked.png", "image/png", pngBytes[:half]); c != 200 || !strings.Contains(b, fmt.Sprintf(`"offset":%d`, half)) {
		t.Fatalf("mismatch offset check failed: %d %s", c, b)
	}
	// Final chunk
	c2, b2 := doMultipart(t, srv.URL+"/api/media/chunk", f.tokenA, map[string]string{
		"digest": digest, "total": fmt.Sprint(total), "offset": fmt.Sprint(half),
	}, "file", "chunked.png", "image/png", pngBytes[half:])
	if c2 != 200 || !strings.Contains(b2, `"status":"pending"`) {
		t.Fatalf("chunk 2 failed: %d %s", c2, b2)
	}
	var chResp map[string]any
	_ = json.Unmarshal([]byte(b2), &chResp)
	chunkMID := chResp["id"].(string)

	// Status after completion returns offset=total and same id
	if c, b := stReq(); c != 200 || !strings.Contains(b, chunkMID) {
		t.Fatalf("completed chunk status mismatch: %d %s", c, b)
	}

	// Verify file exists on disk in inbox
	matches, _ := filepath.Glob(filepath.Join(f.dir, "media", "inbox", "*", chunkMID+".png"))
	if len(matches) != 1 {
		t.Fatalf("expected 1 uploaded png in inbox, got %v", matches)
	}
	if gotBytes, _ := os.ReadFile(matches[0]); !bytes.Equal(gotBytes, pngBytes) {
		t.Fatalf("assembled chunk bytes differ from original")
	}

	// Bad digest returns 422
	badDigest := strings.Repeat("0", 64)
	if c, b := doMultipart(t, srv.URL+"/api/media/chunk", f.tokenA, map[string]string{
		"digest": badDigest, "total": fmt.Sprint(total), "offset": "0",
	}, "file", "bad.png", "image/png", pngBytes); c != 422 {
		t.Fatalf("bad digest want 422 got %d %s", c, b)
	}
}
