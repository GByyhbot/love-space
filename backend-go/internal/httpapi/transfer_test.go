package httpapi

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/textproto"
	"os"
	"testing"
	"time"
)

func prepareUploadLimits(t *testing.T, path string) {
	t.Helper()
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TABLE IF NOT EXISTS auth_attempts(key TEXT PRIMARY KEY,count INTEGER NOT NULL,start REAL NOT NULL)"); err != nil {
		t.Fatal(err)
	}
}

func TestResumableMediaOwnershipAndRange(t *testing.T) {
	f := setupFixture(t, false, false)
	prepareUploadLimits(t, f.dbPath)
	base, _ := startTestServer(t, f.dir, false)
	srv := httptest.NewUnstartedServer(base.Config.Handler)
	srv.Config.WriteTimeout = 30 * time.Second
	srv.Config.ReadTimeout = 30 * time.Second
	srv.Start()
	defer srv.Close()
	const part = 2 << 20
	const total = 32 * part
	chunk := make([]byte, part)
	fill := func(i int) {
		copy(chunk, []byte{0, 0, 0, 24})
		copy(chunk[4:], "ftypmp42")
		chunk[part-1] = byte(i)
	}
	digest := sha256.New()
	for i := 0; i < total/part; i++ {
		fill(i)
		digest.Write(chunk)
	}
	sum := fmt.Sprintf("%x", digest.Sum(nil))
	body := fmt.Sprintf(`{"digest":"%s","total":%d,"mime":"video/mp4","filename":"test.mp4"}`, sum, total)
	checkOffset := func(tok string, want int) {
		t.Helper()
		r, b := doWriteReq(t, srv, "POST", "/api/media/chunk/status", tok, body, true, "")
		var result struct {
			Offset *int
			ID     string
		}
		if r.StatusCode != 200 || json.Unmarshal(b, &result) != nil || result.Offset == nil || *result.Offset != want || (want == 0 && result.ID != "") {
			t.Fatalf("offset %d: %d %s", want, r.StatusCode, b)
		}
	}
	send := func(tok string, i int) string {
		t.Helper()
		fill(i)
		code, b := doMultipart(t, srv.URL+"/api/media/chunk", tok, map[string]string{"digest": sum, "total": fmt.Sprint(total), "offset": fmt.Sprint(part * i)}, "file", "test.mp4", "video/mp4", chunk)
		if code != 200 {
			t.Fatalf("chunk %d: %d %s", i, code, b)
		}
		return b
	}
	send(f.tokenA, 0)
	checkOffset(f.tokenA, part)
	checkOffset(f.tokenB, 0)
	send(f.tokenB, 1)
	checkOffset(f.tokenB, 0)
	checkOffset(f.tokenA, part)
	var reply string
	for i := 1; i < total/part; i++ {
		reply = send(f.tokenA, i)
	}
	var receipt struct{ ID string }
	if json.Unmarshal([]byte(reply), &receipt) != nil || receipt.ID == "" {
		t.Fatal(reply)
	}
	checkOffset(f.tokenB, 0)
	path := "/media/" + receipt.ID
	get := func(token, span string, code int, length int64) {
		t.Helper()
		req, err := http.NewRequest("GET", srv.URL+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.AddCookie(&http.Cookie{Name: "love_session", Value: token})
		if span != "" {
			req.Header.Set("Range", span)
		}
		res, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		if res.StatusCode != code {
			t.Fatalf("%s got %d want %d", span, res.StatusCode, code)
		}
		if code == 404 || code == 416 {
			return
		}
		h := sha256.New()
		buf := make([]byte, 128<<10)
		n := int64(0)
		start := time.Now()
		for {
			count, err := res.Body.Read(buf)
			n += int64(count)
			h.Write(buf[:count])
			if err == io.EOF {
				break
			}
			if err != nil {
				t.Fatal(err)
			}
			if code == 200 && os.Getenv("LOVE_TEST_SLOW_MEDIA") == "1" {
				time.Sleep(time.Until(start.Add(time.Duration(n) * 36 * time.Second / total)))
			}
		}
		if n != length {
			t.Fatalf("got %d want %d", n, length)
		}
		if code == 200 && os.Getenv("LOVE_TEST_SLOW_MEDIA") == "1" && time.Since(start) < 30*time.Second {
			t.Fatal("download did not cross the default timeout")
		}
		if code == 200 && fmt.Sprintf("%x", h.Sum(nil)) != sum {
			t.Fatal("assembled media digest differs")
		}
		if code == 206 {
			fill(31)
			if res.Header.Get("Content-Range") != "bytes 65011712-67108863/67108864" || fmt.Sprintf("%x", h.Sum(nil)) != fmt.Sprintf("%x", sha256.Sum256(chunk)) {
				t.Fatal("range content differs")
			}
		}
		t.Logf("status=%d bytes=%d elapsed=%v", code, n, time.Since(start))
	}
	get(f.tokenB, "bytes=-2097152", 404, 0)
	get(f.tokenA, "bytes=-2097152", 206, part)
	get(f.tokenA, "bytes=67108864-", 416, 0)
	get(f.tokenA, "", 200, total)
}

// pace the request body across the server's default socket timeout.
type pacedBody struct {
	r        io.Reader
	start    time.Time
	size     int64
	duration time.Duration
	sent     int64
}

func (b *pacedBody) Read(p []byte) (int, error) {
	n, err := b.r.Read(p)
	b.sent += int64(n)
	time.Sleep(time.Until(b.start.Add(time.Duration(b.sent) * b.duration / time.Duration(b.size))))
	return n, err
}

func TestMediaUploadDeadline(t *testing.T) {
	f := setupFixture(t, false, false)
	prepareUploadLimits(t, f.dbPath)
	base, st := startTestServer(t, f.dir, false)
	srv := httptest.NewUnstartedServer(base.Config.Handler)
	timeout, duration, blocks := 1500*time.Millisecond, 3*time.Second, 2
	if os.Getenv("LOVE_TEST_SLOW_MEDIA") == "1" {
		timeout, duration, blocks = 30*time.Second, 36*time.Second, 64
	}
	srv.Config.ReadTimeout = timeout
	srv.Config.WriteTimeout = timeout
	srv.Start()
	defer srv.Close()
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	_, err := mw.CreatePart(textproto.MIMEHeader{"Content-Disposition": {`form-data; name="file"; filename="slow.mp4"`}, "Content-Type": {"video/mp4"}})
	if err != nil {
		t.Fatal(err)
	}
	header := buf.Len()
	if err := mw.Close(); err != nil {
		t.Fatal(err)
	}
	block := make([]byte, 1<<20)
	copy(block, []byte{0, 0, 0, 24})
	copy(block[4:], "ftypmp42")
	pieces := []io.Reader{bytes.NewReader(buf.Bytes()[:header])}
	for i := 0; i < blocks; i++ {
		pieces = append(pieces, bytes.NewReader(block))
	}
	pieces = append(pieces, bytes.NewReader(buf.Bytes()[header:]))
	body := &pacedBody{r: io.MultiReader(pieces...), start: time.Now(), size: int64(buf.Len() + blocks*len(block)), duration: duration}
	req, err := http.NewRequest("POST", srv.URL+"/api/media", body)
	if err != nil {
		t.Fatal(err)
	}
	req.ContentLength = body.size
	req.Header.Set("Content-Type", mw.FormDataContentType())
	req.Header.Set("X-Love-Space", "1")
	req.AddCookie(&http.Cookie{Name: "love_session", Value: f.tokenA})
	res, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if time.Since(body.start) <= timeout {
		t.Fatal("upload did not cross default timeout")
	}
	var result struct{ ID string }
	if res.StatusCode != 200 || json.NewDecoder(res.Body).Decode(&result) != nil || result.ID == "" {
		t.Fatalf("upload status %d", res.StatusCode)
	}
	var size int
	if err := st.MainDB().QueryRow("SELECT size FROM media WHERE id=? AND owner='uA'", result.ID).Scan(&size); err != nil || size != blocks*len(block) {
		t.Fatalf("size=%d err=%v", size, err)
	}
	t.Logf("uploaded=%d elapsed=%v", size, time.Since(body.start))
}
