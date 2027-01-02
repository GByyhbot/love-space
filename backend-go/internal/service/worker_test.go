package service

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"fmt"
	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestWorkerLease(t *testing.T) {
	d := t.TempDir()
	off := &Service{cfg: &config.Config{DataDir: d}}
	stop, err := off.StartWorker(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	stop()
	files, _ := os.ReadDir(d)
	if len(files) != 0 {
		t.Fatal("disabled worker wrote files")
	}
	a, e := acquireWorker(d)
	if e != nil {
		t.Fatal(e)
	}
	if b, e := acquireWorker(d); e == nil {
		b()
		t.Fatal("double worker")
	}
	a()
	b, e := acquireWorker(d)
	if e != nil {
		t.Fatal(e)
	}
	b()
}
func TestWorkerCalendar(t *testing.T) {
	day := func(s string) time.Time {
		v, e := time.Parse(time.DateOnly, s)
		if e != nil {
			t.Fatal(e)
		}
		return v
	}
	for _, tc := range []struct {
		original, today, result string
		annual                  any
	}{
		{"2024-02-29", "2025-02-20", "2025-02-28", true},
		{"2024-02-29", "2025-03-01", "2026-02-28", true},
		{"2024-01-01", "2025-03-01", "2024-01-01", false},
		{"2024-02-10", "2025-01-01", "2025-01-29", "lunar"},
	} {
		if got := dueAnniversary(day(tc.original), day(tc.today), tc.annual); !got.Equal(day(tc.result)) {
			t.Fatal(got)
		}
	}
	if !isQuiet(23, 22, 8) || !isQuiet(7, 22, 8) || isQuiet(8, 22, 8) || isQuiet(11, 9, 9) || !isQuiet(11, 9, 12) {
		t.Fatal("quiet hours")
	}
	if videoSeconds(0) != 60 || videoSeconds(100) != 260 || videoSeconds(9999) != 900 {
		t.Fatal("timeout")
	}
}
func TestWorkerRetentionAndReplica(t *testing.T) {
	parent := t.TempDir()
	dir := filepath.Join(parent, "data", "backups")
	other := filepath.Join(parent, "other")
	for _, p := range []string{dir, other} {
		if e := os.MkdirAll(p, 0700); e != nil {
			t.Fatal(e)
		}
	}
	data := []byte("synthetic")
	for i := 0; i < 10; i++ {
		name := fmt.Sprintf("backup-20261231-00000%d-abcdef.zip.enc", i)
		if e := os.WriteFile(filepath.Join(dir, name), data, 0600); e != nil {
			t.Fatal(e)
		}
	}
	if e := os.WriteFile(filepath.Join(dir, "keep.zip.enc"), data, 0600); e != nil {
		t.Fatal(e)
	}
	current := "backup-20261231-000000-abcdef.zip.enc"
	if e := pruneBackups(dir, current); e != nil {
		t.Fatal(e)
	}
	list, _ := os.ReadDir(dir)
	if len(list) != 8 || !isRegularNoSymlink(filepath.Join(dir, "keep.zip.enc")) {
		t.Fatal(list)
	}
	src := filepath.Join(dir, current)
	sum := sha256.Sum256(data)
	digest := hex.EncodeToString(sum[:])
	t.Setenv("BACKUP_EXTRA_MARKER", "test")
	if copyReplica(src, other, digest) == nil {
		t.Fatal("missing marker accepted")
	}
	if e := os.WriteFile(filepath.Join(other, ".love-backup-target"), []byte("test"), 0600); e != nil {
		t.Fatal(e)
	}
	if copyReplica(src, other, "bad") == nil {
		t.Fatal("accepted corrupt replica")
	}
	if e := copyReplica(src, other, digest); e != nil {
		t.Fatal(e)
	}
	if archiveDigest(filepath.Join(other, current)) != digest {
		t.Fatal("bad replica")
	}
	if copyReplica(src, dir, digest) == nil {
		t.Fatal("replica in data")
	}
}
func TestWorkerClosedTargets(t *testing.T) {
	t.Setenv("NOTIFY_ALLOWED_PRIVATE_HOSTS", "")
	if c, e := notifyDial(context.Background(), "tcp", "127.0.0.1:443"); e == nil {
		c.Close()
		t.Fatal("loopback")
	}
	enc, e := encryptLoveEnc1([]byte("roundtrip"), "dummy")
	if e != nil {
		t.Fatal(e)
	}
	enc[len(enc)-1] ^= 1
	if _, e = openEnvelope(enc, "dummy"); e == nil {
		t.Fatal("corruption accepted")
	}
}

func TestWorkerOrphanVideo(t *testing.T) {
	ctx := context.Background()
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	c, err := db.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	d := t.TempDir()
	for _, name := range []string{"v.mp4", "v.preview.mp4", "v.preview.jpg", "other.preview.jpg"} {
		if err := os.WriteFile(filepath.Join(d, name), []byte("fixture"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for i, q := range []string{"CREATE TABLE media(id TEXT); INSERT INTO media VALUES ('v')", "DELETE FROM media"} {
		if _, err := c.ExecContext(ctx, q); err != nil {
			t.Fatal(err)
		}
		if err := discardOrphanPreview(ctx, c, d, "v", "v.preview.mp4"); err != nil {
			t.Fatal(err)
		}
		for _, name := range []string{"v.mp4", "v.preview.mp4", "v.preview.jpg", "other.preview.jpg"} {
			_, err := os.Stat(filepath.Join(d, name))
			gone := i == 1 && (name == "v.preview.mp4" || name == "v.preview.jpg")
			if (gone && !os.IsNotExist(err)) || (!gone && err != nil) {
				t.Fatalf("step %d %s: %v", i, name, err)
			}
		}
	}
}
