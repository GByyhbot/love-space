package service

import (
	"context"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	bubblePackRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,24}$`)
	bubbleFileRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,40}\.png$`)
)

func (s *Service) loadSpaceMap(ctx context.Context) (map[string]any, error) {
	raw, ok, err := s.store.GetSettingRaw(ctx, "space")
	if err != nil {
		return nil, err
	}
	if !ok || len(raw) == 0 {
		return map[string]any{}, nil
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		return map[string]any{}, nil
	}
	return m, nil
}

func resolveSpaceLocation(space map[string]any) *time.Location {
	tzName, _ := space["timezone"].(string)
	tzName = strings.TrimSpace(tzName)
	if tzName == "" {
		tzName = "Asia/Shanghai"
	}
	if loc, err := time.LoadLocation(tzName); err == nil {
		return loc
	}
	if tzName == "Asia/Shanghai" {
		return time.FixedZone("CST", 8*3600)
	}
	if loc, err := time.LoadLocation("Asia/Shanghai"); err == nil {
		return loc
	}
	return time.FixedZone("CST", 8*3600)
}

func (s *Service) isSettingTruthyString(ctx context.Context, key string) (bool, error) {
	raw, ok, err := s.store.GetSettingRaw(ctx, key)
	if err != nil {
		return false, err
	}
	if !ok || len(raw) == 0 {
		return false, nil
	}
	var val any
	if err := json.Unmarshal(raw, &val); err != nil {
		return strings.TrimSpace(string(raw)) != "", nil
	}
	return isTruthy(val), nil
}

// GetDashboard implements GET /api/dashboard.
func (s *Service) GetDashboard(ctx context.Context, user store.UserRow, now time.Time) (*model.DashboardResponse, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)

	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	rows, err := s.store.ListActiveRecords(ctx)
	if err != nil {
		return nil, err
	}

	byKind := make(map[string]int)
	monthCounts := make(map[string]int)
	moods := make(map[string]int)
	photoMIDs := make(map[string]struct{})
	visIDs := make([]string, 0, len(rows))
	wishesDone := 0

	for _, r := range rows {
		if !isVisibleRow(r, user.ID) {
			continue
		}
		var bodyMap map[string]any
		needDecode := len(otherPersonal) > 0 || r.Kind == "mood" || r.Kind == "post" || r.Kind == "wish"
		if needDecode {
			_, bm, derr := s.decodeBody(r.ID, r.Kind, r.Body)
			if derr != nil {
				return nil, derr
			}
			bodyMap = bm
			if len(otherPersonal) > 0 {
				if alb, _ := bodyMap["album"].(string); alb != "" {
					if _, hidden := otherPersonal[alb]; hidden {
						continue
					}
				}
			}
		}

		visIDs = append(visIDs, r.ID)
		byKind[r.Kind]++
		sec := int64(math.Floor(r.Created))
		mStr := time.Unix(sec, 0).In(loc).Format("2006-01")
		monthCounts[mStr]++

		switch r.Kind {
		case "mood":
			if emoji, _ := bodyMap["emoji"].(string); emoji != "" {
				moods[emoji]++
			}
		case "post":
			if mediaList, ok := bodyMap["media"].([]any); ok {
				for _, item := range mediaList {
					if mid, ok := item.(string); ok && mid != "" {
						photoMIDs[mid] = struct{}{}
					}
				}
			}
		case "wish":
			if isTruthy(bodyMap["done"]) {
				wishesDone++
			}
		}
	}

	monthKeys := make([]string, 0, len(monthCounts))
	for k := range monthCounts {
		monthKeys = append(monthKeys, k)
	}
	sort.Strings(monthKeys)
	if len(monthKeys) > 12 {
		monthKeys = monthKeys[len(monthKeys)-12:]
	}
	months := make([]model.DashboardMonth, 0, len(monthKeys))
	for _, k := range monthKeys {
		months = append(months, model.DashboardMonth{Month: k, Count: monthCounts[k]})
	}

	likes, comments, err := s.store.CountLikesAndComments(ctx, visIDs)
	if err != nil {
		return nil, err
	}

	var daysTogether *int
	if sinceRaw, _ := space["since"].(string); len(sinceRaw) >= 10 {
		sinceStr := sinceRaw[:10]
		if sinceDate, perr := time.Parse("2006-01-02", sinceStr); perr == nil {
			nowLocal := now.In(loc)
			todayUTC := time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, time.UTC)
			sinceUTC := time.Date(sinceDate.Year(), sinceDate.Month(), sinceDate.Day(), 0, 0, 0, 0, time.UTC)
			d := int(todayUTC.Sub(sinceUTC).Hours()/24) + 1
			if d < 0 {
				d = 0
			}
			daysTogether = &d
		}
	}

	return &model.DashboardResponse{
		Total:        len(visIDs),
		ByKind:       byKind,
		Months:       months,
		Moods:        moods,
		Likes:        likes,
		Comments:     comments,
		Photos:       len(photoMIDs),
		DaysTogether: daysTogether,
		WishesTotal:  byKind["wish"],
		WishesDone:   wishesDone,
	}, nil
}

