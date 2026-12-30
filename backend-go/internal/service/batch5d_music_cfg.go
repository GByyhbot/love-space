package service

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const musicConfigKey = "music_config"

var (
	musicValidProviders = map[string]bool{
		"netease": true, "gdstudio": true, "meting": true, "itunes": true,
		"kugou": true, "kuwo": true, "lx": true,
	}
	musicValidQualities = map[string]bool{
		"standard": true, "higher": true, "exhigh": true, "lossless": true,
	}
	musicLXScripts = map[string]string{
		"changqing":   "长青",
		"feichangdao": "非常刀",
		"fish":        "Fish",
		"flower":      "野花",
		"grass":       "野草",
		"helloworld":  "HelloWorld",
		"huanyin":     "幻音",
		"huibq":       "Huibq",
		"hyw":         "HYW",
		"jiexiang":    "杰翔",
		"juhe":        "聚合API",
		"qdy":         "全豆要",
		"qingliang":   "轻量",
		"suyin":       "溯音",
		"xinghai":     "星海",
		"xinglan":     "星澜",
		"yuningxi":    "玉宁熙",
	}
	musicNeteaseHeaders = map[string]string{
		"User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
		"Referer":    "https://music.163.com/",
		"Accept":     "application/json, text/plain, */*",
	}
	musicNonWordRe = regexp.MustCompile(`[\s\-_()（）\[\]【】]+`)
)

func isLoopbackOrMetadataIP(host string) bool {
	ip, err := netip.ParseAddr(strings.TrimSpace(host))
	if err != nil {
		return false
	}
	ip = ip.Unmap()
	if ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() ||
		ip.IsUnspecified() || ip.IsMulticast() || ip.IsInterfaceLocalMulticast() {
		return true
	}
	if ip.Is4() {
		for _, pfx := range []string{"100.64.0.0/10", "0.0.0.0/8", "240.0.0.0/4"} {
			if netip.MustParsePrefix(pfx).Contains(ip) {
				return true
			}
		}
	}
	return false
}

func (s *Service) loadMusicConfigMap(ctx context.Context) map[string]any {
	raw, ok, err := s.store.GetSettingRaw(ctx, musicConfigKey)
	if err != nil || !ok || len(raw) == 0 {
		return map[string]any{}
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) == nil && m != nil {
		return m
	}
	return map[string]any{}
}

func musicAPIBase(cfg map[string]any) string {
	if b := strings.TrimRight(strings.TrimSpace(stringOrEmpty(cfg["api_base"])), "/"); b != "" {
		return b
	}
	return strings.TrimRight(strings.TrimSpace(os.Getenv("MUSIC_API_BASE")), "/")
}

func musicGateway() string {
	return strings.TrimRight(strings.TrimSpace(os.Getenv("MUSIC_GO_API_BASE")), "/")
}

func musicLoginBases(cfg map[string]any) (ncm, goBase, kg string) {
	ncm = strings.TrimRight(strings.TrimSpace(os.Getenv("MUSIC_API_BASE")), "/")
	if strings.Contains(strings.ToLower(ncm), "meting") || ncm != musicAPIBase(cfg) {
		ncm = ""
	}
	return ncm, musicGateway(), strings.TrimRight(strings.TrimSpace(os.Getenv("MUSIC_KUGOU_API_BASE")), "/")
}

func musicLoginMethods(cfg map[string]any) map[string][]string {
	ncm, goBase, kg := musicLoginBases(cfg)
	ncmM := []string{}
	if ncm != "" {
		ncmM = []string{"qr", "sms"}
	}
	kgM := []string{}
	if goBase != "" {
		kgM = append(kgM, "qr")
		if kg != "" {
			kgM = append(kgM, "sms")
		}
	}
	return map[string][]string{"netease": ncmM, "kugou": kgM}
}

