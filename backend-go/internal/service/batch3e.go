package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
	_ "time/tzdata"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	poseAIHistoryMaxBytes = 256 * 1024
	chatBGDefaultDim      = 35
)

var (
	spaceThemes = map[string]bool{
		"rose": true, "peach": true, "lemon": true, "mint": true,
		"sky": true, "lavender": true, "cocoa": true,
	}
	chatBGPresets = map[string]bool{
		"sakura": true, "night": true, "cream": true, "mint": true, "stars": true,
	}
	hexColorRe    = regexp.MustCompile(`^#[0-9a-fA-F]{6}$`)
	spaceBubbleRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,24}/[A-Za-z0-9_-]{1,40}\.png$`)
)

// SpaceUpdateInput mirrors app/space_routes.py:Space.
type SpaceUpdateInput struct {
	Name           string
	Since          string
	Cover          string
	CoverPos       map[string]any
	HasCoverPos    bool
	Theme          string
	CustomColor    string
	Motion         bool
	Timezone       string
	ChatBG         *string
	ChatBGMedia    *string
	ChatBGDim      *int
	ChatBGUsers    map[string]any
	HasChatBGUsers bool
	ChatBGTarget   *string
	ChatBubble     *string
	ChatBubbleFg   *string
	ChatBubbleSwap *bool
}

func cleanCoverPos(raw map[string]any, hasRaw bool) map[string]float64 {
	if !hasRaw || raw == nil {
		return map[string]float64{"x": 50.0, "y": 50.0, "z": 1.0}
	}
	type spec struct {
		key        string
		lo, hi, df float64
	}
	out := make(map[string]float64, 3)
	for _, sp := range []spec{
		{"x", 0.0, 100.0, 50.0},
		{"y", 0.0, 100.0, 50.0},
		{"z", 1.0, 3.0, 1.0},
	} {
		val := sp.df
		if v, exists := raw[sp.key]; exists && v != nil {
			if f, ok := strictFiniteFloat(v); ok {
				val = f
			} else if s, ok := v.(string); ok {
				if pf, perr := toFiniteFloat(strings.TrimSpace(s)); perr == nil {
					val = pf
				}
			}
		}
		if math.IsNaN(val) || math.IsInf(val, 0) {
			val = sp.df
		}
		if val < sp.lo {
			val = sp.lo
		} else if val > sp.hi {
			val = sp.hi
		}
		out[sp.key] = math.RoundToEven(val*100) / 100
	}
	return out
}

func loadSpaceMapTx(ctx context.Context, conn *sql.Conn) (map[string]any, error) {
	var raw string
	err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='space'").Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return map[string]any{}, nil
	}
	if err != nil {
		return nil, err
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(raw), &m); err != nil || m == nil {
		return map[string]any{}, nil
	}
	return m, nil
}

func validateISOTimezone(tz string) bool {
	trimmed := strings.TrimSpace(tz)
	if trimmed == "" || trimmed != tz || trimmed == "Local" {
		return false
	}
	_, err := time.LoadLocation(trimmed)
	return err == nil
}

func mediaFileNames(row store.MediaFileRow) []string {
	seen := make(map[string]struct{}, 5)
	add := func(name string) {
		if name != "" {
			seen[name] = struct{}{}
		}
	}
	add(row.ID + row.Ext)
	add(row.Preview)
	add(row.ID + ".preview.jpg")
	add(row.ID + ".preview.mp4")
	add(row.ID + ".preview.m4a")
	out := make([]string, 0, len(seen))
	for name := range seen {
		out = append(out, name)
	}
	sort.Strings(out)
	return out
}

func legacyMediaPaths(dataDir, mime string, created float64, name string) []string {
	kind := "audio"
	if strings.HasPrefix(mime, "image/") {
		kind = "image"
	} else if strings.HasPrefix(mime, "video/") {
		kind = "video"
	}
	month := mediaMonthUTC(created)
	return []string{
		filepath.Join(dataDir, "media", kind, month, name),
		filepath.Join(dataDir, "media", name),
	}
}

func queryMediaFileRowTx(ctx context.Context, conn *sql.Conn, mid string) (*store.MediaFileRow, error) {
	var row store.MediaFileRow
	var preview, musicFile sql.NullString
	err := conn.QueryRowContext(
		ctx,
		"SELECT id, owner, name, mime, ext, preview, created, zone, music_file FROM media WHERE id=?",
		mid,
	).Scan(&row.ID, &row.Owner, &row.Name, &row.Mime, &row.Ext, &preview, &row.Created, &row.Zone, &musicFile)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		// Compatibility fallback for older schemas without music_file column.
		err = conn.QueryRowContext(
			ctx,
			"SELECT id, owner, name, mime, ext, preview, created, zone FROM media WHERE id=?",
			mid,
		).Scan(&row.ID, &row.Owner, &row.Name, &row.Mime, &row.Ext, &preview, &row.Created, &row.Zone)
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		if err != nil {
			return nil, err
		}
	}
	if preview.Valid {
		row.Preview = preview.String
	}
	if musicFile.Valid {
		row.MusicFile = musicFile.String
	}
	return &row, nil
}

func (s *Service) moveMediaFilesTx(ctx context.Context, conn *sql.Conn, mid, zone string) error {
	row, err := queryMediaFileRowTx(ctx, conn, mid)
	if err != nil || row == nil || row.Zone != "" {
		return err
	}
	target := mediaDirAt(s.cfg.DataDir, zone, row.Mime, row.Created)
	for _, name := range mediaFileNames(*row) {
		candidates := append(
			legacyMediaPaths(s.cfg.DataDir, row.Mime, row.Created, name),
			filepath.Join(s.cfg.DataDir, "media", "inbox", mediaMonthUTC(row.Created), name),
		)
		var src string
		for _, cand := range candidates {
			if isRegularNoSymlink(cand) {
				src = cand
				break
			}
		}
		if src == "" {
			continue
		}
		if zone == "music" && strings.HasPrefix(row.Mime, "audio/") && name == mid+row.Ext {
			// Skip music publication in Batch 3E (not triggered by space/pose-ai).
			continue
		}
		dst := filepath.Join(target, name)
		if _, statErr := os.Lstat(dst); statErr == nil {
			continue
		}
		if err := os.MkdirAll(target, 0o755); err != nil {
			return err
		}
		if err := os.Rename(src, dst); err != nil {
			return err
		}
	}
	_, err = conn.ExecContext(ctx, "UPDATE media SET zone=? WHERE id=? AND zone=''", zone, mid)
	return err
}

func (s *Service) markAttachedTx(ctx context.Context, conn *sql.Conn, mids []string, zone string) error {
	clean := make([]string, 0, len(mids))
	for _, m := range mids {
		if m != "" {
			clean = append(clean, m)
		}
	}
	if len(clean) == 0 {
		return nil
	}
	if zone != "" {
		for _, mid := range clean {
			if err := s.moveMediaFilesTx(ctx, conn, mid, zone); err != nil {
				return err
			}
		}
	}
	marks := make([]string, len(clean))
	args := make([]any, len(clean))
	for i, mid := range clean {
		marks[i] = "?"
		args[i] = mid
	}
	_, err := conn.ExecContext(
		ctx,
		"UPDATE media SET attached=1 WHERE id IN ("+strings.Join(marks, ",")+")",
		args...,
	)
	return err
}

func (s *Service) validateOwnedImageTx(ctx context.Context, conn *sql.Conn, mid, userID string) error {
	if mid == "" {
		return nil
	}
	var mime string
	err := conn.QueryRowContext(ctx, "SELECT mime FROM media WHERE id=? AND owner=?", mid, userID).Scan(&mime)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && !strings.HasPrefix(mime, "image/")) {
		return errValidation("请选择自己上传的照片")
	}
	if err != nil {
		return err
	}
	return s.markAttachedTx(ctx, conn, []string{mid}, "space")
}

func (s *Service) purgeMediaFilesTx(ctx context.Context, conn *sql.Conn, mid string) error {
	row, err := queryMediaFileRowTx(ctx, conn, mid)
	if err != nil || row == nil {
		return err
	}
	folder := mediaDirAt(s.cfg.DataDir, row.Zone, row.Mime, row.Created)
	if row.Zone == "music" && strings.HasPrefix(row.Mime, "audio/") {
		origName := row.ID + row.Ext
		orig := filepath.Join(folder, origName)
		if row.MusicFile != "" {
			name := row.MusicFile
			if filepath.Base(name) != name || strings.ContainsAny(name, `/\`) || name == "." || name == ".." {
				return errors.New("无效音乐路径")
			}
			orig = filepath.Join(folder, name)
		} else {
			old := filepath.Join(folder, mediaMonthUTC(row.Created), origName)
			if isRegularNoSymlink(old) {
				orig = old
			}
		}
		_ = os.Remove(orig)
		extras := map[string]struct{}{row.ID + ".preview.m4a": {}}
		if row.Preview != "" && filepath.Base(row.Preview) == row.Preview && !strings.Contains(row.Preview, `\`) {
			extras[row.Preview] = struct{}{}
		}
		for name := range extras {
			p := filepath.Join(folder, name)
			if p != orig {
				_ = os.Remove(p)
			}
		}
	} else {
		for _, name := range mediaFileNames(*row) {
			_ = os.Remove(filepath.Join(folder, name))
		}
	}
	_, err = conn.ExecContext(ctx, "DELETE FROM media WHERE id=?", mid)
	return err
}

func (s *Service) isMediaVisibleTx(ctx context.Context, conn *sql.Conn, row *store.MediaFileRow, userID string) (bool, error) {
	if row.Owner == userID {
		return true, nil
	}
	mid := row.ID
	_, otherPersonal, err := s.store.GetAlbumLockSetsConn(ctx, conn, userID)
	if err != nil {
		return false, err
	}

	recRows, err := conn.QueryContext(
		ctx,
		`SELECT r.id, r.kind, r.author, r.deleted, r.body FROM records r, json_each(r.body,'$.media') j
		 WHERE r.deleted IS NULL AND r.kind NOT IN ('diary','draft','surprise') AND j.value=?`,
		mid,
	)
	if err != nil {
		return false, err
	}
	found := false
	for recRows.Next() {
		var r store.RecordRow
		if err := recRows.Scan(&r.ID, &r.Kind, &r.Author, &r.Deleted, &r.Body); err != nil {
			_ = recRows.Close()
			return false, err
		}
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
		found = true
		break
	}
	if err := recRows.Close(); err != nil {
		return false, err
	}
	if found {
		return true, nil
	}

	songRows, err := conn.QueryContext(
		ctx,
		`SELECT r.id, r.kind, r.author, r.deleted, r.body FROM records r
		 WHERE r.deleted IS NULL AND r.kind NOT IN ('diary','draft','surprise')
		 AND json_extract(r.body,'$.song.mid')=?`,
		mid,
	)
	if err != nil {
		return false, err
	}
	for songRows.Next() {
		var r store.RecordRow
		if err := songRows.Scan(&r.ID, &r.Kind, &r.Author, &r.Deleted, &r.Body); err != nil {
			_ = songRows.Close()
			return false, err
		}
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
		found = true
		break
	}
	if err := songRows.Close(); err != nil {
		return false, err
	}
	if found {
		return true, nil
	}

	privRows, err := conn.QueryContext(
		ctx,
		"SELECT id, kind, body FROM records WHERE deleted IS NULL AND author=? AND kind IN ('diary','draft','surprise')",
		userID,
	)
	if err != nil {
		return false, err
	}
	type privItem struct{ id, kind, body string }
	var privs []privItem
	for privRows.Next() {
		var p privItem
		if err := privRows.Scan(&p.id, &p.kind, &p.body); err != nil {
			_ = privRows.Close()
			return false, err
		}
		privs = append(privs, p)
	}
	if err := privRows.Close(); err != nil {
		return false, err
	}
	for _, p := range privs {
		_, bodyMap, derr := s.decodeBody(p.id, p.kind, p.body)
		if derr != nil {
			continue
		}
		if slices.Contains(extractMediaIDs(bodyMap), mid) {
			return true, nil
		}
	}

	space, err := loadSpaceMapTx(ctx, conn)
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

	var one int
	if err := conn.QueryRowContext(ctx, "SELECT 1 FROM import_messages WHERE media_id=? LIMIT 1", mid).Scan(&one); err == nil {
		return true, nil
	}

	var rawPose string
	if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='pose_ai_media'").Scan(&rawPose); err == nil && strings.TrimSpace(rawPose) != "" {
		var ids []string
		if json.Unmarshal([]byte(rawPose), &ids) == nil && slices.Contains(ids, mid) {
			return true, nil
		}
	}

	if err := conn.QueryRowContext(ctx, "SELECT 1 FROM users WHERE avatar=? LIMIT 1", mid).Scan(&one); err == nil {
		return true, nil
	}
	return false, nil
}

// PutSpace implements PUT /api/space.
func (s *Service) PutSpace(ctx context.Context, user store.UserRow, in SpaceUpdateInput) error {
	if !validateISOTimezone(in.Timezone) {
		return errValidation("请检查日期、时区、主题和聊天背景")
	}
	if in.Since != "" {
		if len(in.Since) != 10 {
			return errValidation("相恋日期的格式不对")
		}
		if _, err := time.Parse("2006-01-02", in.Since); err != nil {
			return errValidation("相恋日期的格式不对")
		}
	}
	if !spaceThemes[in.Theme] && in.Theme != "custom" {
		return errValidation("未知的主题配色")
	}
	customColor := in.CustomColor
	if in.Theme == "custom" {
		if !hexColorRe.MatchString(customColor) {
			return errValidation("自定义颜色要是 #RRGGBB")
		}
	} else {
		customColor = ""
	}
	if in.ChatBG != nil && *in.ChatBG != "" && *in.ChatBG != "photo" && !chatBGPresets[*in.ChatBG] {
		return errValidation("聊天背景参数不正确")
	}
	if in.ChatBGDim != nil && (*in.ChatBGDim < 0 || *in.ChatBGDim > 80) {
		return errValidation("聊天背景的对比度超出范围")
	}
	if in.ChatBubble != nil && *in.ChatBubble != "" && !spaceBubbleRe.MatchString(*in.ChatBubble) {
		return errValidation("气泡皮肤的名字不对")
	}
	if in.ChatBubbleFg != nil && *in.ChatBubbleFg != "" && *in.ChatBubbleFg != "dark" && *in.ChatBubbleFg != "light" {
		return errValidation("气泡字色只能选深色或浅色")
	}

	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		old, err := loadSpaceMapTx(ctx, conn)
		if err != nil {
			return err
		}
		data := map[string]any{
			"name":         in.Name,
			"since":        in.Since,
			"cover":        in.Cover,
			"theme":        in.Theme,
			"custom_color": customColor,
			"motion":       in.Motion,
			"timezone":     in.Timezone,
		}
		if in.HasChatBGUsers {
			data["chat_bg_users"] = in.ChatBGUsers
		}

		oldBGUsers, _ := old["chat_bg_users"].(map[string]any)
		target := ""
		if in.ChatBGTarget != nil {
			target = *in.ChatBGTarget
		}
		if target != "" {
			var found int
			if err := conn.QueryRowContext(ctx, "SELECT 1 FROM users WHERE id=?", target).Scan(&found); errors.Is(err, sql.ErrNoRows) {
				return errValidation("找不到要设置背景的人")
			} else if err != nil {
				return err
			}
			bg := ""
			if in.ChatBG != nil {
				bg = *in.ChatBG
			}
			media := ""
			if in.ChatBGMedia != nil {
				media = *in.ChatBGMedia
			}
			dim := chatBGDefaultDim
			if in.ChatBGDim != nil {
				dim = *in.ChatBGDim
			}
			if (bg != "" && bg != "photo" && !chatBGPresets[bg]) || dim < 0 || dim > 80 {
				return errValidation("聊天背景参数不正确")
			}
			if bg != "photo" {
				media = ""
			} else if media == "" {
				return errValidation("请先选择一张照片作为聊天背景")
			} else {
				prevMedia := ""
				if entry, ok := oldBGUsers[target].(map[string]any); ok {
					prevMedia = stringOrEmpty(entry["media"])
				}
				if media != prevMedia {
					if err := s.validateOwnedImageTx(ctx, conn, media, user.ID); err != nil {
						return err
					}
				}
			}
			bgUsers := make(map[string]any, len(oldBGUsers)+1)
			for k, v := range oldBGUsers {
				bgUsers[k] = v
			}
			bgUsers[target] = map[string]any{"bg": bg, "media": media, "dim": dim}
			data["chat_bg_users"] = bgUsers

			oldChatBG := stringOrEmpty(old["chat_bg"])
			oldChatBGMedia := stringOrEmpty(old["chat_bg_media"])
			oldChatBGDim := chatBGDefaultDim
			if df, ok := strictFiniteFloat(old["chat_bg_dim"]); ok {
				oldChatBGDim = int(df)
			}
			data["chat_bg"] = oldChatBG
			data["chat_bg_media"] = oldChatBGMedia
			data["chat_bg_dim"] = oldChatBGDim
		} else {
			if in.ChatBG != nil {
				data["chat_bg"] = *in.ChatBG
			} else {
				data["chat_bg"] = stringOrEmpty(old["chat_bg"])
			}
			if in.ChatBGMedia != nil {
				data["chat_bg_media"] = *in.ChatBGMedia
			} else {
				data["chat_bg_media"] = stringOrEmpty(old["chat_bg_media"])
			}
			if in.ChatBGDim != nil {
				data["chat_bg_dim"] = *in.ChatBGDim
			} else if df, ok := strictFiniteFloat(old["chat_bg_dim"]); ok {
				data["chat_bg_dim"] = int(df)
			} else {
				data["chat_bg_dim"] = chatBGDefaultDim
			}
			if data["chat_bg"] != "photo" {
				data["chat_bg_media"] = ""
			} else if stringOrEmpty(data["chat_bg_media"]) == "" {
				return errValidation("请先选择一张照片作为聊天背景")
			} else if stringOrEmpty(data["chat_bg_media"]) != stringOrEmpty(old["chat_bg_media"]) {
				if err := s.validateOwnedImageTx(ctx, conn, stringOrEmpty(data["chat_bg_media"]), user.ID); err != nil {
					return err
				}
			}
		}

		if cur, has := data["chat_bg_users"]; !has || cur == nil {
			bgUsers := make(map[string]any, len(oldBGUsers))
			for k, v := range oldBGUsers {
				bgUsers[k] = v
			}
			data["chat_bg_users"] = bgUsers
		}
		if in.ChatBubble != nil {
			data["chat_bubble"] = *in.ChatBubble
		} else {
			data["chat_bubble"] = stringOrEmpty(old["chat_bubble"])
		}
		if in.ChatBubbleFg != nil {
			data["chat_bubble_fg"] = *in.ChatBubbleFg
		} else if fg := stringOrEmpty(old["chat_bubble_fg"]); fg != "" {
			data["chat_bubble_fg"] = fg
		} else {
			data["chat_bubble_fg"] = "dark"
		}
		if in.ChatBubbleSwap != nil {
			data["chat_bubble_swap"] = *in.ChatBubbleSwap
		} else if v, exists := old["chat_bubble_swap"]; exists {
			data["chat_bubble_swap"] = isTruthy(v)
		} else {
			data["chat_bubble_swap"] = true
		}

		if in.HasCoverPos && in.CoverPos != nil {
			data["cover_pos"] = cleanCoverPos(in.CoverPos, true)
		} else if oldPos, ok := old["cover_pos"].(map[string]any); ok {
			data["cover_pos"] = cleanCoverPos(oldPos, true)
		} else {
			data["cover_pos"] = cleanCoverPos(nil, false)
		}

		if in.Cover != stringOrEmpty(old["cover"]) {
			if err := s.validateOwnedImageTx(ctx, conn, in.Cover, user.ID); err != nil {
				return err
			}
		}

		encoded, err := marshalCompactNoEscape(data)
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(
			ctx,
			`INSERT INTO settings(key, value) VALUES ('space', ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			encoded,
		)
		return err
	})
}

