package service

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	mediaZones = map[string]bool{
		"chat": true, "timeline": true, "album": true, "music": true,
		"private": true, "space": true, "inbox": true,
	}
	mediaTypedZones = map[string]bool{
		"chat": true, "timeline": true, "album": true, "private": true,
	}
	poseAIHistoryFields = []string{"id", "createdAt", "provider", "model", "prompt", "recipeSummary"}
)

// MediaFileResult holds the authorized local file path and HTTP metadata for GET /media/{mid}.
type MediaFileResult struct {
	Path     string
	MimeType string
	Filename string
	Download bool
}

func (s *Service) isMediaVisible(ctx context.Context, row *store.MediaFileRow, userID string) (bool, error) {
	if row.Owner == userID {
		return true, nil
	}
	mid := row.ID

	// 1. Non-private record references (matching app/db.py:media_in_visible_record).
	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, userID)
	if err != nil {
		return false, err
	}
	recRows, err := s.store.ListNonPrivateRecordsForMedia(ctx, mid)
	if err != nil {
		return false, err
	}
	for _, r := range recRows {
		if !isVisibleRow(r, userID) {
			continue
		}
		if r.Kind == "post" && len(otherPersonal) > 0 {
			var body map[string]any
			if json.Unmarshal([]byte(r.Body), &body) == nil && body != nil {
				if alb, _ := body["album"].(string); alb != "" {
					if _, hidden := otherPersonal[alb]; hidden {
						continue
					}
				}
			}
		}
		return true, nil
	}

	// 2. User's own private records (decrypted on demand).
	privRows, err := s.store.ListUserPrivateRecords(ctx, userID)
	if err != nil {
		return false, err
	}
	for _, r := range privRows {
		_, bodyMap, err := s.decodeBody(r.ID, r.Kind, r.Body)
		if err != nil {
			continue
		}
		if slices.Contains(extractMediaIDs(bodyMap), mid) {
			return true, nil
		}
	}

	// 3. Space cover and chat backgrounds (shared + per-user).
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return false, err
	}
	if stringOrEmpty(space["cover"]) == mid || stringOrEmpty(space["chat_bg_media"]) == mid {
		return true, nil
	}
	if bgUsers, ok := space["chat_bg_users"].(map[string]any); ok {
		for _, entry := range bgUsers {
			if m, ok := entry.(map[string]any); ok && stringOrEmpty(m["media"]) == mid {
				return true, nil
			}
		}
	}

	// 4. Shared imported chat messages.
	if inImp, err := s.store.MediaInImportMessages(ctx, mid); err != nil {
		return false, err
	} else if inImp {
		return true, nil
	}

	// 5. Shared pose-ai generated media IDs.
	if rawPose, ok, err := s.store.GetSettingRaw(ctx, "pose_ai_media"); err != nil {
		return false, err
	} else if ok && strings.TrimSpace(string(rawPose)) != "" {
		var ids []string
		if json.Unmarshal(rawPose, &ids) == nil && slices.Contains(ids, mid) {
			return true, nil
		}
	}

	// 6. Any user's avatar.
	if isAv, err := s.store.MediaIsUserAvatar(ctx, mid); err != nil {
		return false, err
	} else if isAv {
		return true, nil
	}

	return false, nil
}

func mediaMonthUTC(created float64) string {
	return time.Unix(int64(created), 0).UTC().Format("2006-01")
}

func mediaDirAt(dataDir, zone, mime string, created float64) string {
	z := zone
	if !mediaZones[z] {
		z = "inbox"
	}
	folder := filepath.Join(dataDir, "media", z)
	if z == "music" && strings.HasPrefix(mime, "audio/") {
		return folder
	}
	month := mediaMonthUTC(created)
	if mediaTypedZones[z] {
		kind := "voice"
		if strings.HasPrefix(mime, "image/") {
			kind = "image"
		} else if strings.HasPrefix(mime, "video/") {
			kind = "video"
		}
		return filepath.Join(folder, kind, month)
	}
	return filepath.Join(folder, month)
}

func isRegularNoSymlink(path string) bool {
	info, err := os.Lstat(path)
	if err != nil {
		return false
	}
	return info.Mode().IsRegular()
}