// GetAlbumLockStatus implements GET /api/album-lock/status.
func (s *Service) GetAlbumLockStatus(ctx context.Context, user store.UserRow) (*model.AlbumLockStatusResponse, error) {
	sharedSet, err := s.isSettingTruthyString(ctx, "album_lock_shared_hash")
	if err != nil {
		return nil, err
	}
	personalSet, err := s.isSettingTruthyString(ctx, "album_lock_personal_hash_"+user.ID)
	if err != nil {
		return nil, err
	}
	return &model.AlbumLockStatusResponse{
		SharedConfigured:   sharedSet,
		PersonalConfigured: personalSet,
	}, nil
}

func (s *Service) visibleMediaSetForUser(ctx context.Context, user store.UserRow, candidateIDs []string) (map[string]bool, error) {
	visible := make(map[string]bool)

	// 1. Space cover & chat background media IDs
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	if cover, _ := space["cover"].(string); cover != "" {
		visible[cover] = true
	}
	if bg, _ := space["chat_bg_media"].(string); bg != "" {
		visible[bg] = true
	}
	if bgUsers, ok := space["chat_bg_users"].(map[string]any); ok {
		for _, v := range bgUsers {
			if vm, ok := v.(map[string]any); ok {
				if mid, _ := vm["media"].(string); mid != "" {
					visible[mid] = true
				}
			}
		}
	}

	// 2. pose_ai_media setting
	if rawPose, ok, err := s.store.GetSettingRaw(ctx, "pose_ai_media"); err == nil && ok && len(rawPose) > 0 {
		var ids []string
		if json.Unmarshal(rawPose, &ids) == nil {
			for _, id := range ids {
				if id != "" {
					visible[id] = true
				}
			}
		}
	} else if err != nil {
		return nil, err
	}

	// 3. User avatars
	avatars, err := s.store.ListUserAvatars(ctx)
	if err != nil {
		return nil, err
	}
	for id := range avatars {
		visible[id] = true
	}

	// 4. import_messages references (only check candidate IDs)
	impIDs, err := s.store.ListImportMessageMediaIDs(ctx, candidateIDs)
	if err != nil {
		return nil, err
	}
	for id := range impIDs {
		visible[id] = true
	}

	// 5. Visible non-deleted records (body.media + body.song.mid, including user's own private records)
	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	records, err := s.store.ListActiveRecords(ctx)
	if err != nil {
		return nil, err
	}
	for _, r := range records {
		if !isVisibleRow(r, user.ID) {
			continue
		}
		_, bm, derr := s.decodeBody(r.ID, r.Kind, r.Body)
		if derr != nil {
			return nil, derr
		}
		if len(otherPersonal) > 0 {
			if alb, _ := bm["album"].(string); alb != "" {
				if _, hidden := otherPersonal[alb]; hidden {
					continue
				}
			}
		}
		for _, mid := range extractMediaIDs(bm) {
			if mid != "" {
				visible[mid] = true
			}
		}
		if song, ok := bm["song"].(map[string]any); ok {
			if mid, _ := song["mid"].(string); mid != "" {
				visible[mid] = true
			}
		}
	}
	return visible, nil
}