// PutPoseAIHistory implements PUT /api/pose-ai/history.
func (s *Service) PutPoseAIHistory(ctx context.Context, user store.UserRow, rawItems []any, nowSec float64) (map[string]any, error) {
	items := cleanPoseAIHistory(rawItems)
	encodedItems, err := marshalCompactNoEscape(items)
	if err != nil {
		return nil, err
	}
	if len(encodedItems) > poseAIHistoryMaxBytes {
		return nil, errPayloadTooLarge("记录过大")
	}

	midSet := make(map[string]struct{})
	for _, it := range items {
		urlStr, _ := it["imageUrl"].(string)
		if strings.HasPrefix(urlStr, "/media/") {
			mid := strings.SplitN(urlStr[len("/media/"):], "?", 2)[0]
			if mid != "" {
				midSet[mid] = struct{}{}
			}
		}
	}
	mids := make([]string, 0, len(midSet))
	for mid := range midSet {
		mids = append(mids, mid)
	}
	sort.Strings(mids)

	var resp map[string]any
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		validMids := make([]string, 0, len(mids))
		for _, mid := range mids {
			mrow, err := queryMediaFileRowTx(ctx, conn, mid)
			if err != nil {
				return err
			}
			if mrow == nil {
				continue
			}
			if !strings.HasPrefix(mrow.Mime, "image/") {
				return errForbidden("包含无权访问的图片")
			}
			vis, err := s.isMediaVisibleTx(ctx, conn, mrow, user.ID)
			if err != nil {
				return err
			}
			if !vis {
				return errForbidden("包含无权访问的图片")
			}
			validMids = append(validMids, mid)
		}
		if len(validMids) > 0 {
			if err := s.markAttachedTx(ctx, conn, validMids, "space"); err != nil {
				return err
			}
		}
		mediaJSON, err := marshalCompactNoEscape(validMids)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO settings(key, value) VALUES ('pose_ai_media', ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			mediaJSON,
		); err != nil {
			return err
		}

		var existing string
		qerr := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='pose_ai_history'").Scan(&existing)
		if qerr == nil && strings.TrimSpace(existing) != "" {
			if pt, derr := s.keys.OpenPoseAI(strings.TrimSpace(existing)); derr == nil {
				var old map[string]any
				if json.Unmarshal(pt, &old) == nil && old != nil {
					oldClean := cleanPoseAIHistory(old["items"])
					oldJSON, e1 := marshalCompactNoEscape(oldClean)
					newJSON, e2 := marshalCompactNoEscape(items)
					if e1 == nil && e2 == nil && reflect.DeepEqual(jsonToAny(oldJSON), jsonToAny(newJSON)) {
						saved := any(0)
						if v, has := old["saved"]; has && v != nil {
							saved = v
						}
						resp = map[string]any{"ok": true, "saved": saved, "unchanged": true, "count": len(items)}
						return nil
					}
				}
			}
		} else if qerr != nil && !errors.Is(qerr, sql.ErrNoRows) {
			return qerr
		}

		saved := int64(nowSec * 1000)
		payload, err := marshalCompactNoEscape(map[string]any{"items": items, "saved": saved})
		if err != nil {
			return err
		}
		sealed, err := s.keys.SealPoseAI([]byte(payload))
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO settings(key, value) VALUES ('pose_ai_history', ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			sealed,
		); err != nil {
			return err
		}
		resp = map[string]any{"ok": true, "saved": saved, "count": len(items)}
		return nil
	})
	return resp, err
}

