package service

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

var backupName = regexp.MustCompile("^backup-[0-9]{8}-[0-9]{6}(-[0-9a-f]{6})?[.]zip([.]enc)?$")

func backupSpace(dir string) error {
	need := uint64(60 << 20)
	for _, name := range []string{"media", "bubbles"} {
		e := filepath.WalkDir(filepath.Join(dir, name), func(p string, d fs.DirEntry, e error) error {
			if e != nil {
				return e
			}
			if d.Type().IsRegular() {
				st, e := d.Info()
				if e != nil {
					return e
				}
				need += 4 * uint64(st.Size())
			}
			return nil
		})
		if e != nil && !os.IsNotExist(e) {
			return e
		}
	}
	entries, e := filepath.Glob(filepath.Join(dir, "*.db*"))
	if e != nil {
		return e
	}
	for _, p := range entries {
		st, e := os.Stat(p)
		if e != nil {
			return e
		}
		need += 4 * uint64(st.Size())
	}
	free, _, e := diskUsage(dir)
	if e != nil {
		return e
	}
	if free < need {
		return errors.New("insufficient backup space")
	}
	return nil
}

func backupGCM(password string, salt []byte) (cipher.AEAD, error) {
	k, e := pbkdf2.Key(sha256.New, password, salt, backupPBKDFIter, 32)
	if e != nil {
		return nil, e
	}
	block, e := aes.NewCipher(k)
	if e != nil {
		return nil, e
	}
	return cipher.NewGCM(block)
}
func openEnvelope(b []byte, pw string) ([]byte, error) {
	parts := bytes.SplitN(b, []byte{10}, 4)
	if len(parts) != 4 || string(parts[0])+"\n" != backupEncMagic {
		return nil, errors.New("bad envelope")
	}
	salt, e := base64.StdEncoding.DecodeString(string(parts[1]))
	if e != nil || len(salt) != 16 {
		return nil, errors.New("invalid salt")
	}
	nonce, e := base64.StdEncoding.DecodeString(string(parts[2]))
	if e != nil || len(nonce) != 12 {
		return nil, errors.New("invalid nonce")
	}
	g, e := backupGCM(pw, salt)
	if e != nil {
		return nil, e
	}
	return g.Open(parts[3][:0], nonce, parts[3], append(salt, backupEncMagic...))
}

