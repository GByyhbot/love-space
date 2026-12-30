package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	profileBubbleSkinRe = regexp.MustCompile(`^([A-Za-z0-9_-]{1,24})/([A-Za-z0-9_-]{1,40})\.png$`)
	resumePartRe        = regexp.MustCompile(`^resume-([0-9a-f]{64})\.part$`)

	channelKinds = map[string]bool{
		"smtp": true, "bark": true, "serverchan": true, "pushplus": true,
		"wecom": true, "webhook": true, "telegram": true, "dingtalk": true,
		"feishu": true, "ntfy": true,
	}
	channelEvents = map[string]bool{
		"chat": true, "comment": true, "note": true, "activity": true,
		"anniversary": true, "wish": true, "surprise": true, "habit": true,
		"backup": true, "storage": true, "system": true, "period": true,
		"peer_alert": true,
	}
	channelRequiredFields = map[string][]string{
		"smtp":       {"host", "port", "username", "password", "from", "to"},
		"bark":       {"key"},
		"serverchan": {"key"},
		"pushplus":   {"token"},
		"wecom":      {"url"},
		"webhook":    {"url"},
		"telegram":   {"token", "chat_id"},
		"dingtalk":   {"token", "secret"},
		"feishu":     {"token", "secret"},
		"ntfy":       {"host", "topic"},
	}
)

// ProfileUpdateInput mirrors app/space_routes.py:Profile.
type ProfileUpdateInput struct {
	Name        string
	Avatar      string
	OldPassword string
	NewPassword string
	BubbleSkin  *string
	BubbleFg    *string
	BubbleSwap  *bool
}

// ChannelCreateInput mirrors app/channel_routes.py:ChannelInput.
type ChannelCreateInput struct {
	Kind       string
	Name       string
	Config     map[string]any
	Events     []string
	Enabled    bool
	QuietStart int
	QuietEnd   int
	Interval   int
}

func errTooManyRequests(msg string) error { return &DomainError{Status: 429, Detail: msg} }

func (s *Service) rateLimitOrError(ctx context.Context, action, clientIP string, limit int, windowSec, nowSec float64) error {
	blocked, err := s.store.CheckRateLimit(ctx, action, clientIP, limit, windowSec, nowSec)
	if err != nil {
		return err
	}
	if blocked {
		mins := int(windowSec) / 60
		if mins < 1 {
			mins = 1
		}
		return errTooManyRequests(fmt.Sprintf("尝试过于频繁，请 %d 分钟后再试", mins))
	}
	return nil
}

func (s *Service) validateBubbleSkinExists(skin string) error {
	m := profileBubbleSkinRe.FindStringSubmatch(skin)
	if m == nil || strings.HasSuffix(m[2]+".png", "-r.png") {
		return errValidation("没有这张气泡")
	}
	path := filepath.Join(s.cfg.DataDir, "bubbles", m[1], m[2]+".png")
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return errValidation("没有这张气泡")
	}
	return nil
}

