package service

import (
	"context"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	storageZones      = []string{"chat", "timeline", "album", "music", "private", "space", "inbox"}
	storageZoneSet    = map[string]bool{"chat": true, "timeline": true, "album": true, "music": true, "private": true, "space": true, "inbox": true}
	resumePartPattern = regexp.MustCompile(`^resume-[0-9a-f]{64}\.part$`)
)

func fileSizeIfRegular(path string) int64 {
	fi, err := os.Stat(path)
	if err != nil || !fi.Mode().IsRegular() {
		return 0
	}
	return fi.Size()
}

func backupDirBytes(dir string) int64 {
	fi, err := os.Lstat(dir)
	if err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return 0
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	var total int64
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".zip") && !strings.HasSuffix(name, ".zip.enc") {
			continue
		}
		info, err := os.Lstat(filepath.Join(dir, name))
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		total += info.Size()
	}
	return total
}

func partialUploadsUsage(tmpDir string, nowSec float64) map[string]any {
	var count, size, reclaimable int64
	entries, err := os.ReadDir(tmpDir)
	if err == nil {
		for _, entry := range entries {
			if !resumePartPattern.MatchString(entry.Name()) {
				continue
			}
			full := filepath.Join(tmpDir, entry.Name())
			info, lerr := os.Lstat(full)
			if lerr != nil || !info.Mode().IsRegular() {
				continue
			}
			mtime := float64(info.ModTime().UnixNano()) / 1e9
			if nowSec-mtime > 3600 {
				reclaimable += info.Size()
			}
			size += info.Size()
			count++
		}
	}
	return map[string]any{
		"count":       count,
		"bytes":       size,
		"reclaimable": reclaimable,
		"removed":     int64(0),
	}
}

// GetStorage implements GET /api/storage (admin only).
func (s *Service) GetStorage(ctx context.Context, user store.UserRow, now time.Time) (map[string]any, error) {
	if user.Admin == 0 {
		return nil, &DomainError{Status: 403, Detail: "需要管理员账号"}
	}
	free, totalDisk, err := diskUsage(s.cfg.DataDir)
	if err != nil {
		return nil, err
	}

	mediaRows, err := s.store.ListAllMediaForStorage(ctx)
	if err != nil {
		return nil, err
	}

	byKind := map[string]int64{"image": 0, "video": 0, "audio": 0}
	byZone := make(map[string]int64, len(storageZones))
	for _, z := range storageZones {
		byZone[z] = 0
	}
	byMonth := make(map[string]int64)

	var mediaSum int64
	for _, r := range mediaRows {
		kind := "audio"
		if strings.HasPrefix(r.Mime, "image/") {
			kind = "image"
		} else if strings.HasPrefix(r.Mime, "video/") {
			kind = "video"
		}
		byKind[kind] += r.Size
		mediaSum += r.Size
		zone := r.Zone
		if !storageZoneSet[zone] {
			zone = "inbox"
		}
		byZone[zone] += r.Size
		month := time.Unix(int64(math.Floor(r.Created)), 0).UTC().Format("2006-01")
		byMonth[month] += r.Size
	}

	mKeys := make([]string, 0, len(byMonth))
	for k := range byMonth {
		mKeys = append(mKeys, k)
	}
	sort.Strings(mKeys)
	if len(mKeys) > 12 {
		mKeys = mKeys[len(mKeys)-12:]
	}
	trimmedMonth := make(map[string]int64, len(mKeys))
	for _, k := range mKeys {
		trimmedMonth[k] = byMonth[k]
	}

	dbSize := fileSizeIfRegular(filepath.Join(s.cfg.DataDir, "love.db")) +
		fileSizeIfRegular(filepath.Join(s.cfg.DataDir, "love.db-wal")) +
		fileSizeIfRegular(filepath.Join(s.cfg.DataDir, "period.db")) +
		fileSizeIfRegular(filepath.Join(s.cfg.DataDir, "period.db-wal"))

	backupsSize := backupDirBytes(filepath.Join(s.cfg.DataDir, "backups"))
	mainCnt, periodCnt, mediaCnt, err := s.store.CountActiveMainAndPeriodRecords(ctx)
	if err != nil {
		return nil, err
	}
	nowSec := float64(now.UnixNano()) / 1e9

	return map[string]any{
		"total":           mediaSum + dbSize + backupsSize,
		"media_by_kind":   byKind,
		"media_by_zone":   byZone,
		"partial_uploads": partialUploadsUsage(filepath.Join(s.cfg.DataDir, "tmp"), nowSec),
		"media_by_month":  trimmedMonth,
		"db":              dbSize,
		"backups":         backupsSize,
		"disk_free":       free,
		"disk_total":      totalDisk,
		"record_count":    mainCnt + periodCnt,
		"media_count":     mediaCnt,
	}, nil
}