// One buffer for the archive, encryption and read-back. Never publish before verification.
func (s *Service) sealAndCheck(ctx context.Context, src, dst, password string, key []byte, period bool) (string, error) {
	f, e := os.Open(src)
	if e != nil {
		return "", e
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return "", e
	}
	salt, nonce := make([]byte, 16), make([]byte, 12)
	if _, e = rand.Read(salt); e != nil {
		return "", e
	}
	if _, e = rand.Read(nonce); e != nil {
		return "", e
	}
	g, e := backupGCM(password, salt)
	if e != nil {
		return "", e
	}
	header := backupEncMagic + base64.StdEncoding.EncodeToString(salt) + "\n" + base64.StdEncoding.EncodeToString(nonce) + "\n"
	if st.Size() > int64(^uint(0)>>1)-100 || st.Size() >= (1<<36)-32 {
		return "", errors.New("unsupported archive size")
	}
	buf, release, e := archiveBuffer(filepath.Dir(dst), int64(len(header)+g.Overhead())+st.Size())
	if e != nil {
		return "", e
	}
	defer release()
	copy(buf, header)
	payload := buf[len(header):]
	if e = readBackupChunks(ctx, f, payload[:st.Size()]); e != nil {
		return "", e
	}
	g.Seal(payload[:0], nonce, payload[:st.Size()], append(salt, backupEncMagic...))
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	out, e := os.OpenFile(dst, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if e != nil {
		return "", e
	}
	defer out.Close()
	if e = writeBackupChunks(ctx, out, buf); e != nil {
		return "", e
	}
	if e = readBackupChunks(ctx, out, buf); e != nil {
		return "", e
	}
	sum := sha256.Sum256(buf)
	plain, e := openEnvelope(buf, password)
	if e != nil {
		return "", e
	}
	z, e := zip.NewReader(bytes.NewReader(plain), int64(len(plain)))
	if e != nil {
		return "", e
	}
	seen := map[string]bool{}
	sizes := map[string]uint64{}
	for _, f := range z.File {
		sizes[f.Name] = f.UncompressedSize64
	}
	for _, entry := range z.File {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		if seen[entry.Name] || !fs.ValidPath(entry.Name) || strings.Contains(entry.Name, "\\") {
			return "", errors.New("invalid archive path")
		}
		seen[entry.Name] = true
		reader, e := entry.Open()
		if e != nil {
			return "", e
		}
		switch entry.Name {
		case "secret.key.enc":
			raw, err := io.ReadAll(reader)
			reader.Close()
			if err != nil {
				return "", err
			}
			secret, err := openEnvelope(raw, password)
			if err != nil || !bytes.Equal(secret, key) {
				return "", errors.New("key verification failed")
			}
		case "love.db", "period.db":
			path := filepath.Join(filepath.Dir(dst), "check-"+entry.Name)
			target, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
			if err != nil {
				reader.Close()
				return "", err
			}
			_, err = io.Copy(target, reader)
			reader.Close()
			ce := target.Close()
			if err != nil {
				return "", err
			}
			if ce != nil {
				return "", ce
			}
			db, err := sql.Open("sqlite", path)
			if err != nil {
				return "", err
			}
			var status string
			err = db.QueryRowContext(ctx, "PRAGMA integrity_check").Scan(&status)
			if err == nil {
				err = s.checkSnapshot(ctx, db, entry.Name == "period.db", sizes)
			}
			db.Close()
			if err != nil || status != "ok" {
				return "", errors.New("backup database invalid")
			}
		default:
			_, e = io.Copy(io.Discard, reader)
			reader.Close()
			if e != nil {
				return "", e
			}
		}
	}
	if !seen["love.db"] || !seen["secret.key.enc"] || !seen["manifest.json"] || seen["period.db"] != period {
		return "", errors.New("missing backup entries")
	}
	return hex.EncodeToString(sum[:]), nil
}

func pruneBackups(dir, current string) error {
	files, e := os.ReadDir(dir)
	if e != nil {
		return e
	}
	type item struct {
		name string
		ts   time.Time
	}
	var entries []item
	if !isRegularNoSymlink(filepath.Join(dir, current)) {
		return errors.New("missing current archive")
	}
	for _, f := range files {
		if !backupName.MatchString(f.Name()) || !f.Type().IsRegular() || f.Name() == current {
			continue
		}
		st, e := f.Info()
		if e != nil {
			return e
		}
		entries = append(entries, item{f.Name(), st.ModTime()})
	}
	sort.SliceStable(entries, func(i, j int) bool { return entries[i].ts.After(entries[j].ts) })
	for i := 6; i < len(entries); i++ {
		if e = os.Remove(filepath.Join(dir, entries[i].name)); e != nil {
			return e
		}
	}
	return nil
}
func archiveDigest(p string) string {
	if !isRegularNoSymlink(p) {
		return ""
	}
	f, e := os.Open(p)
	if e != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, e = copyArchiveFile(context.Background(), h, f); e != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}
func copyReplica(src, dir, expected string) error {
	if !filepath.IsAbs(dir) || expected == "" {
		return errors.New("invalid replica target")
	}
	st, e := os.Lstat(dir)
	if e != nil || !st.IsDir() {
		return errors.New("unmounted replica target")
	}
	dir, e = filepath.EvalSymlinks(dir)
	if e != nil {
		return e
	}
	data, e := filepath.EvalSymlinks(filepath.Dir(filepath.Dir(src)))
	if e != nil {
		return e
	}
	if rel, err := filepath.Rel(data, dir); err == nil && filepath.IsLocal(rel) {
		return errors.New("replica inside data")
	}
	if marker := strings.TrimSpace(os.Getenv("BACKUP_EXTRA_MARKER")); marker != "" {
		p := filepath.Join(dir, ".love-backup-target")
		st, e := os.Lstat(p)
		if e != nil || !st.Mode().IsRegular() || st.Size() > 256 {
			return errors.New("invalid marker")
		}
		b, e := os.ReadFile(p)
		if e != nil || strings.TrimSpace(string(b)) != marker {
			return errors.New("wrong replica target")
		}
	}
	reapReplicaPartials(dir)
	dst := filepath.Join(dir, filepath.Base(src))
	if _, e = os.Lstat(dst); e == nil {
		if archiveDigest(dst) == expected {
			return nil
		}
		return errors.New("replica conflict")
	}
	free, _, e := diskUsage(dir)
	if e != nil {
		return e
	}
	info, e := os.Stat(src)
	if e != nil {
		return e
	}
	if free < uint64(info.Size())+16<<20 {
		return errors.New("insufficient replica storage")
	}
	in, e := os.Open(src)
	if e != nil {
		return e
	}
	defer in.Close()
	out, e := os.CreateTemp(dir, ".love-*.partial")
	if e != nil {
		return e
	}
	defer os.Remove(out.Name())
	if e = holdBackup(out); e != nil {
		out.Close()
		return e
	}
	_, e = copyArchiveFile(context.Background(), &archiveWriter{file: out}, in)
	if e == nil {
		e = out.Sync()
	}
	ce := out.Close()
	if e != nil {
		return e
	}
	if ce != nil {
		return ce
	}
	if archiveDigest(out.Name()) != expected {
		return errors.New("invalid replica digest")
	}
	if e = os.Chtimes(out.Name(), info.ModTime(), info.ModTime()); e != nil {
		return e
	}
	if _, e = os.Lstat(dst); !os.IsNotExist(e) {
		return errors.New("replica collision")
	}
	if e = os.Rename(out.Name(), dst); e != nil {
		return e
	}
	syncFolder(dir)
	return pruneBackups(dir, filepath.Base(src))
}
func (s *Service) retryReplica(ctx context.Context) error {
	dir := strings.TrimSpace(os.Getenv("BACKUP_EXTRA_DIR"))
	if dir == "" {
		return nil
	}
	backupOpMu.Lock()
	defer backupOpMu.Unlock()
	raw, ok, e := s.store.GetSettingRaw(ctx, "backup_health_v1")
	if e != nil || !ok {
		return e
	}
	var history map[string]map[string]json.RawMessage
	if e = json.Unmarshal(raw, &history); e != nil {
		return e
	}
	now := time.Now().Unix()
	names := make([]string, 0, len(history))
	for k := range history {
		names = append(names, k)
	}
	sort.Slice(names, func(i, j int) bool {
		a, b := history[names[i]], history[names[j]]
		var m, n int64
		_ = json.Unmarshal(a["mtime"], &m)
		_ = json.Unmarshal(b["mtime"], &n)
		if m != n {
			return m > n
		}
		var r, t float64
		_ = json.Unmarshal(a["retry_at"], &r)
		_ = json.Unmarshal(b["retry_at"], &t)
		if r != t {
			return r < t
		}
		return names[i] < names[j]
	})
	for _, name := range names {
		row := history[name]
		if !backupName.MatchString(name) || string(row["replica"]) != "\"pending\"" {
			continue
		}
		var retry float64
		_ = json.Unmarshal(row["retry_at"], &retry)
		if retry > float64(now) {
			continue
		}
		var digest string
		if e = json.Unmarshal(row["sha256"], &digest); e != nil {
			return e
		}
		src := filepath.Join(s.cfg.DataDir, "backups", name)
		state := "verified"
		if digest == "" || archiveDigest(src) != digest {
			state = "missing"
		} else if copyReplica(src, dir, digest) != nil {
			state = "pending"
		}
		return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
			if err := workerSetting(ctx, c, "backup_health_v1", &history); err != nil {
				return err
			}
			r := history[name]
			if r == nil || string(r["sha256"]) != string(row["sha256"]) {
				return errors.New("missing backup history")
			}
			r["replica"], _ = json.Marshal(state)
			r["retry_at"] = json.RawMessage("0")
			if state == "missing" {
				if err := backupAlert(ctx, c, "replica-source", "本地备份文件已缺失或变化，已停止对应副本重试，请检查本地备份目录"); err != nil {
					return err
				}
			}
			if state == "pending" {
				if err := backupAlert(ctx, c, "replica", "本地备份已验证，副本写入或校验失败，请检查挂载、容量和权限，约一小时后重试"); err != nil {
					return err
				}
				r["retry_at"] = json.RawMessage(fmt.Sprint(now + 3600))
			}
			if state == "verified" {
				if retry > 0 {
					if e := backupAlert(ctx, c, "replica-recovered", "有待重试的备份副本已补传并通过校验，请在备份列表核对其余副本"); e != nil {
						return e
					}
				}
				r["copied_at"] = json.RawMessage(fmt.Sprint(now))
			}
			data, err := json.Marshal(history)
			if err != nil {
				return err
			}
			_, err = c.ExecContext(ctx, "UPDATE settings SET value=? WHERE key='backup_health_v1'", string(data))
			return err
		})
	}
	return nil
}