// PutProfile implements PUT /api/profile.
func (s *Service) PutProfile(ctx context.Context, user store.UserRow, in ProfileUpdateInput) (bool, error) {
	loginRequired := in.NewPassword != ""
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if err := s.validateOwnedImageTx(ctx, conn, in.Avatar, user.ID); err != nil {
			return err
		}
		if in.BubbleSkin != nil && *in.BubbleSkin != "" {
			if err := s.validateBubbleSkinExists(*in.BubbleSkin); err != nil {
				return err
			}
		}
		if in.BubbleFg != nil && *in.BubbleFg != "" && *in.BubbleFg != "dark" && *in.BubbleFg != "light" {
			return errValidation("字色只能是深色或浅色")
		}
		if in.BubbleSkin != nil && *in.BubbleSkin == "" {
			if _, err := conn.ExecContext(
				ctx,
				"UPDATE users SET name=?, avatar=?, bubble_skin='', bubble_fg='', bubble_swap=NULL WHERE id=?",
				in.Name, in.Avatar, user.ID,
			); err != nil {
				return err
			}
		} else {
			var skinArg, fgArg, swapArg any
			if in.BubbleSkin != nil {
				skinArg = *in.BubbleSkin
			}
			if in.BubbleFg != nil {
				fgArg = *in.BubbleFg
			}
			if in.BubbleSwap != nil {
				if *in.BubbleSwap {
					swapArg = 1
				} else {
					swapArg = 0
				}
			}
			if _, err := conn.ExecContext(
				ctx,
				`UPDATE users SET name=?, avatar=?,
				 bubble_skin=COALESCE(?, bubble_skin),
				 bubble_fg=COALESCE(?, bubble_fg),
				 bubble_swap=COALESCE(?, bubble_swap) WHERE id=?`,
				in.Name, in.Avatar, skinArg, fgArg, swapArg, user.ID,
			); err != nil {
				return err
			}
		}
		if in.NewPassword != "" {
			var curHash string
			if err := conn.QueryRowContext(ctx, "SELECT password FROM users WHERE id=?", user.ID).Scan(&curHash); err != nil {
				return err
			}
			if !crypto.PasswordOK(in.OldPassword, curHash) {
				return errForbidden("原密码不正确")
			}
			newHash, err := crypto.PasswordHash(in.NewPassword, 10)
			if err != nil {
				return errValidation(err.Error())
			}
			if _, err := conn.ExecContext(ctx, "UPDATE users SET password=? WHERE id=?", newHash, user.ID); err != nil {
				return err
			}
			if _, err := conn.ExecContext(ctx, "DELETE FROM sessions WHERE user_id=?", user.ID); err != nil {
				return err
			}
		}
		return nil
	})
	return loginRequired, err
}

func albumLockSettingKey(scope, userID string) (string, error) {
	switch strings.ToLower(strings.TrimSpace(scope)) {
	case "shared":
		return "album_lock_shared_hash", nil
	case "personal":
		return "album_lock_personal_hash_" + userID, nil
	default:
		return "", errValidation("加密作用域只支持 shared 或 personal")
	}
}

func decodeSettingString(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	var s string
	if json.Unmarshal([]byte(trimmed), &s) == nil {
		return s
	}
	return trimmed
}

// SetAlbumLockPassword implements POST /api/album-lock/password.
func (s *Service) SetAlbumLockPassword(ctx context.Context, user store.UserRow, clientIP, scope, password, oldPassword string, nowSec float64) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "album-lock-pwd:"+user.ID, clientIP, 20, 300, nowSec); err != nil {
		return nil, err
	}
	key, err := albumLockSettingKey(scope, user.ID)
	if err != nil {
		return nil, err
	}
	pwLen := len([]rune(password))
	if pwLen < 4 || pwLen > 32 {
		return nil, errValidation("密码长度需在 4 到 32 位之间")
	}
	var resp map[string]any
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var existingRaw string
		qerr := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", key).Scan(&existingRaw)
		if qerr == nil {
			existing := decodeSettingString(existingRaw)
			if existing != "" && (oldPassword == "" || !crypto.AlbumLockVerify(oldPassword, existing)) {
				return errForbidden("原密码不正确")
			}
		} else if !errors.Is(qerr, sql.ErrNoRows) {
			return qerr
		}
		hashed, err := crypto.AlbumLockHash(password)
		if err != nil {
			return err
		}
		encoded, err := marshalCompactNoEscape(hashed)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO settings(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
			key, encoded,
		); err != nil {
			return err
		}
		checkConfigured := func(k string) bool {
			var v string
			if conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", k).Scan(&v) != nil {
				return false
			}
			return decodeSettingString(v) != ""
		}
		resp = map[string]any{
			"ok":                  true,
			"shared_configured":   checkConfigured("album_lock_shared_hash"),
			"personal_configured": checkConfigured("album_lock_personal_hash_" + user.ID),
		}
		return nil
	})
	return resp, err
}

// VerifyAlbumLockPassword implements POST /api/album-lock/verify.
func (s *Service) VerifyAlbumLockPassword(ctx context.Context, user store.UserRow, clientIP, scope, password string, nowSec float64) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "album-lock-verify:"+user.ID, clientIP, 20, 300, nowSec); err != nil {
		return nil, err
	}
	key, err := albumLockSettingKey(scope, user.ID)
	if err != nil {
		return nil, err
	}
	raw, ok, err := s.store.GetSettingRaw(ctx, key)
	if err != nil {
		return nil, err
	}
	existing := ""
	if ok {
		existing = decodeSettingString(string(raw))
	}
	if existing == "" {
		return nil, errValidation("尚未设置加密密码")
	}
	if password == "" || !crypto.AlbumLockVerify(password, existing) {
		return map[string]any{"ok": false, "detail": "密码不正确"}, nil
	}
	return map[string]any{"ok": true}, nil
}

