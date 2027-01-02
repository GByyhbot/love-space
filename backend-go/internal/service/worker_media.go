package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func transcode(ctx context.Context, src, dst string, seconds int, args ...string) error {
	ctx, cancel := context.WithTimeout(ctx, time.Duration(seconds)*time.Second)
	defer cancel()
	tmp, e := os.CreateTemp(filepath.Dir(dst), ".preview-*"+filepath.Ext(dst))
	if e != nil {
		return e
	}
	name := tmp.Name()
	tmp.Close()
	defer os.Remove(name)
	a := []string{"-nostdin", "-y", "-protocol_whitelist", "file,pipe", "-i", src, "-map_metadata", "-1", "-threads", "2"}
	a = append(a, args...)
	a = append(a, name)
	if e = exec.CommandContext(ctx, "ffmpeg", a...).Run(); e != nil {
		return e
	}
	return os.Rename(name, dst)
}
func videoSeconds(duration float64) int { return int(min(900, max(60, 60+duration*2))) }
func mediaDuration(ctx context.Context, src string) float64 {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	raw, e := exec.CommandContext(ctx, "ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", src).Output()
	if e != nil {
		return 0
	}
	v, e := strconv.ParseFloat(strings.TrimSpace(string(raw)), 64)
	if e != nil || math.IsInf(v, 0) || math.IsNaN(v) || v < 0 {
		return 0
	}
	return v
}
func (s *Service) preview(ctx context.Context, r *store.MediaFileRow) (string, float64, error) {
	src := s.resolveMediaOriginalPath(*r)
	if src == "" || filepath.Base(r.ID) != r.ID || strings.ContainsAny(r.ID, "/\\") {
		return "", 0, errors.New("invalid media")
	}
	folder := mediaDirAt(s.cfg.DataDir, r.Zone, r.Mime, r.Created)
	image := strings.HasPrefix(r.Mime, "image/")
	video := strings.HasPrefix(r.Mime, "video/")
	music := r.Zone == "music" && strings.HasPrefix(r.Mime, "audio/")
	dur := 0.0
	if !image {
		dur = mediaDuration(ctx, src)
	}
	ext := ".m4a"
	timeout := 300
	args := []string{"-vn", "-c:a", "aac", "-movflags", "+faststart"}
	if music {
		info, err := os.Stat(src)
		if err != nil {
			return "", dur, err
		}
		switch strings.ToLower(r.Ext) {
		case ".flac", ".wav", ".alac", ".ape":
		default:
			if info.Size() <= 6<<20 {
				return "", dur, nil
			}
		}
		if _, err = exec.LookPath("ffmpeg"); err != nil {
			return "", dur, nil
		}
		args = append(args, "-b:a", "256k")
	} else if image {
		ext = ".jpg"
		timeout = 120
		args = []string{"-frames:v", "1", "-vf", "scale=min(1600\\,iw):min(1600\\,ih):force_original_aspect_ratio=decrease", "-q:v", "3"}
	} else if video {
		ext = ".mp4"
		timeout = videoSeconds(dur)
		args = []string{"-vf", "scale=-2:min(1080\\,ih)", "-c:v", "libx264", "-preset", "fast", "-crf", "25", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart"}
	}
	name := r.ID + ".preview" + ext
	dst := filepath.Join(folder, name)
	if e := transcode(ctx, src, dst, timeout, args...); e != nil {
		return "", dur, e
	}
	if music {
		a, e := os.Stat(src)
		if e != nil {
			return "", dur, e
		}
		b, e := os.Stat(dst)
		if e != nil {
			return "", dur, e
		}
		if b.Size() >= a.Size() {
			os.Remove(dst)
			return "", dur, nil
		}
	}
	if video {
		_ = transcode(ctx, dst, filepath.Join(folder, r.ID+".preview.jpg"), 120, "-frames:v", "1", "-vf", "scale=640:-2")
	}
	return name, dur, nil
}
func (s *Service) processMedia(ctx context.Context) error {
	var r *store.MediaFileRow
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		var id string
		e := c.QueryRowContext(ctx, "SELECT id FROM media WHERE status='pending' AND attached=1 ORDER BY created LIMIT 1").Scan(&id)
		if errors.Is(e, sql.ErrNoRows) {
			return nil
		}
		if e != nil {
			return e
		}
		r, e = queryMediaFileRowTx(ctx, c, id)
		if e != nil {
			return e
		}
		_, e = c.ExecContext(ctx, "UPDATE media SET status='processing' WHERE id=? AND status='pending'", id)
		return e
	})
	if err != nil || r == nil {
		return err
	}
	preview, duration, e := s.preview(ctx, r)
	status := "original"
	var problem, seconds any
	if duration > 0 {
		seconds = duration
	}
	if preview != "" {
		status = "ready"
	}
	if e != nil {
		problem = "预览转换失败，原文件仍保留"
	}
	if ctx.Err() != nil {
		status = "pending"
		problem = nil
	}
	finish, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return s.store.WithImmediateTx(finish, func(ctx context.Context, c *sql.Conn) error {
		res, e := c.ExecContext(ctx, "UPDATE media SET status=?,preview=?,error=?,duration=? WHERE id=? AND status='processing'", status, preview, problem, seconds, r.ID)
		if e != nil {
			return e
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if n == 0 {
			return discardOrphanPreview(ctx, c, mediaDirAt(s.cfg.DataDir, r.Zone, r.Mime, r.Created), r.ID, preview)
		}
		if strings.HasPrefix(r.Mime, "image/") && (strings.EqualFold(r.Ext, ".heic") || strings.EqualFold(r.Ext, ".heif")) {
			if path := s.resolveMediaOriginalPath(*r); path != "" {
				at, lat, lng := extractImageEXIF(path, spaceLocTx(ctx, c).String())
				_, e = c.ExecContext(ctx, "UPDATE media SET taken_at=?,gps_lat=CASE WHEN ? IS NOT NULL THEN ? WHEN gps_source='mediastore' THEN gps_lat END,gps_lng=CASE WHEN ? IS NOT NULL THEN ? WHEN gps_source='mediastore' THEN gps_lng END,gps_source=CASE WHEN ? IS NOT NULL THEN 'exif' WHEN gps_source='mediastore' THEN 'mediastore' END,exif_scanned=CASE WHEN ? IS NOT NULL OR ? IS NOT NULL OR gps_source='mediastore' THEN 1 ELSE 2 END WHERE id=?", at, lat, lat, lng, lng, lat, at, lat, r.ID)
				if e != nil {
					return e
				}
			}
		}
		if status == "ready" {
			visible, err := s.workerShared(ctx, c, r.ID)
			if err != nil {
				return err
			}
			if visible {
				return store.BumpSharedTx(ctx, c, false)
			}
		}
		return nil
	})
}