func (s *Service) checkSnapshot(ctx context.Context, db *sql.DB, period bool, sizes map[string]uint64) error {
	table := "records"
	if period {
		table = "period"
	} else {
		var count int
		if e := db.QueryRowContext(ctx, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('users','records','media','settings')").Scan(&count); e != nil || count != 4 {
			return errors.New("missing core tables")
		}
		media, e := db.QueryContext(ctx, "SELECT id,ext,zone,coalesce(music_file,''),size FROM media WHERE attached=1")
		if e != nil {
			return e
		}
		defer media.Close()
		for media.Next() {
			var id, ext, zone, music string
			var size uint64
			if e = media.Scan(&id, &ext, &zone, &music, &size); e != nil {
				return e
			}
			name := "media/" + id + ext
			if zone == "music" && music != "" {
				name = "media/music/" + music
			}
			if n, ok := sizes[name]; !ok || n != size {
				return errors.New("missing attached original")
			}
		}
		if e = media.Err(); e != nil {
			return e
		}
		var channels int
		if e := db.QueryRowContext(ctx, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='channels'").Scan(&channels); e != nil {
			return e
		}
		if channels == 1 {
			rows, e := db.QueryContext(ctx, "SELECT config FROM channels WHERE config!=''")
			if e != nil {
				return e
			}
			defer rows.Close()
			for rows.Next() {
				var token string
				if e = rows.Scan(&token); e != nil {
					return e
				}
				b, e := s.keys.OpenChannel(token)
				if e != nil || !json.Valid(b) {
					return errors.New("channel restore")
				}
			}
			if e = rows.Err(); e != nil {
				return e
			}
		}
	}
	rows, e := db.QueryContext(ctx, "SELECT id,kind,body FROM "+table+" WHERE kind IN ('period','diary','draft','surprise','ledger')")
	if e != nil {
		return e
	}
	defer rows.Close()
	for rows.Next() {
		var id, k, b string
		if e = rows.Scan(&id, &k, &b); e != nil {
			return e
		}
		if _, _, e = s.decodeBody(id, k, b); e != nil {
			return e
		}
	}
	return rows.Err()
}