func emptyRelatedData() *store.RelatedData {
	return &store.RelatedData{
		Likes:    map[string][]string{},
		Comments: map[string][]model.Comment{},
		Answers:  map[string][]model.Answer{},
		Checks:   map[string][]model.Check{},
		Media:    map[string]model.MediaSummary{},
	}
}

// CreatePersonalWish implements POST /api/personal-wishes.
func (s *Service) CreatePersonalWish(ctx context.Context, user store.UserRow, title, content, password, clientID string, nowSec float64) (*model.RecordResponse, error) {
	trimTitle := strings.TrimSpace(title)
	trimContent := strings.TrimSpace(content)
	if trimTitle == "" || trimContent == "" || strings.TrimSpace(password) == "" {
		return nil, errValidation("请填写心愿名称、具体内容和独立密码")
	}

	var out *model.RecordResponse
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if clientID != "" {
			var existing store.RecordRow
			qerr := conn.QueryRowContext(
				ctx,
				`SELECT id, kind, author, body, created, updated, deleted, published, client_id
				 FROM records WHERE author=? AND client_id=?`,
				user.ID, clientID,
			).Scan(&existing.ID, &existing.Kind, &existing.Author, &existing.Body, &existing.Created, &existing.Updated, &existing.Deleted, &existing.Published, &existing.ClientID)
			if qerr == nil {
				if existing.Kind != "personal_wish" {
					return errConflict("请求标识已被其他记录使用，请重新提交")
				}
				decodedRaw, bodyMap, err := s.decodeBody(existing.ID, existing.Kind, existing.Body)
				if err != nil {
					return err
				}
				item, err := s.serializeMainRecord(existing, decodedRaw, bodyMap, user.ID, emptyRelatedData())
				if err != nil {
					return err
				}
				out = &item
				return nil
			} else if !errors.Is(qerr, sql.ErrNoRows) {
				return qerr
			}
		}

		rows, err := conn.QueryContext(ctx, "SELECT body FROM records WHERE kind='personal_wish'")
		if err != nil {
			return err
		}
		var hashes []string
		for rows.Next() {
			var bodyStr string
			if err := rows.Scan(&bodyStr); err != nil {
				_ = rows.Close()
				return err
			}
			var m map[string]any
			if json.Unmarshal([]byte(bodyStr), &m) == nil && m != nil {
				if h := stringOrEmpty(m["password_hash"]); h != "" {
					hashes = append(hashes, h)
				}
			}
		}
		if err := rows.Close(); err != nil {
			return err
		}
		for _, h := range hashes {
			if crypto.PasswordOK(password, h) {
				return errValidation("这个密码已经用于另一条个人心愿，请为每条心愿设置不同密码")
			}
		}

		pwHash, err := crypto.PasswordHash(password, 6)
		if err != nil {
			return errValidation(err.Error())
		}
		sealed, err := crypto.PersonalWishEncrypt(password, trimContent)
		if err != nil {
			return err
		}
		ownerSealed, err := s.keys.SealOwner(trimContent)
		if err != nil {
			return err
		}
		rid := store.NewUUIDHex()
		stored := map[string]any{
			"title":         trimTitle,
			"sealed":        sealed,
			"owner_sealed":  ownerSealed,
			"password_hash": pwHash,
		}
		bodyJSON, err := marshalCompactNoEscape(stored)
		if err != nil {
			return err
		}
		var cidArg any
		if clientID != "" {
			cidArg = clientID
		}
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)",
			rid, "personal_wish", user.ID, bodyJSON, nowSec, nowSec, nowSec, cidArg,
		); err != nil {
			return err
		}
		if err := store.InsertNoticeTx(ctx, conn, "activity", "对方许下了一份个人心愿", rid, user.ID, "", "", nowSec); err != nil {
			return err
		}
		row, err := store.GetRecordTx(ctx, conn, rid)
		if err != nil {
			return err
		}
		item, err := s.serializeMainRecord(*row, json.RawMessage(bodyJSON), stored, user.ID, emptyRelatedData())
		if err != nil {
			return err
		}
		out = &item
		return nil
	})
	return out, err
}