func (s *Service) getNeteaseCookie(cfg map[string]any) string {
	if sealed := stringOrEmpty(cfg["sealed_music_cookie"]); sealed != "" {
		if stringOrEmpty(cfg["cookie_base"]) != musicAPIBase(cfg) {
			return ""
		}
		if pt, err := s.keys.OpenMusicCookie(sealed); err == nil {
			return string(pt)
		}
		return ""
	}
	if _, has := cfg["netease_cookie"]; has {
		return strings.TrimSpace(stringOrEmpty(cfg["netease_cookie"]))
	}
	if musicAPIBase(cfg) != strings.TrimRight(strings.TrimSpace(os.Getenv("MUSIC_API_BASE")), "/") {
		return ""
	}
	return strings.TrimSpace(os.Getenv("NETEASE_COOKIE"))
}

func (s *Service) publicMusicConfig(cfg map[string]any) map[string]any {
	prov := strings.ToLower(strings.TrimSpace(stringOrEmpty(cfg["provider"])))
	if !musicValidProviders[prov] {
		prov = strings.ToLower(envOrDefault("MUSIC_PROVIDER", "netease"))
	}
	qual := strings.ToLower(strings.TrimSpace(stringOrEmpty(cfg["quality"])))
	if !musicValidQualities[qual] {
		qual = strings.ToLower(envOrDefault("MUSIC_QUALITY", "standard"))
	}
	autoDL := true
	if v, has := cfg["auto_download"]; has {
		autoDL = isTruthy(v)
	} else {
		ev := strings.ToLower(strings.TrimSpace(os.Getenv("MUSIC_AUTO_DOWNLOAD")))
		if ev == "0" || ev == "false" || ev == "no" || ev == "off" {
			autoDL = false
		}
	}
	savedBase := strings.TrimRight(strings.TrimSpace(stringOrEmpty(cfg["api_base"])), "/")
	envBase := strings.TrimRight(strings.TrimSpace(os.Getenv("MUSIC_API_BASE")), "/")
	return map[string]any{
		"provider":            prov,
		"lx_script":           stringOrEmpty(cfg["lx_script"]),
		"api_base":            savedBase,
		"quality":             qual,
		"auto_download":       autoDL,
		"has_cookie":          s.getNeteaseCookie(cfg) != "",
		"self_hosted":         savedBase != "" || envBase != "",
		"go_music_configured": musicGateway() != "",
		"server_managed":      envBase != "" && savedBase == "",
	}
}

