package service

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const musicDropFreshSec = 120.0

var (
	musicDropMu          sync.Mutex
	musicPreviewNameRe   = regexp.MustCompile(`^[0-9a-f]{32}\.preview\.m4a$`)
	musicDropAudioExtMap = map[string]string{
		".flac": "audio/flac",
		".mp3":  "audio/mpeg",
		".m4a":  "audio/mp4",
		".aac":  "audio/aac",
		".ogg":  "audio/ogg",
		".opus": "audio/ogg",
		".wav":  "audio/wav",
		".webm": "audio/webm",
	}
)

func sniffMusicDropMagic(mime string, head []byte) bool {
	switch mime {
	case "audio/flac":
		return bytes.HasPrefix(head, []byte("fLaC"))
	case "audio/mpeg":
		return bytes.HasPrefix(head, []byte("ID3")) || (len(head) > 1 && head[0] == 0xFF && (head[1]&0xE0) == 0xE0)
	case "audio/mp4":
		return len(head) >= 8 && string(head[4:8]) == "ftyp"
	case "audio/aac":
		return len(head) > 1 && head[0] == 0xFF && (head[1]&0xF0) == 0xF0
	case "audio/ogg":
		return bytes.HasPrefix(head, []byte("OggS"))
	case "audio/wav":
		return len(head) >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "WAVE"
	case "audio/webm":
		return bytes.HasPrefix(head, []byte{0x1a, 0x45, 0xdf, 0xa3})
	}
	return false
}