// ListMediaImages implements GET /api/media/images.
func (s *Service) ListMediaImages(ctx context.Context, user store.UserRow, limit int) ([]model.MediaImageItem, error) {
	if limit < 1 {
		limit = 1
	} else if limit > 400 {
		limit = 400
	}
	rows, err := s.store.ListRecentMediaByMimePrefix(ctx, "image/%", limit*4)
	if err != nil {
		return nil, err
	}
	out := make([]model.MediaImageItem, 0)
	if len(rows) == 0 {
		return out, nil
	}
	needCheck := make([]string, 0, len(rows))
	for _, r := range rows {
		if r.Owner != user.ID {
			needCheck = append(needCheck, r.ID)
		}
	}
	var vis map[string]bool
	if len(needCheck) > 0 {
		vis, err = s.visibleMediaSetForUser(ctx, user, needCheck)
		if err != nil {
			return nil, err
		}
	}
	for _, r := range rows {
		if r.Owner == user.ID || vis[r.ID] {
			out = append(out, model.MediaImageItem{
				ID:      r.ID,
				Name:    r.Name,
				Created: model.JSONFloat(r.Created),
			})
			if len(out) >= limit {
				break
			}
		}
	}
	return out, nil
}

// ListMediaVideos implements GET /api/media/videos.
func (s *Service) ListMediaVideos(ctx context.Context, user store.UserRow, limit int) ([]model.MediaVideoItem, error) {
	if limit < 1 {
		limit = 1
	} else if limit > 200 {
		limit = 200
	}
	rows, err := s.store.ListRecentMediaByMimePrefix(ctx, "video/%", limit*4)
	if err != nil {
		return nil, err
	}
	out := make([]model.MediaVideoItem, 0)
	if len(rows) == 0 {
		return out, nil
	}
	needCheck := make([]string, 0, len(rows))
	for _, r := range rows {
		if r.Owner != user.ID {
			needCheck = append(needCheck, r.ID)
		}
	}
	var vis map[string]bool
	if len(needCheck) > 0 {
		vis, err = s.visibleMediaSetForUser(ctx, user, needCheck)
		if err != nil {
			return nil, err
		}
	}
	for _, r := range rows {
		if r.Owner == user.ID || vis[r.ID] {
			out = append(out, model.MediaVideoItem{
				ID:      r.ID,
				Name:    r.Name,
				Created: model.JSONFloat(r.Created),
				Status:  r.Status,
			})
			if len(out) >= limit {
				break
			}
		}
	}
	return out, nil
}

// ListBubbles implements GET /api/bubbles.
func (s *Service) ListBubbles(_ context.Context) (*model.BubbleListResponse, error) {
	root := filepath.Join(s.cfg.DataDir, "bubbles")
	info, err := os.Stat(root)
	if err != nil || !info.IsDir() {
		return &model.BubbleListResponse{Groups: []model.BubbleGroup{}}, nil
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return &model.BubbleListResponse{Groups: []model.BubbleGroup{}}, nil
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	groups := make([]model.BubbleGroup, 0)
	for _, entry := range entries {
		if !entry.IsDir() || !bubblePackRe.MatchString(entry.Name()) {
			continue
		}
		packDir := filepath.Join(root, entry.Name())
		files, err := os.ReadDir(packDir)
		if err != nil {
			continue
		}
		names := make([]string, 0)
		for _, f := range files {
			if f.IsDir() {
				continue
			}
			fn := f.Name()
			if !bubbleFileRe.MatchString(fn) || strings.HasSuffix(fn, "-r.png") {
				continue
			}
			names = append(names, fn)
		}
		if len(names) > 0 {
			sort.Strings(names)
			groups = append(groups, model.BubbleGroup{
				ID:    entry.Name(),
				Count: len(names),
				Items: names,
			})
		}
	}
	return &model.BubbleListResponse{Groups: groups}, nil
}

// ReadBubbleImage implements GET /api/bubbles/{pack}/{name}.
// Note: -r.png mirrored images are intentionally allowed here (matching Python).
func (s *Service) ReadBubbleImage(_ context.Context, pack, name string) ([]byte, error) {
	if !bubblePackRe.MatchString(pack) || !bubbleFileRe.MatchString(name) {
		return nil, errNotFound("没有这张气泡")
	}
	full := filepath.Join(s.cfg.DataDir, "bubbles", pack, name)
	fi, err := os.Lstat(full)
	if err != nil || !fi.Mode().IsRegular() {
		return nil, errNotFound("没有这张气泡")
	}
	data, err := os.ReadFile(full)
	if err != nil {
		return nil, errNotFound("没有这张气泡")
	}
	return data, nil
}