func jsonToAny(raw string) any {
	var v any
	_ = json.Unmarshal([]byte(raw), &v)
	return v
}

func (s *Service) bumpSharedStandalone(ctx context.Context) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		return store.BumpSharedTx(ctx, conn, false)
	})
}

func exactIntMatch(v any, target int) bool {
	if _, isBool := v.(bool); isBool {
		return false
	}
	f, ok := strictFiniteFloat(v)
	if !ok || math.Trunc(f) != f {
		return false
	}
	return int(f) == target
}

// DeleteRecord implements DELETE /api/records/{rid} and DELETE /api/trips/{rid}/revisions/{revision}.
func (s *Service) DeleteRecord(ctx context.Context, user store.UserRow, rid string, tripRevision *int, nowSec float64) error {
	if tripRevision == nil {
		found, err := s.store.SoftDeletePeriodRecord(ctx, rid, nowSec)
		if err != nil {
			return err
		}
		if found {
			return s.bumpSharedStandalone(ctx)
		}
	}

	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, true)
		if err != nil {
			return err
		}
		if tripRevision != nil {
			if row.Kind != "trip" {
				return errNotFound("旅记不存在")
			}
			_, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
			if err != nil {
				return err
			}
			if *tripRevision < 1 || !exactIntMatch(bodyMap["revision"], *tripRevision) {
				return &DomainError{Status: 409, Detail: "对方或其他设备已更新旅记，请刷新核对后再删除"}
			}
		}
		if row.Kind == "music" && row.Author != user.ID {
			return errForbidden("只有添加者可以删除歌曲")
		}
		if _, err := conn.ExecContext(ctx, "UPDATE records SET deleted=?, updated=? WHERE id=?", nowSec, nowSec, rid); err != nil {
			return err
		}
		if row.Kind == "album" {
			_, albumBody, err := s.decodeBody(row.ID, row.Kind, row.Body)
			if err != nil {
				return err
			}
			isPersonal := stringOrEmpty(albumBody["lock_mode"]) == "personal"
			rows, err := conn.QueryContext(
				ctx,
				"SELECT id, kind, body FROM records WHERE deleted IS NULL AND kind NOT IN ('diary','draft','surprise')",
			)
			if err != nil {
				return err
			}
			type recLite struct{ id, kind, body string }
			var items []recLite
			for rows.Next() {
				var it recLite
				if err := rows.Scan(&it.id, &it.kind, &it.body); err != nil {
					_ = rows.Close()
					return err
				}
				items = append(items, it)
			}
			if err := rows.Close(); err != nil {
				return err
			}
			for _, it := range items {
				var data map[string]any
				if json.Unmarshal([]byte(it.body), &data) != nil || data == nil {
					continue
				}
				if stringOrEmpty(data["album"]) != rid {
					continue
				}
				if isPersonal {
					if _, err := conn.ExecContext(ctx, "UPDATE records SET deleted=?, updated=? WHERE id=?", nowSec, nowSec, it.id); err != nil {
						return err
					}
				} else {
					data["album"] = ""
					encoded, err := marshalCompactNoEscape(data)
					if err != nil {
						return err
					}
					if _, err := conn.ExecContext(ctx, "UPDATE records SET body=? WHERE id=?", encoded, it.id); err != nil {
						return err
					}
				}
			}
		}
		return nil
	})
}