func fileSHA256(p string) (string, error) {
	f, err := os.Open(p)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func probeAudioMeta(p string) (int, string, string) {
	if _, err := exec.LookPath("ffprobe"); err != nil {
		return 0, "", ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ffprobe", "-v", "error", "-show_format", "-of", "json", p).Output()
	if err != nil {
		return 0, "", ""
	}
	var parsed struct {
		Format struct {
			Duration string            `json:"duration"`
			Tags     map[string]string `json:"tags"`
		} `json:"format"`
	}
	if json.Unmarshal(out, &parsed) != nil {
		return 0, "", ""
	}
	dur := 0
	if d, err := strconv.ParseFloat(parsed.Format.Duration, 64); err == nil {
		dur = int(d)
		if dur < 0 {
			dur = 0
		}
		if dur > 86400 {
			dur = 86400
		}
	}
	lower := make(map[string]string, len(parsed.Format.Tags))
	for k, v := range parsed.Format.Tags {
		lower[strings.ToLower(k)] = strings.TrimSpace(v)
	}
	title := truncateRunes(lower["title"], 120)
	artist := lower["artist"]
	if artist == "" {
		artist = lower["album_artist"]
	}
	if artist == "" {
		artist = lower["performer"]
	}
	return dur, title, truncateRunes(artist, 200)
}

func copyFileAtomic(src, dst string) error {
	sf, err := os.Open(src)
	if err != nil {
		return err
	}
	defer sf.Close()
	tmp := dst + ".tmp." + store.NewUUIDHex()[:8]
	df, err := os.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	_, cerr := io.Copy(df, sf)
	serr := df.Close()
	if cerr != nil || serr != nil {
		_ = os.Remove(tmp)
		if cerr != nil {
			return cerr
		}
		return serr
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func uniqueMusicDest(libraryDir, origName, ext string) string {
	base := strings.TrimSpace(filepath.Base(origName))
	stem := strings.TrimSuffix(base, filepath.Ext(base))
	stem = strings.TrimSpace(mdIllegalRe.ReplaceAllString(stem, "_"))
	if stem == "" {
		stem = "track"
	}
	stem = truncateRunes(stem, 120)
	cand := filepath.Join(libraryDir, stem+ext)
	if _, err := os.Lstat(cand); os.IsNotExist(err) {
		return cand
	}
	for i := 2; i < 1000; i++ {
		c := filepath.Join(libraryDir, stem+" ("+strconv.Itoa(i)+")"+ext)
		if _, err := os.Lstat(c); os.IsNotExist(err) {
			return c
		}
	}
	return filepath.Join(libraryDir, stem+"-"+store.NewUUIDHex()[:6]+ext)
}

// MusicDropScan implements POST /api/music-drop/scan (app/music_drop.py:scan_once).
func (s *Service) MusicDropScan(ctx context.Context, nowSec float64) (map[string]any, error) {
	musicDropMu.Lock()
	defer musicDropMu.Unlock()

	library := filepath.Join(s.cfg.DataDir, "media", "music")
	dropDir := filepath.Join(s.cfg.DataDir, "music-drop")
	_ = os.MkdirAll(library, 0o755)
	_ = os.MkdirAll(dropDir, 0o755)

	stats := map[string]int{"imported": 0, "skipped": 0, "failed": 0}
	var owner string
	_ = s.store.MainDB().QueryRowContext(ctx, `SELECT id FROM users WHERE admin=1 ORDER BY created LIMIT 1`).Scan(&owner)
	if owner == "" {
		_ = s.store.MainDB().QueryRowContext(ctx, `SELECT id FROM users ORDER BY created LIMIT 1`).Scan(&owner)
	}
	if owner == "" {
		return map[string]any{"imported": 0, "skipped": 0, "failed": 0}, nil
	}

	known := make(map[string]bool)
	kRows, err := s.store.MainDB().QueryContext(ctx, `SELECT COALESCE(music_file,''), id, ext FROM media WHERE zone='music'`)
	if err == nil {
		for kRows.Next() {
			var mf, id, ext string
			if kRows.Scan(&mf, &id, &ext) == nil {
				if mf != "" {
					known[mf] = true
				} else {
					known[id+ext] = true
				}
			}
		}
		_ = kRows.Close()
	}

	importedPath := filepath.Join(s.cfg.DataDir, "music-drop-imported.json")
	imported := make(map[string]any)
	if raw, err := os.ReadFile(importedPath); err == nil {
		_ = json.Unmarshal(raw, &imported)
	}

	dirs := []struct {
		path   string
		direct bool
	}{
		{path: library, direct: true},
		{path: dropDir, direct: false},
	}

	for _, dir := range dirs {
		entries, err := os.ReadDir(dir.path)
		if err != nil {
			continue
		}
		sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
		for _, de := range entries {
			name := de.Name()
			if dir.direct && known[name] {
				continue
			}
			fullPath := filepath.Join(dir.path, name)
			info, err := os.Lstat(fullPath)
			if err != nil || !info.Mode().IsRegular() || strings.HasPrefix(name, ".") || musicPreviewNameRe.MatchString(name) {
				stats["skipped"]++
				continue
			}
			ext := strings.ToLower(filepath.Ext(name))
			mime, ok := musicDropAudioExtMap[ext]
			if !ok {
				stats["skipped"]++
				continue
			}
			if nowSec-float64(info.ModTime().Unix()) < musicDropFreshSec {
				stats["skipped"]++
				continue
			}
			f, err := os.Open(fullPath)
			if err != nil {
				stats["failed"]++
				continue
			}
			head := make([]byte, 32)
			n, _ := io.ReadFull(f, head)
			_ = f.Close()
			head = head[:n]
			digest, err := fileSHA256(fullPath)
			if err != nil {
				stats["failed"]++
				continue
			}
			if !sniffMusicDropMagic(mime, head) {
				stats["failed"]++
				imported[digest] = map[string]any{"reason": "魔数校验不过", "name": name, "at": nowSec}
				continue
			}
			dur, tagTitle, artist := probeAudioMeta(fullPath)
			title := tagTitle
			if title == "" {
				title = truncateRunes(strings.TrimSuffix(name, filepath.Ext(name)), 120)
			}
			mid := store.NewUUIDHex()
			rid := store.NewUUIDHex()
			targetPath := fullPath
			targetName := name
			copied := false
			dup := false

			if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
				if dir.direct {
					var exists int
					if conn.QueryRowContext(ctx, `SELECT 1 FROM media WHERE zone='music' AND music_file=?`, name).Scan(&exists) == nil && exists == 1 {
						dup = true
						return nil
					}
				}
				var dupID string
				if conn.QueryRowContext(ctx, `
					SELECT m.id FROM records r
					JOIN media m ON m.id = json_extract(r.body, '$.song.mid')
					WHERE r.kind='music' AND r.deleted IS NULL AND json_valid(r.body)
					  AND json_extract(r.body, '$.song.sha256') = ?
					  AND m.zone='music' AND m.attached=1
					LIMIT 1`, digest).Scan(&dupID) == nil && dupID != "" {
					dup = true
					return nil
				}
				if !dir.direct {
					targetPath = uniqueMusicDest(library, name, ext)
					targetName = filepath.Base(targetPath)
					if err := copyFileAtomic(fullPath, targetPath); err != nil {
						return err
					}
					copied = true
				}
				nextStatus := "original"
				if info.Size() > 6*1024*1024 || ext == ".flac" || ext == ".wav" {
					nextStatus = "pending"
				}
				if _, err := conn.ExecContext(ctx,
					`INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone,music_file,status,duration) VALUES (?,?,?,?,?,?,?,1,'music',?,?,?)`,
					mid, owner, name, mime, info.Size(), ext, nowSec, targetName, nextStatus, dur,
				); err != nil {
					if copied {
						_ = os.Remove(targetPath)
					}
					return err
				}
				body, _ := marshalCompactNoEscape(map[string]any{
					"title":   title,
					"content": artist,
					"media":   []string{mid},
					"dur":     dur,
					"song": map[string]any{
						"title":  title,
						"artist": artist,
						"mid":    mid,
						"dur":    dur,
						"sha256": digest,
					},
				})
				if _, err := conn.ExecContext(ctx,
					`INSERT INTO records(id,kind,author,body,created,updated,deleted,published) VALUES (?,'music',?,?,?,?,NULL,?)`,
					rid, owner, body, nowSec, nowSec, nowSec,
				); err != nil {
					if copied {
						_ = os.Remove(targetPath)
					}
					return err
				}
				return store.BumpSharedTx(ctx, conn, false)
			}); err != nil {
				stats["failed"]++
				continue
			}

			if dup {
				stats["skipped"]++
				if !dir.direct {
					_ = os.Remove(fullPath)
				}
				continue
			}
			imported[digest] = map[string]any{"mid": mid, "rid": rid, "at": nowSec, "name": targetName}
			stats["imported"]++
			if !dir.direct {
				_ = os.Remove(fullPath)
			}
		}
	}

	if stats["imported"] > 0 || stats["failed"] > 0 {
		if b, err := json.Marshal(imported); err == nil {
			tmp := importedPath + ".tmp"
			if os.WriteFile(tmp, b, 0o644) == nil {
				_ = os.Rename(tmp, importedPath)
			}
		}
	}
	return map[string]any{
		"imported": stats["imported"],
		"skipped":  stats["skipped"],
		"failed":   stats["failed"],
	}, nil
}
