package service

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var serviceStartedAt = time.Now().UTC().Format(time.RFC3339)

// Release builds may pin the three values via -X. Empty Compose overrides
// must not erase these defaults. Unpinned builds retain Python's dev defaults.
var (
	releaseWeb    string
	releaseBuild  string
	releaseAPK    string
	versionPrefix = regexp.MustCompile(`^v?([0-9]+(?:\.[0-9]+)*)`)
)

func cleanVersion(value string) string {
	if m := versionPrefix.FindStringSubmatch(value); m != nil {
		return m[1]
	}
	return value
}

func versionValue(key, pinned, fallback string) string {
	if pinned == "" {
		pinned = fallback
	}
	return envOrDefault(key, pinned)
}

func envOrDefault(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

// StaticDir resolves the directory holding index.html / manifest.webmanifest / lovespace.apk.
func StaticDir() string {
	if v := strings.TrimSpace(os.Getenv("STATIC_DIR")); v != "" {
		return v
	}
	for _, cand := range []string{"/app/static", "static"} {
		if info, err := os.Stat(cand); err == nil && info.IsDir() {
			return cand
		}
	}
	return "static"
}

func apkVersion() string {
	return cleanVersion(versionValue("LOVE_APK_VERSION", releaseAPK, "0.0.0"))
}

func apkGithubURL() string {
	repo := envOrDefault("APK_GITHUB_REPO", "GByyhbot/love-space")
	asset := envOrDefault("APK_ASSET_NAME", "app-arm64-v8a-release.apk")
	return fmt.Sprintf("https://github.com/%s/releases/download/app-v%s/%s", repo, apkVersion(), asset)
}

func apkLocalURL() string {
	return "/static/lovespace.apk?v=" + apkVersion()
}

func apkHasLocal() bool {
	p := filepath.Join(StaticDir(), "lovespace.apk")
	info, err := os.Stat(p)
	return err == nil && info.Mode().IsRegular()
}

// APKDownloadURL returns the redirect target for GET /apk/download.
func APKDownloadURL(direct int) string {
	if direct == 0 && apkHasLocal() {
		return apkLocalURL()
	}
	u := apkGithubURL()
	if direct == 0 {
		if pfx := strings.TrimSpace(os.Getenv("APK_PROXY_PREFIX")); pfx != "" {
			u = strings.TrimRight(pfx, "/") + "/" + u
		}
	}
	return u
}

func isoOrNil(ts float64) any {
	if ts <= 0 || math.IsNaN(ts) || math.IsInf(ts, 0) {
		return nil
	}
	t := time.Unix(0, int64(ts*1e9)).UTC()
	if t.Nanosecond()/1000 == 0 {
		return t.Format("2006-01-02T15:04:05+00:00")
	}
	return t.Format("2006-01-02T15:04:05.000000+00:00")
}

func parseSettingFloat(raw json.RawMessage) float64 {
	if len(raw) == 0 {
		return 0
	}
	var f float64
	if json.Unmarshal(raw, &f) == nil {
		return f
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		var sf float64
		if json.Unmarshal([]byte(s), &sf) == nil {
			return sf
		}
	}
	return 0
}

// GetStatus implements GET /api/status (public).
func (s *Service) GetStatus(ctx context.Context, nowSec float64) (map[string]any, error) {
	var userCount, pendingMedia int
	if err := s.store.MainDB().QueryRowContext(ctx, `SELECT count(*) FROM users`).Scan(&userCount); err != nil {
		return nil, err
	}
	_ = s.store.MainDB().QueryRowContext(ctx, `SELECT count(*) FROM media WHERE status='pending'`).Scan(&pendingMedia)

	rawAuto, _, _ := s.store.GetSettingRaw(ctx, "last_backup")
	rawManual, _, _ := s.store.GetSettingRaw(ctx, "last_backup_manual")
	rawRetry, _, _ := s.store.GetSettingRaw(ctx, "backup_retry_at")
	autoTS := parseSettingFloat(rawAuto)
	manualTS := parseSettingFloat(rawManual)
	retryTS := parseSettingFloat(rawRetry)

	var newest float64
	if autoTS > newest {
		newest = autoTS
	}
	if manualTS > newest {
		newest = manualTS
	}
	dueTS := 0.0
	if autoTS > 0 {
		dueTS = autoTS + 86400
	}
	nextDue := math.Max(dueTS, retryTS)

	var ageHours any
	if newest > 0 {
		ageHours = math.Round(((nowSec-newest)/3600.0)*10) / 10
	}

	notes := ""
	if b, err := os.ReadFile(filepath.Join(StaticDir(), "apk-notes.txt")); err == nil {
		notes = truncateRunes(strings.TrimSpace(string(b)), 800)
	}
	hasLocal := apkHasLocal()
	mirror := ""
	if hasLocal {
		mirror = apkLocalURL()
	}

	heartbeat, steps := s.worker.snapshot()
	result := map[string]any{
		"initialized":          userCount > 0,
		"paired":               userCount == 2,
		"setup_token_required": strings.TrimSpace(os.Getenv("SETUP_TOKEN")) != "",
		"version":              cleanVersion(versionValue("LOVE_VERSION", releaseWeb, "dev")),
		"build":                versionValue("LOVE_BUILD", releaseBuild, "local"),
		"apk_version":          apkVersion(),
		"apk_url":              "/apk/download",
		"apk_mirror":           mirror,
		"apk_has_local":        hasLocal,
		"apk_url_direct":       apkGithubURL(),
		"apk_proxy":            strings.TrimSpace(os.Getenv("APK_PROXY_PREFIX")),
		"apk_notes":            notes,
		"last_backup":          isoOrNil(autoTS),
		"last_backup_manual":   isoOrNil(manualTS),
		"next_due":             isoOrNil(nextDue),
		"backup_retry_at":      isoOrNil(retryTS),
		"backup_age_hours":     ageHours,
		"started_at":           serviceStartedAt,
		"last_maintenance_at":  heartbeat,
		"pending_media":        pendingMedia,
	}
	if s.cfg.RunWorker {
		result["maintenance_steps"] = steps
	}
	return result, nil
}