// Evict clean ZIP and ciphertext chunks while the authenticated envelope
// is mapped. Keep full disk readback before publishing the archive.
const backupChunk = 16 << 20

func readBackupChunks(ctx context.Context, f *os.File, b []byte) error {
	for i := 0; i < len(b); i += backupChunk {
		if err := ctx.Err(); err != nil {
			return err
		}
		part := b[i:min(i+backupChunk, len(b))]
		if _, err := f.ReadAt(part, int64(i)); err != nil {
			return err
		}
		forgetArchivePages(f, int64(i), int64(len(part)))
	}
	return nil
}
func writeBackupChunks(ctx context.Context, f *os.File, b []byte) error {
	for i := 0; i < len(b); i += backupChunk {
		if err := ctx.Err(); err != nil {
			return err
		}
		part := b[i:min(i+backupChunk, len(b))]
		if _, err := f.Write(part); err != nil {
			return err
		}
		if err := f.Sync(); err != nil {
			return err
		}
		forgetArchivePages(f, int64(i), int64(len(part)))
	}
	return nil
}

// Bound the clean and dirty page cache of staging ZIPs and replicas.
// The caller still syncs the final tail before closing the file.
type archiveWriter struct {
	file            *os.File
	written, synced int64
}

func (w *archiveWriter) Write(p []byte) (int, error) {
	n, err := w.file.Write(p)
	w.written += int64(n)
	if err == nil && w.written-w.synced >= backupChunk {
		if err = w.file.Sync(); err == nil {
			forgetArchivePages(w.file, w.synced, w.written-w.synced)
			w.synced = w.written
		}
	}
	return n, err
}

func copyArchiveFile(ctx context.Context, dst io.Writer, src *os.File) (int64, error) {
	var total int64
	for {
		if err := ctx.Err(); err != nil {
			return total, err
		}
		n, err := io.Copy(dst, io.LimitReader(cancellableFile{ctx, src}, backupChunk))
		if n > 0 {
			forgetArchivePages(src, total, n)
		}
		total += n
		if err != nil || n < backupChunk {
			return total, err
		}
	}
}