var errWishWrongPassword = errors.New("wrong wish password")

// UnlockPersonalWish implements POST /api/personal-wishes/{rid}/unlock.
func (s *Service) UnlockPersonalWish(ctx context.Context, user store.UserRow, rid, password, clientIP string, nowSec float64) (string, error) {
	var unlocked string
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, false)
		if err != nil {
			return err
		}
		if row.Kind != "personal_wish" {
			return errNotFound("心愿不存在")
		}
		var stored map[string]any
		if err := json.Unmarshal([]byte(row.Body), &stored); err != nil || stored == nil {
			return errValidation("这份心愿的密文已失效，无法打开")
		}
		isAuthor := row.Author == user.ID
		readers := map[string]any{}
		if rm, ok := stored["readers_sealed"].(map[string]any); ok && rm != nil {
			readers = rm
		}
		if isAuthor {
			if osStr := stringOrEmpty(stored["owner_sealed"]); osStr != "" {
				c, oerr := s.keys.OpenOwnerSealed(osStr)
				if oerr != nil {
					return errValidation(oerr.Error())
				}
				unlocked = c
				return nil
			}
		}
		if rsStr := stringOrEmpty(readers[user.ID]); rsStr != "" {
			c, oerr := s.keys.OpenOwnerSealed(rsStr)
			if oerr != nil {
				return errValidation(oerr.Error())
			}
			unlocked = c
			return nil
		}
		if !crypto.PasswordOK(password, stringOrEmpty(stored["password_hash"])) {
			return errWishWrongPassword
		}
		sealedMap, _ := stored["sealed"].(map[string]any)
		plain, derr := crypto.PersonalWishDecrypt(password, sealedMap)
		if derr != nil {
			return errForbidden("密码不正确，请向心愿本人确认")
		}
		ownerSeal, serr := s.keys.SealOwner(plain)
		if serr != nil {
			return serr
		}
		if isAuthor {
			stored["owner_sealed"] = ownerSeal
		} else {
			readers[user.ID] = ownerSeal
			stored["readers_sealed"] = readers
			ub := stringSliceFromAny(stored["unlocked_by"])
			if !slices.Contains(ub, user.ID) {
				ub = append(ub, user.ID)
			}
			stored["unlocked_by"] = ub
		}
		encoded, err := marshalCompactNoEscape(stored)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx, "UPDATE records SET body=? WHERE id=?", encoded, rid); err != nil {
			return err
		}
		unlocked = plain
		return nil
	})
	if errors.Is(err, errWishWrongPassword) {
		if rerr := s.rateLimitOrError(ctx, "personal-wish-unlock:"+rid+":"+user.ID, clientIP, 20, 900, nowSec); rerr != nil {
			return "", rerr
		}
		return "", errForbidden("密码不正确，请向心愿本人确认")
	}
	return unlocked, err
}

// ClearStoragePartials implements POST /api/storage/clear-partials.
func (s *Service) ClearStoragePartials(ctx context.Context, user store.UserRow, nowSec float64) (map[string]int64, error) {
	if user.Admin == 0 {
		return nil, errForbidden("需要管理员账号")
	}
	tmpDir := filepath.Join(s.cfg.DataDir, "tmp")
	entries, err := os.ReadDir(tmpDir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return map[string]int64{"count": 0, "bytes": 0, "reclaimable": 0, "removed": 0}, nil
		}
		return nil, err
	}
	var count, size, removed int64
	for _, entry := range entries {
		name := entry.Name()
		if !resumePartRe.MatchString(name) {
			continue
		}
		partPath := filepath.Join(tmpDir, name)
		info, err := os.Lstat(partPath)
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		mtime := float64(info.ModTime().UnixNano()) / 1e9
		if nowSec-mtime > 3600 {
			if err := os.Remove(partPath); err == nil {
				removed += info.Size()
				donePath := strings.TrimSuffix(partPath, ".part") + ".done"
				if dInfo, derr := os.Lstat(donePath); derr == nil && dInfo.Mode().IsRegular() {
					dMtime := float64(dInfo.ModTime().UnixNano()) / 1e9
					if nowSec-dMtime > 3600 {
						_ = os.Remove(donePath)
					}
				}
			}
			continue
		}
		size += info.Size()
		count++
	}
	return map[string]int64{
		"count":       count,
		"bytes":       size,
		"reclaimable": 0,
		"removed":     removed,
	}, nil
}