func (s *Service) musicURLAllowed(cfg map[string]any, raw string, maxLen int, allowHTTPCdn bool) string {
	raw = strings.TrimSpace(raw)
	if raw == "" || len([]rune(raw)) > maxLen {
		return ""
	}
	lowerHead := strings.ToLower(raw)
	if len(lowerHead) > 80 {
		lowerHead = lowerHead[:80]
	}
	if strings.HasPrefix(lowerHead, "http://") &&
		(strings.Contains(lowerHead, "music.163.com") || strings.Contains(lowerHead, ".music.126.net") || strings.Contains(lowerHead, ".126.net")) {
		raw = "https://" + raw[7:]
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Port() == "0" {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	if host == "" {
		return ""
	}
	cfgHost := ""
	if base := musicAPIBase(cfg); base != "" {
		if bu, berr := url.Parse(base); berr == nil {
			cfgHost = strings.ToLower(bu.Hostname())
		}
	}
	okHost := (cfgHost != "" && host == cfgHost) || musicExactHosts[host]
	if !okHost {
		for _, sfx := range musicMediaSuffixes {
			if strings.HasSuffix(host, sfx) {
				okHost = true
				break
			}
		}
	}
	if !okHost {
		return ""
	}
	sch := strings.ToLower(u.Scheme)
	if sch == "https" {
		return raw
	}
	if sch == "http" && (allowHTTPCdn || (cfgHost != "" && host == cfgHost)) {
		return raw
	}
	return ""
}

func songSourceKey(provider, songID, title, artist string) string {
	p := strings.ToLower(strings.TrimSpace(provider))
	if p == "" {
		p = "online"
	}
	sid := strings.TrimSpace(songID)
	if sid != "" {
		return p + ":" + sid
	}
	nt := strings.ToLower(musicNonWordRe.ReplaceAllString(strings.TrimSpace(title), ""))
	na := strings.ToLower(musicNonWordRe.ReplaceAllString(strings.TrimSpace(artist), ""))
	sum := sha256.Sum256([]byte(nt + "|" + na))
	return p + ":h:" + hex.EncodeToString(sum[:])[:16]
}

// GetMusicConfig implements GET /api/music/config.
func (s *Service) GetMusicConfig(ctx context.Context) map[string]any {
	cfg := s.loadMusicConfigMap(ctx)
	out := s.publicMusicConfig(cfg)
	out["login_methods"] = musicLoginMethods(cfg)
	out["lx_scripts"] = musicLXScripts
	return out
}

// MusicConfigUpdateInput mirrors app/music_routes.py:MusicConfigInput.
type MusicConfigUpdateInput struct {
	LXScript      *string
	Provider      *string
	APIBase       *string
	NeteaseCookie *string
	ClearCookie   bool
	Quality       *string
	AutoDownload  *bool
}

// UpdateMusicConfig implements PUT /api/music/config.
func (s *Service) UpdateMusicConfig(ctx context.Context, in MusicConfigUpdateInput) (map[string]any, error) {
	if in.LXScript != nil && *in.LXScript != "" {
		if _, ok := musicLXScripts[*in.LXScript]; !ok {
			return nil, errValidation("未知的洛雪音源脚本")
		}
	}
	if in.Provider != nil && !musicValidProviders[strings.ToLower(strings.TrimSpace(*in.Provider))] {
		return nil, errValidation("不支持的在线音乐来源")
	}
	if in.Quality != nil && !musicValidQualities[strings.ToLower(strings.TrimSpace(*in.Quality))] {
		return nil, errValidation("不支持的音质档位")
	}
	if in.APIBase != nil && strings.TrimSpace(*in.APIBase) != "" {
		b := strings.TrimSpace(*in.APIBase)
		u, err := url.Parse(b)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" || u.User != nil {
			return nil, errValidation("自建音乐 API 地址格式不正确（需 http:// 或 https:// 开头）")
		}
		h := strings.ToLower(u.Hostname())
		if h == "localhost" || h == "localhost.localdomain" || h == "metadata.google.internal" || isLoopbackOrMetadataIP(h) {
			return nil, errValidation("自建音乐 API 地址不允许指向回环或保留地址")
		}
	}

	cfg := s.loadMusicConfigMap(ctx)
	if in.LXScript != nil {
		cfg["lx_script"] = *in.LXScript
	}
	if in.Provider != nil {
		cfg["provider"] = strings.ToLower(strings.TrimSpace(*in.Provider))
	}
	if in.APIBase != nil {
		cfg["api_base"] = truncateRunes(strings.TrimRight(strings.TrimSpace(*in.APIBase), "/"), 300)
	}
	if in.ClearCookie {
		delete(cfg, "sealed_music_cookie")
		cfg["netease_cookie"] = ""
	} else if in.NeteaseCookie != nil && strings.TrimSpace(*in.NeteaseCookie) != "" {
		delete(cfg, "netease_cookie")
		ck := truncateRunes(strings.TrimSpace(*in.NeteaseCookie), 4000)
		sealed, err := s.keys.SealMusicCookie([]byte(ck))
		if err != nil {
			return nil, err
		}
		cfg["sealed_music_cookie"] = sealed
		cfg["cookie_base"] = musicAPIBase(cfg)
	}
	if in.Quality != nil {
		cfg["quality"] = strings.ToLower(strings.TrimSpace(*in.Quality))
	}
	if in.AutoDownload != nil {
		cfg["auto_download"] = *in.AutoDownload
	}

	raw, _ := marshalCompactNoEscape(cfg)
	if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, err := conn.ExecContext(ctx,
			`INSERT INTO settings(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			musicConfigKey, raw,
		)
		return err
	}); err != nil {
		return nil, err
	}
	clearMusicCaches()
	return s.publicMusicConfig(cfg), nil
}

// MusicReplaceInput mirrors app/music_repair.py:Replacement.
type MusicReplaceInput struct {
	MID      string
	Updated  float64
	Provider string
	SongID   string
	Src      string
	Art      string
}

func (s *Service) loadMusicRecordAndMedia(ctx context.Context, rid, userID string) (store.RecordRow, map[string]any, map[string]any, *store.MediaFileRow, int64, int, error) {
	var row store.RecordRow
	err := s.store.MainDB().QueryRowContext(ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id FROM records WHERE id=? AND kind='music' AND deleted IS NULL`,
		rid,
	).Scan(&row.ID, &row.Kind, &row.Author, &row.Body, &row.Created, &row.Updated, &row.Deleted, &row.Published, &row.ClientID)
	if err != nil || !isVisibleRow(row, userID) {
		return row, nil, nil, nil, 0, 0, errNotFound("歌曲不存在")
	}
	_, body, err := s.decodeBody(row.ID, row.Kind, row.Body)
	if err != nil {
		return row, nil, nil, nil, 0, 0, errNotFound("歌曲不存在")
	}
	song, _ := body["song"].(map[string]any)
	if song == nil {
		song = map[string]any{}
	}
	candidates := append([]string{}, extractExportMediaIDs(body)...)
	if sm := stringOrEmpty(song["mid"]); sm != "" {
		candidates = append(candidates, sm)
	}
	var media *store.MediaFileRow
	var mSize int64
	var mDur int
	for _, mid := range candidates {
		m, merr := s.store.GetMediaByID(ctx, mid)
		if merr != nil || m == nil || !strings.HasPrefix(m.Mime, "audio/") {
			continue
		}
		vis, verr := s.isMediaVisible(ctx, m, userID)
		if verr != nil || !vis {
			return row, nil, nil, nil, 0, 0, &DomainError{Status: 403, Detail: "无法访问原曲"}
		}
		_ = s.store.MainDB().QueryRowContext(ctx, `SELECT size, COALESCE(duration, 0) FROM media WHERE id=?`, mid).Scan(&mSize, &mDur)
		media = m
		break
	}
	return row, body, song, media, mSize, mDur, nil
}

// GetMusicLibraryInfo implements GET /api/music/library/{rid}.
func (s *Service) GetMusicLibraryInfo(ctx context.Context, user store.UserRow, rid string) (map[string]any, error) {
	row, body, song, media, mSize, mDur, err := s.loadMusicRecordAndMedia(ctx, rid, user.ID)
	if err != nil {
		return nil, err
	}
	name := ""
	mime := ""
	exists := false
	if media != nil {
		if media.MusicFile != "" {
			name = media.MusicFile
		} else {
			name = media.Name
		}
		mime = media.Mime
		exists = s.resolveMediaOriginalPath(*media) != ""
	}
	dur := mDur
	if dur == 0 {
		if f, ok := pyNumber(body["dur"]); ok {
			dur = int(f)
		} else if f, ok := pyNumber(song["dur"]); ok {
			dur = int(f)
		}
	}
	prov := stringOrEmpty(song["provider"])
	if prov == "" {
		if media != nil {
			prov = "本地文件"
		} else {
			prov = "在线链接"
		}
	}
	return map[string]any{
		"updated":  row.Updated,
		"name":     name,
		"size":     mSize,
		"mime":     mime,
		"duration": dur,
		"provider": prov,
		"exists":   exists,
	}, nil
}

// ReplaceMusicLibrary implements POST /api/music/library/{rid}/replace.
func (s *Service) ReplaceMusicLibrary(ctx context.Context, user store.UserRow, rid string, in MusicReplaceInput, nowSec float64) (map[string]any, error) {
	// Verify staged candidate
	var stName, stMime, stExt string
	var stSize int64
	var stDur int
	var stCreated float64
	err := s.store.MainDB().QueryRowContext(ctx,
		`SELECT name, mime, ext, size, COALESCE(duration,0), created FROM media WHERE id=? AND owner=? AND attached=0 AND zone='' AND mime LIKE 'audio/%' AND created>?`,
		in.MID, user.ID, nowSec-86400,
	).Scan(&stName, &stMime, &stExt, &stSize, &stDur, &stCreated)
	if err != nil {
		return nil, &DomainError{Status: 409, Detail: "试听文件已过期或不可用，请重新选择"}
	}
	stagedRow := store.MediaFileRow{ID: in.MID, Ext: stExt, Mime: stMime, Created: stCreated, Zone: ""}
	srcPath := s.resolveMediaOriginalPath(stagedRow)
	if srcPath == "" || stSize == 0 {
		return nil, errValidation("试听文件不完整")
	}
	fi, serr := os.Stat(srcPath)
	if serr != nil || fi.Size() != stSize {
		return nil, errValidation("试听文件不完整")
	}

	seconds := stDur
	if seconds == 0 {
		seconds, _, _ = probeAudioMeta(srcPath)
	}
	digest, err := fileSHA256(srcPath)
	if err != nil {
		return nil, err
	}
	cfg := s.loadMusicConfigMap(ctx)
	library := filepath.Join(s.cfg.DataDir, "media", "music")
	_ = os.MkdirAll(library, 0o755)
	var outMID string

	if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, body, song, old, _, _, lerr := s.loadMusicRecordAndMedia(ctx, rid, user.ID)
		if lerr != nil {
			return lerr
		}
		if old != nil && old.Zone != "music" {
			return &DomainError{Status: 403, Detail: "只能替换音乐库中的原曲"}
		}
		if row.Updated != in.Updated {
			return &DomainError{Status: 409, Detail: "歌曲已修改，请刷新后重新试听"}
		}
		mid := in.MID
		if old != nil {
			mid = old.ID
			origPath := s.resolveMediaOriginalPath(*old)
			if origPath != "" {
				archiveDir := filepath.Join(s.cfg.DataDir, "music-replaced")
				_ = os.MkdirAll(archiveDir, 0o755)
				_ = os.Rename(origPath, filepath.Join(archiveDir, store.NewUUIDHex()+old.Ext))
			}
			_, _ = conn.ExecContext(ctx, `UPDATE media SET music_file=NULL WHERE id=?`, mid)
		}
		dstPath := uniqueMusicDest(library, stName, strings.ToLower(stExt))
		if err := copyFileAtomic(srcPath, dstPath); err != nil {
			return err
		}
		nextStatus := "original"
		if stSize > 6*1024*1024 || strings.EqualFold(stExt, ".flac") || strings.EqualFold(stExt, ".wav") {
			nextStatus = "pending"
		}
		if _, err := conn.ExecContext(ctx,
			`UPDATE media SET name=?, music_file=?, mime=?, ext=?, size=?, duration=?, zone='music', attached=1, status=?, preview='', error=NULL, transcript=NULL WHERE id=?`,
			stName, filepath.Base(dstPath), stMime, stExt, stSize, seconds, nextStatus, mid,
		); err != nil {
			_ = os.Remove(dstPath)
			return err
		}
		if old != nil {
			_, _ = conn.ExecContext(ctx, `DELETE FROM media WHERE id=?`, in.MID)
		}
		title := stringOrEmpty(body["title"])
		if title == "" {
			title = stringOrEmpty(song["title"])
		}
		if title == "" {
			title = "未命名"
		}
		artist := stringOrEmpty(song["artist"])
		if artist == "" {
			artist = stringOrEmpty(body["content"])
		}
		prov := strings.TrimSpace(in.Provider)
		sid := strings.TrimSpace(in.SongID)
		art := s.musicURLAllowed(cfg, in.Art, 700, false)
		if art == "" {
			art = stringOrEmpty(song["art"])
		}
		body["song"] = map[string]any{
			"mid":        mid,
			"title":      title,
			"artist":     artist,
			"art":        art,
			"src":        s.musicURLAllowed(cfg, in.Src, 700, false),
			"dur":        seconds,
			"provider":   prov,
			"song_id":    sid,
			"sha256":     digest,
			"source_key": songSourceKey(prov, sid, title, artist),
		}
		newMedia := []string{mid}
		for _, em := range extractExportMediaIDs(body) {
			if em != mid {
				newMedia = append(newMedia, em)
			}
		}
		body["media"] = newMedia
		body["dur"] = seconds
		bJSON, _ := marshalCompactNoEscape(body)
		if _, err := conn.ExecContext(ctx, `UPDATE records SET body=?, updated=? WHERE id=?`, bJSON, nowSec, rid); err != nil {
			return err
		}
		outMID = mid
		return store.BumpSharedTx(ctx, conn, false)
	}); err != nil {
		return nil, err
	}
	_ = os.Remove(srcPath)
	return map[string]any{"mid": outMID, "duration": seconds}, nil
}