func (s *Service) workerShared(ctx context.Context, c *sql.Conn, id string) (bool, error) {
	_, personal, e := s.store.GetAlbumLockSetsConn(ctx, c, "")
	if e != nil {
		return false, e
	}
	rows, e := c.QueryContext(ctx, "SELECT r.kind,r.body FROM records r,json_each(r.body,'$.media') j WHERE r.deleted IS NULL AND r.kind NOT IN ('diary','draft','surprise') AND j.value=?", id)
	if e != nil {
		return false, e
	}
	defer rows.Close()
	for rows.Next() {
		var kind, raw string
		if e = rows.Scan(&kind, &raw); e != nil {
			return false, e
		}
		var b map[string]any
		if e = json.Unmarshal([]byte(raw), &b); e != nil {
			return false, e
		}
		_, hidden := personal[stringOrEmpty(b["album"])]
		if kind == "album" && b["lock_mode"] == "personal" || kind == "ledger" && b["scope"] == "personal" || kind == "post" && hidden {
			continue
		}
		return true, nil
	}
	return false, rows.Err()
}

// A concurrent delete can win during transcoding. A surviving row may
// already reference these paths, so only discard files for a missing row.
func discardOrphanPreview(ctx context.Context, c *sql.Conn, folder, id, preview string) error {
	if preview == "" || filepath.Base(preview) != preview || strings.ContainsAny(preview, "/\\") {
		return nil
	}
	var exists int
	if err := c.QueryRowContext(ctx, "SELECT EXISTS(SELECT 1 FROM media WHERE id=?)", id).Scan(&exists); err != nil {
		return err
	}
	if exists != 0 {
		return nil
	}
	paths := []string{preview}
	if preview == id+".preview.mp4" {
		paths = append(paths, id+".preview.jpg")
	}
	var result error
	for _, name := range paths {
		if err := os.Remove(filepath.Join(folder, name)); err != nil && !os.IsNotExist(err) {
			result = errors.Join(result, err)
		}
	}
	return result
}