func validateHTTPSNotifyURL(rawURL string) (string, error) {
	u, err := url.Parse(rawURL)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil {
		return "", errors.New("通知地址需要使用 HTTPS，并且不能在地址中包含用户名密码")
	}
	if port := u.Port(); port != "" && port != "443" {
		return "", errors.New("通知地址需要使用标准 HTTPS 端口")
	}
	return u.Hostname(), nil
}

func configValStr(v any) string {
	if v == nil {
		return ""
	}
	switch t := v.(type) {
	case string:
		return t
	case float64:
		if float64(int64(t)) == t {
			return strconv.FormatInt(int64(t), 10)
		}
		return strconv.FormatFloat(t, 'f', -1, 64)
	case bool:
		if t {
			return "True"
		}
		return "False"
	default:
		return fmt.Sprint(t)
	}
}

func isAllDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func validateChannelConfig(kind string, cfg map[string]any) error {
	raw, err := json.Marshal(cfg)
	if err != nil || len(raw) > 16000 {
		return errors.New("渠道配置过长")
	}
	req, ok := channelRequiredFields[kind]
	if !ok {
		return errors.New("不支持的渠道类型")
	}
	for _, k := range req {
		if strings.TrimSpace(configValStr(cfg[k])) == "" {
			return errors.New("请填写完整的渠道配置")
		}
	}
	switch kind {
	case "wecom", "webhook":
		host, err := validateHTTPSNotifyURL(configValStr(cfg["url"]))
		if err != nil {
			return err
		}
		if kind == "wecom" && host != "qyapi.weixin.qq.com" {
			return errors.New("企业微信机器人需要使用 qyapi.weixin.qq.com 的 Webhook 地址")
		}
	case "bark":
		if u := configValStr(cfg["url"]); u != "" {
			if _, err := validateHTTPSNotifyURL(u); err != nil {
				return err
			}
		}
	case "telegram":
		tok := configValStr(cfg["token"])
		cid := strings.TrimLeft(configValStr(cfg["chat_id"]), "-")
		if !strings.Contains(tok, ":") || !isAllDigits(cid) {
			return errors.New("Telegram Token 格式应为 数字:字母数字，chat_id 为数字（群组带负号）")
		}
	case "dingtalk":
		if !strings.HasPrefix(configValStr(cfg["secret"]), "SEC") {
			return errors.New("钉钉机器人 secret 以 SEC 开头")
		}
	case "feishu":
		sec := configValStr(cfg["secret"])
		if !strings.HasPrefix(sec, "SEC") && !strings.Contains(sec, "-") {
			return errors.New("飞书机器人签名校验 secret 格式不正确")
		}
	case "ntfy":
		host := strings.TrimRight(configValStr(cfg["host"]), "/")
		if _, err := validateHTTPSNotifyURL(host); err != nil {
			return errors.New("ntfy 服务地址需要使用 HTTPS 和标准端口")
		}
	case "smtp":
		portStr := strings.TrimSpace(configValStr(cfg["port"]))
		port, err := strconv.Atoi(portStr)
		if err != nil || (port != 465 && port != 587) {
			return errors.New("邮件使用 465（SSL）或 587（STARTTLS）端口")
		}
		for _, k := range []string{"from", "to"} {
			v := configValStr(cfg[k])
			if strings.ContainsAny(v, "\r\n") {
				return errors.New("邮件地址格式不正确")
			}
		}
	}
	return nil
}