// ResolveMediaFile implements authorization and path resolution for GET /media/{mid}.
func (s *Service) ResolveMediaFile(ctx context.Context, user store.UserRow, mid string, preview, poster, download bool) (*MediaFileResult, error) {
	row, err := s.store.GetMediaByID(ctx, mid)
	if err != nil {
		return nil, err
	}
	if row == nil {
		return nil, errNotFound("附件不存在")
	}
	vis, err := s.isMediaVisible(ctx, row, user.ID)
	if err != nil {
		return nil, err
	}
	if !vis {
		return nil, errNotFound("附件不存在")
	}

	var filename string
	if poster {
		filename = mid + ".preview.jpg"
	} else if preview && row.Preview != "" {
		filename = row.Preview
	} else {
		filename = mid + row.Ext
	}

	folder := mediaDirAt(s.cfg.DataDir, row.Zone, row.Mime, row.Created)
	var targetPath string
	if filename == mid+row.Ext && row.Zone == "music" && strings.HasPrefix(row.Mime, "audio/") {
		if row.MusicFile != "" {
			name := row.MusicFile
			if filepath.Base(name) != name || strings.ContainsAny(name, `/\`) || name == "." || name == ".." {
				return nil, errNotFound("附件文件不存在，请检查存储")
			}
			targetPath = filepath.Join(folder, name)
		} else {
			old := filepath.Join(folder, mediaMonthUTC(row.Created), filename)
			if isRegularNoSymlink(old) {
				targetPath = old
			} else {
				targetPath = filepath.Join(folder, filename)
			}
		}
	} else {
		targetPath = filepath.Join(folder, filename)
	}

	if !isRegularNoSymlink(targetPath) {
		return nil, errNotFound("附件文件不存在，请检查存储")
	}

	mimeType := row.Mime
	switch {
	case strings.HasSuffix(filename, ".preview.jpg"):
		mimeType = "image/jpeg"
	case strings.HasSuffix(filename, ".preview.mp4"):
		mimeType = "video/mp4"
	case strings.HasSuffix(filename, ".preview.m4a"):
		mimeType = "audio/mp4"
	}

	return &MediaFileResult{
		Path:     targetPath,
		MimeType: mimeType,
		Filename: row.Name,
		Download: download,
	}, nil
}

// GetPoseAIConfig implements GET /api/pose-ai/config.
func (s *Service) GetPoseAIConfig(ctx context.Context) (map[string]any, error) {
	raw, ok, err := s.store.GetSettingRaw(ctx, "pose_ai_config")
	if err != nil {
		return nil, err
	}
	if !ok || strings.TrimSpace(string(raw)) == "" {
		return map[string]any{"config": nil, "saved": 0}, nil
	}
	// settings table stores JSON-encoded strings or raw Fernet token string depending on writer.
	token := strings.TrimSpace(string(raw))
	var unwrapped string
	if json.Unmarshal([]byte(token), &unwrapped) == nil {
		token = unwrapped
	}
	pt, err := s.keys.OpenPoseAI(token)
	if err != nil {
		return map[string]any{"config": nil, "saved": 0}, nil
	}
	var stored map[string]any
	if err := json.Unmarshal(pt, &stored); err != nil || stored == nil {
		return map[string]any{"config": nil, "saved": 0}, nil
	}
	saved := any(0)
	if v, has := stored["saved"]; has && v != nil {
		saved = v
	}
	return map[string]any{
		"config": stored["config"],
		"saved":  saved,
	}, nil
}

func truncateRunes(s string, maxLen int) string {
	r := []rune(s)
	if len(r) > maxLen {
		return string(r[:maxLen])
	}
	return s
}

func cleanPoseAIHistory(raw any) []map[string]any {
	arr, ok := raw.([]any)
	if !ok {
		return []map[string]any{}
	}
	out := make([]map[string]any, 0, len(arr))
	for _, it := range arr {
		m, ok := it.(map[string]any)
		if !ok || m == nil {
			continue
		}
		row := make(map[string]any)
		for _, key := range poseAIHistoryFields {
			val, exists := m[key]
			if !exists || val == nil {
				continue
			}
			switch v := val.(type) {
			case string:
				if key != "createdAt" {
					limit := 2000
					if key == "prompt" {
						limit = 4000
					}
					row[key] = truncateRunes(v, limit)
				}
			case float64:
				row[key] = v
			case int:
				row[key] = v
			case int64:
				row[key] = v
			}
		}
		if !isTruthy(row["id"]) && !isTruthy(row["createdAt"]) {
			continue
		}
		if img, ok := m["imageUrl"].(string); ok && img != "" && !strings.HasPrefix(img, "data:") {
			row["imageUrl"] = truncateRunes(img, 1000)
		}
		out = append(out, row)
		if len(out) >= 30 {
			break
		}
	}
	return out
}

// GetPoseAIHistory implements GET /api/pose-ai/history.
func (s *Service) GetPoseAIHistory(ctx context.Context) (map[string]any, error) {
	raw, ok, err := s.store.GetSettingRaw(ctx, "pose_ai_history")
	if err != nil {
		return nil, err
	}
	if !ok || strings.TrimSpace(string(raw)) == "" {
		return map[string]any{"items": []map[string]any{}, "saved": 0}, nil
	}
	token := strings.TrimSpace(string(raw))
	var unwrapped string
	if json.Unmarshal([]byte(token), &unwrapped) == nil {
		token = unwrapped
	}
	pt, err := s.keys.OpenPoseAI(token)
	if err != nil {
		return map[string]any{"items": []map[string]any{}, "saved": 0}, nil
	}
	var stored map[string]any
	if err := json.Unmarshal(pt, &stored); err != nil || stored == nil {
		return map[string]any{"items": []map[string]any{}, "saved": 0}, nil
	}
	saved := any(0)
	if v, has := stored["saved"]; has && v != nil {
		saved = v
	}
	return map[string]any{
		"items": cleanPoseAIHistory(stored["items"]),
		"saved": saved,
	}, nil
}