// GetMusicLoginStatus implements GET /api/music/login/status.
func (s *Service) GetMusicLoginStatus(ctx context.Context) map[string]any {
	cfg := s.loadMusicConfigMap(ctx)
	ncm, _, _ := musicLoginBases(cfg)
	cookie := s.getNeteaseCookie(cfg)
	if ncm == "" || cookie == "" {
		return map[string]any{"netease": map[string]any{"logged_in": false, "nickname": "", "vip_type": 0, "vip_label": ""}}
	}
	ts := time.Now().UnixMilli()
	reqURL := fmt.Sprintf("%s/user/account?timestamp=%d", ncm, ts)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL, nil)
	if err != nil {
		return map[string]any{"netease": map[string]any{"logged_in": false, "error": "暂时无法核验网易云状态", "nickname": "", "vip_type": 0, "vip_label": ""}}
	}
	for k, v := range musicNeteaseHeaders {
		req.Header.Set(k, v)
	}
	req.Header.Set("Cookie", cookie)
	client := &http.Client{
		Timeout:       8 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(req)
	if err != nil {
		return map[string]any{"netease": map[string]any{"logged_in": false, "error": "暂时无法核验网易云状态", "nickname": "", "vip_type": 0, "vip_label": ""}}
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return map[string]any{"netease": map[string]any{"logged_in": false, "expired": true, "nickname": "", "vip_type": 0, "vip_label": ""}}
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var data map[string]any
	if json.Unmarshal(raw, &data) != nil || data == nil {
		return map[string]any{"netease": map[string]any{"logged_in": false, "expired": true, "nickname": "", "vip_type": 0, "vip_label": ""}}
	}
	prof, _ := data["profile"].(map[string]any)
	acct, _ := data["account"].(map[string]any)
	if nick := stringOrEmpty(prof["nickname"]); nick != "" {
		vip := 0
		if f, ok := pyNumber(acct["vipType"]); ok {
			vip = int(f)
		} else if f, ok := pyNumber(prof["vipType"]); ok {
			vip = int(f)
		}
		label := "普通账号"
		if vip >= 11 {
			label = "黑胶 VIP"
		} else if vip > 0 {
			label = "VIP"
		}
		return map[string]any{"netease": map[string]any{
			"logged_in": true,
			"nickname":  truncateRunes(nick, 60),
			"vip_type":  vip,
			"vip_label": label,
		}}
	}
	return map[string]any{"netease": map[string]any{"logged_in": false, "expired": true, "nickname": "", "vip_type": 0, "vip_label": ""}}
}