// CreateChannel implements POST /api/channels.
func (s *Service) CreateChannel(ctx context.Context, user store.UserRow, in ChannelCreateInput) (string, error) {
	if !channelKinds[in.Kind] {
		return "", errValidation("通知类型不正确")
	}
	for _, ev := range in.Events {
		if !channelEvents[ev] {
			return "", errValidation("通知类型不正确")
		}
	}
	if in.Config == nil {
		in.Config = map[string]any{}
	}
	if err := validateChannelConfig(in.Kind, in.Config); err != nil {
		return "", errValidation(err.Error())
	}
	cfgJSON, err := marshalCompactNoEscape(in.Config)
	if err != nil {
		return "", err
	}
	sealed, err := s.keys.SealChannelConfig([]byte(cfgJSON))
	if err != nil {
		return "", err
	}
	evJSON, err := marshalCompactNoEscape(in.Events)
	if err != nil {
		return "", err
	}
	en := 0
	if in.Enabled {
		en = 1
	}
	var cid string
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		cid = store.NewUUIDHex()
		_, err := conn.ExecContext(
			ctx,
			"INSERT INTO channels VALUES (?,?,?,?,?,?,?,?,?,?)",
			cid, user.ID, in.Kind, in.Name, sealed, evJSON, en, in.QuietStart, in.QuietEnd, in.Interval,
		)
		return err
	})
	return cid, err
}

// TestChannel implements POST /api/channels/{cid}/test.
func (s *Service) TestChannel(ctx context.Context, user store.UserRow, cid string, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var one int
		if err := conn.QueryRowContext(ctx, "SELECT 1 FROM channels WHERE id=? AND owner=?", cid, user.ID).Scan(&one); errors.Is(err, sql.ErrNoRows) {
			return errNotFound("渠道不存在")
		} else if err != nil {
			return err
		}
		nid := store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)",
			nid, user.ID, "test", "恋爱空间测试通知", nil, nowSec, nil,
		); err != nil {
			return err
		}
		_, err := conn.ExecContext(
			ctx,
			"INSERT INTO deliveries(id,notice_id,channel_id,next_at) VALUES (?,?,?,?)",
			store.NewUUIDHex(), nid, cid, nowSec,
		)
		return err
	})
}

// TestWebPush implements POST /api/webpush/test.
func (s *Service) TestWebPush(ctx context.Context, user store.UserRow, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		rows, err := conn.QueryContext(ctx, "SELECT id FROM webpush_subscriptions WHERE user_id=?", user.ID)
		if err != nil {
			return err
		}
		var subIDs []string
		for rows.Next() {
			var sid string
			if err := rows.Scan(&sid); err != nil {
				_ = rows.Close()
				return err
			}
			subIDs = append(subIDs, sid)
		}
		if err := rows.Close(); err != nil {
			return err
		}
		if len(subIDs) == 0 {
			return errConflict("请先在当前设备开启浏览器通知")
		}
		nid := store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)",
			nid, user.ID, "test", "恋爱空间测试通知", nil, nowSec, nil,
		); err != nil {
			return err
		}
		for _, sid := range subIDs {
			if _, err := conn.ExecContext(
				ctx,
				"INSERT INTO webpush_outbox(id,notice_id,subscription_id,user_id,next_at) VALUES (?,?,?,?,?)",
				store.NewUUIDHex(), nid, sid, user.ID, nowSec,
			); err != nil {
				return err
			}
		}
		return nil
	})
}

// TestNativePush implements POST /api/native-push/test.
func (s *Service) TestNativePush(ctx context.Context, user store.UserRow, nowSec float64) error {
	if !s.cfg.NtfyEnabled {
		return &DomainError{Status: 503, Detail: "内置 ntfy 系统推送已停用，通知由第三方渠道与浏览器 Web Push 承担"}
	}
	topic, err := s.store.EnsurePushTopic(ctx, user.ID)
	if err != nil {
		return err
	}
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		nid := store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO notices VALUES (?,?,?,?,?,?,0,?)",
			nid, user.ID, "test", "后台推送测试", nil, nowSec, nil,
		); err != nil {
			return err
		}
		_, err := conn.ExecContext(
			ctx,
			"INSERT INTO push_outbox(id,notice_id,user_id,topic,title,next_at) VALUES (?,?,?,?,?,?)",
			store.NewUUIDHex(), nid, user.ID, topic, "后台推送测试", nowSec,
		)
		return err
	})
}