// RestoreRecord implements POST /api/records/{rid}/restore.
func (s *Service) RestoreRecord(ctx context.Context, user store.UserRow, rid string, nowSec float64) error {
	found, forbidden, err := s.store.RestorePeriodRecord(ctx, rid, user.ID, nowSec)
	if err != nil {
		return err
	}
	if found {
		if forbidden {
			return errNotFound("记录不存在")
		}
		return s.bumpSharedStandalone(ctx)
	}

	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := store.GetRecordTx(ctx, conn, rid)
		if err != nil {
			return err
		}
		if row == nil || row.Author != user.ID {
			return errNotFound("记录不存在")
		}
		if row.Kind == "post" && row.Deleted.Valid {
			_, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
			if err != nil {
				return err
			}
			if albumID := stringOrEmpty(bodyMap["album"]); albumID != "" {
				var parentBodyStr string
				var parentDeleted sql.NullFloat64
				qerr := conn.QueryRowContext(
					ctx,
					"SELECT body, deleted FROM records WHERE kind='album' AND id=?",
					albumID,
				).Scan(&parentBodyStr, &parentDeleted)
				if errors.Is(qerr, sql.ErrNoRows) {
					return &DomainError{Status: 409, Detail: "原相册不存在，无法确认隐私设置，已保留在回收站"}
				}
				if qerr != nil {
					return qerr
				}
				if parentDeleted.Valid {
					var parentBody map[string]any
					if json.Unmarshal([]byte(parentBodyStr), &parentBody) == nil && stringOrEmpty(parentBody["lock_mode"]) == "personal" {
						return &DomainError{Status: 409, Detail: "请先恢复个人私密相册，再恢复其中的内容"}
					}
				}
			}
		}
		_, err = conn.ExecContext(ctx, "UPDATE records SET deleted=NULL, updated=? WHERE id=?", nowSec, rid)
		return err
	})
}

func (s *Service) findSharedMidsExcludingTx(ctx context.Context, conn *sql.Conn, rid string, mids map[string]struct{}) (map[string]struct{}, error) {
	shared := make(map[string]struct{})
	if len(mids) == 0 {
		return shared, nil
	}
	checkBody := func(body map[string]any) {
		for _, m := range extractMediaIDs(body) {
			if _, ok := mids[m]; ok {
				shared[m] = struct{}{}
			}
		}
		if song, ok := body["song"].(map[string]any); ok {
			if sm := stringOrEmpty(song["mid"]); sm != "" {
				if _, ok := mids[sm]; ok {
					shared[sm] = struct{}{}
				}
			}
		}
	}

	rows, err := conn.QueryContext(ctx, "SELECT id, body FROM records WHERE kind NOT IN ('diary','draft','surprise') AND id!=?", rid)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var oid, bodyStr string
		if err := rows.Scan(&oid, &bodyStr); err != nil {
			_ = rows.Close()
			return nil, err
		}
		var body map[string]any
		if json.Unmarshal([]byte(bodyStr), &body) == nil && body != nil {
			checkBody(body)
		}
		if len(shared) == len(mids) {
			_ = rows.Close()
			return shared, nil
		}
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}

	privRows, err := conn.QueryContext(ctx, "SELECT id, kind, body FROM records WHERE kind IN ('diary','draft','surprise') AND id!=?", rid)
	if err != nil {
		return nil, err
	}
	type privItem struct{ id, kind, body string }
	var privs []privItem
	for privRows.Next() {
		var p privItem
		if err := privRows.Scan(&p.id, &p.kind, &p.body); err != nil {
			_ = privRows.Close()
			return nil, err
		}
		privs = append(privs, p)
	}
	if err := privRows.Close(); err != nil {
		return nil, err
	}
	for _, p := range privs {
		_, bodyMap, derr := s.decodeBody(p.id, p.kind, p.body)
		if derr != nil {
			continue
		}
		checkBody(bodyMap)
		if len(shared) == len(mids) {
			return shared, nil
		}
	}

	space, err := loadSpaceMapTx(ctx, conn)
	if err != nil {
		return nil, err
	}
	checkSettingMid := func(mid string) {
		if mid == "" {
			return
		}
		if _, ok := mids[mid]; ok {
			shared[mid] = struct{}{}
		}
	}
	checkSettingMid(stringOrEmpty(space["cover"]))
	checkSettingMid(stringOrEmpty(space["chat_bg_media"]))
	if bgUsers, ok := space["chat_bg_users"].(map[string]any); ok {
		for _, entry := range bgUsers {
			if m, ok := entry.(map[string]any); ok {
				checkSettingMid(stringOrEmpty(m["media"]))
			}
		}
	}
	var rawPose string
	if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='pose_ai_media'").Scan(&rawPose); err == nil && strings.TrimSpace(rawPose) != "" {
		var ids []string
		if json.Unmarshal([]byte(rawPose), &ids) == nil {
			for _, id := range ids {
				checkSettingMid(id)
			}
		}
	}

	remaining := func() []any {
		out := make([]any, 0, len(mids))
		for m := range mids {
			if _, ok := shared[m]; !ok {
				out = append(out, m)
			}
		}
		return out
	}

	if rem := remaining(); len(rem) > 0 {
		marks := strings.TrimSuffix(strings.Repeat("?,", len(rem)), ",")
		arows, err := conn.QueryContext(ctx, "SELECT avatar FROM users WHERE avatar IN ("+marks+")", rem...)
		if err != nil {
			return nil, err
		}
		for arows.Next() {
			var av string
			if err := arows.Scan(&av); err != nil {
				_ = arows.Close()
				return nil, err
			}
			shared[av] = struct{}{}
		}
		if err := arows.Close(); err != nil {
			return nil, err
		}
	}

	if rem := remaining(); len(rem) > 0 {
		marks := strings.TrimSuffix(strings.Repeat("?,", len(rem)), ",")
		irows, err := conn.QueryContext(ctx, "SELECT media_id FROM import_messages WHERE media_id IN ("+marks+")", rem...)
		if err == nil {
			for irows.Next() {
				var im string
				if err := irows.Scan(&im); err != nil {
					_ = irows.Close()
					return nil, err
				}
				shared[im] = struct{}{}
			}
			_ = irows.Close()
		}
	}

	return shared, nil
}

// PurgeRecord implements POST /api/records/{rid}/purge.
func (s *Service) PurgeRecord(ctx context.Context, user store.UserRow, rid string) error {
	found, allowed, err := s.store.PurgePeriodRecord(ctx, rid, user.ID)
	if err != nil {
		return err
	}
	if found {
		if !allowed {
			return errNotFound("记录不存在")
		}
		return nil
	}

	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := store.GetRecordTx(ctx, conn, rid)
		if err != nil {
			return err
		}
		if row == nil || row.Author != user.ID || !row.Deleted.Valid {
			return errNotFound("记录不存在")
		}
		_, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
		if err != nil {
			return err
		}
		if row.Kind == "album" && stringOrEmpty(bodyMap["lock_mode"]) == "personal" {
			var one int
			qerr := conn.QueryRowContext(
				ctx,
				"SELECT 1 FROM records WHERE kind='post' AND json_extract(body, '$.album')=? LIMIT 1",
				rid,
			).Scan(&one)
			if qerr == nil {
				return &DomainError{Status: 409, Detail: "私密相册仍有关联内容，请先恢复相册或处理回收站中的内容"}
			}
			if !errors.Is(qerr, sql.ErrNoRows) {
				return qerr
			}
		}

		own := make(map[string]struct{})
		for _, mid := range extractMediaIDs(bodyMap) {
			if mid != "" {
				own[mid] = struct{}{}
			}
		}
		shared, err := s.findSharedMidsExcludingTx(ctx, conn, rid, own)
		if err != nil {
			return err
		}
		for mid := range own {
			if _, isShared := shared[mid]; isShared {
				continue
			}
			if err := s.purgeMediaFilesTx(ctx, conn, mid); err != nil {
				return err
			}
		}
		_, err = conn.ExecContext(ctx, "DELETE FROM records WHERE id=?", rid)
		return err
	})
}
