package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	allRecordKinds = map[string]bool{
		"trip": true, "post": true, "diary": true, "draft": true, "surprise": true,
		"album": true, "anniversary": true, "wish": true, "personal_wish": true,
		"mood": true, "note": true, "question": true, "habit": true, "chat": true,
		"quest": true, "ledger": true, "period": true, "music": true,
	}
	kindZoneMap = map[string]string{
		"chat": "chat", "post": "timeline", "album": "timeline", "music": "music",
		"diary": "private", "draft": "private", "surprise": "private",
		"question": "timeline", "mood": "timeline", "note": "timeline",
		"anniversary": "timeline", "wish": "timeline", "personal_wish": "timeline",
		"habit": "timeline", "quest": "timeline", "ledger": "timeline",
	}
	kindDisplayNames = map[string]string{
		"post": "时光", "album": "相册", "anniversary": "纪念日", "wish": "共同愿望",
		"personal_wish": "个人心愿", "mood": "心情", "note": "留言", "question": "情侣问答",
		"habit": "打卡目标", "quest": "清单任务", "ledger": "账本", "trip": "双人旅记",
		"period": "生理期", "music": "音乐",
	}
	basePermittedFields = map[string]bool{
		"title": true, "content": true, "date": true, "media": true, "album": true,
		"publish_at": true, "annual": true, "remind_days": true, "category": true,
		"done": true, "emoji": true, "target": true, "completion_post": true,
		"sticker": true, "amount": true, "start": true, "cycle": true, "length": true,
		"flow": true, "symptoms": true, "color": true, "pain": true, "sex": true,
		"mood": true, "weight": true, "discharge": true, "temp": true,
		"reply_to": true, "pinned": true, "location": true, "song": true,
		"watch_invite": true, "album_only": true, "dur": true, "lock_mode": true,
		"order_no": true, "merchant": true, "item_name": true, "source_app": true,
		"pay_mode": true, "daifu_role": true, "auto_captured": true, "dedup_key": true,
		"scope": true,
	}
	songMidRe     = regexp.MustCompile(`^[0-9A-Za-z_-]{0,64}$`)
	stickerRe     = regexp.MustCompile(`^/static/stickers/[a-z0-9]+/\d+\.(webm|webp)$`)
	periodClockRe = regexp.MustCompile(`^([01]\d|2[0-3]):[0-5]\d$`)

	musicExactHosts = map[string]bool{
		"itunes.apple.com": true, "music.163.com": true, "music-api.gdstudio.xyz": true,
		"api.i-meto.com": true, "meting.qjqq.cn": true, "lrclib.net": true,
	}
	musicMediaSuffixes = []string{
		".apple.com", ".mzstatic.com", ".itunes.apple.com", ".music.126.net", ".126.net",
		".163.com", ".gdstudio.xyz", ".kuwo.cn", ".kugou.com", ".kugou.net", ".migu.cn",
		".joox.com", ".qqmusic.qq.com", ".bilivideo.com", ".hdslb.com",
	}
)

func zoneForKind(kind string, body map[string]any) string {
	if kind == "post" && body != nil {
		if b, ok := body["album_only"].(bool); ok && b {
			return "album"
		}
	}
	if z, ok := kindZoneMap[kind]; ok {
		return z
	}
	return "timeline"
}

func isMusicHostOK(host string) bool {
	if host == "" {
		return false
	}
	if musicExactHosts[host] {
		return true
	}
	for _, suf := range musicMediaSuffixes {
		if strings.HasSuffix(host, suf) {
			return true
		}
	}
	return false
}

func cleanMusicURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len([]rune(s)) > 700 {
		return ""
	}
	if strings.HasPrefix(s, "http://") {
		head := s
		if len(head) > 80 {
			head = head[:80]
		}
		hl := strings.ToLower(head)
		if strings.Contains(hl, "music.163.com") || strings.Contains(hl, ".music.126.net") || strings.Contains(hl, ".126.net") {
			s = "https://" + s[7:]
		}
	}
	u, err := url.Parse(s)
	if err != nil || u.User != nil || u.Port() == "0" {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	if !isMusicHostOK(host) || u.Scheme != "https" {
		return ""
	}
	return s
}

func (s *Service) encodeRecordBody(kind, rid string, body map[string]any) (string, error) {
	compact, err := marshalCompactNoEscape(body)
	if err != nil {
		return "", err
	}
	if _, isEnc := encryptedKinds[kind]; isEnc {
		env, err := s.keys.EncryptPrivateRecord(rid, kind, []byte(compact))
		if err != nil {
			return "", err
		}
		return marshalCompactNoEscape(map[string]any{"_private_record": env})
	}
	return compact, nil
}

func mediaWord(firstMime string, hasSong bool) string {
	if hasSong {
		return "[音乐]"
	}
	ml := strings.ToLower(firstMime)
	if strings.HasPrefix(ml, "video") {
		return "[视频]"
	}
	if strings.HasPrefix(ml, "audio") {
		return "[语音]"
	}
	return "[图片]"
}

func buildRecordNoticeTitle(kind string, body map[string]any, firstMediaMime, albumName string) string {
	title := noticePlain(body["title"])
	song, _ := body["song"].(map[string]any)
	songTitle := noticePlain(song["title"])
	hasSong := len(song) > 0

	switch kind {
	case "period":
		return "对方添加了一条生理期记录"
	case "post":
		if b, ok := body["album_only"].(bool); ok && b {
			mids := extractMediaIDs(body)
			if len(mids) > 0 {
				w := fmt.Sprintf("对方往相册传了 %d 张照片", len(mids))
				if albumName != "" {
					w += "到「" + albumName + "」"
				}
				return w
			}
			return "对方往相册传了照片"
		}
		if ex := noticeExcerpt(body["content"], 30); ex != "" {
			return "对方发布了一条时光：" + ex
		}
		if len(extractMediaIDs(body)) > 0 || hasSong {
			return "对方发布了一条时光：" + mediaWord(firstMediaMime, hasSong)
		}
		return "对方发布了一条时光"
	case "mood":
		if ex := noticeExcerpt(body["content"], 30); ex != "" {
			return "对方记录了心情：" + ex
		}
		if em := noticePlain(body["emoji"]); em != "" {
			return "对方记录了心情：" + em
		}
		return "对方记录了今日心情"
	case "note":
		return "对方留了一条留言"
	case "album":
		if title != "" {
			return "对方新建了相册「" + title + "」"
		}
		return "对方新建了一个相册"
	case "anniversary":
		if title != "" {
			return "对方添加了纪念日「" + title + "」"
		}
		return "对方添加了一个纪念日"
	case "wish":
		if title != "" {
			return "对方添加了一个共同愿望：" + title
		}
		return "对方添加了一个共同愿望"
	case "question":
		if ex := noticeExcerpt(body["title"], 30); ex != "" {
			return "对方发布了情侣问答：" + ex
		}
		return "对方发布了情侣问答"
	case "habit":
		if title != "" {
			return "对方新建了打卡目标「" + title + "」"
		}
		return "对方新建了打卡目标"
	case "music":
		name := songTitle
		if name == "" {
			name = title
		}
		if name != "" {
			return "对方添加了一首歌：" + name
		}
		return "对方添加了一首歌"
	case "ledger":
		if ex := noticeExcerpt(body["content"], 30); ex != "" {
			return "对方记了一笔：" + ex
		}
		return "对方记了一笔"
	default:
		name := kindDisplayNames[kind]
		if name == "" {
			name = kind
		}
		return "对方发布了一条新记录（" + name + "）"
	}
}

func (s *Service) noticeMetaTx(ctx context.Context, conn *sql.Conn, body map[string]any) (string, string) {
	firstMime := ""
	if mids := extractMediaIDs(body); len(mids) > 0 {
		_ = conn.QueryRowContext(ctx, "SELECT mime FROM media WHERE id=?", mids[0]).Scan(&firstMime)
	}
	albumName := ""
	if aid := stringOrEmpty(body["album"]); aid != "" {
		var abodyStr string
		if err := conn.QueryRowContext(ctx, "SELECT body FROM records WHERE id=? AND kind='album'", aid).Scan(&abodyStr); err == nil {
			var ab map[string]any
			if json.Unmarshal([]byte(abodyStr), &ab) == nil && ab != nil {
				albumName = noticePlain(ab["title"])
			}
		}
	}
	return firstMime, albumName
}

func (s *Service) cleanRecordBodyTx(
	ctx context.Context,
	conn *sql.Conn,
	kind string,
	data map[string]any,
	userID string,
	previous map[string]any,
	nowSec float64,
) (map[string]any, error) {
	if kind == "trip" {
		var err error
		data, err = cleanTrip(data, previous, userID)
		if err != nil {
			return nil, err
		}
	}
	if !allRecordKinds[kind] {
		return nil, errValidation("未知记录类型")
	}
	if kind == "personal_wish" {
		return nil, errValidation("个人心愿请使用专属加密接口保存")
	}

	body := make(map[string]any, len(data))
	for k, v := range data {
		if basePermittedFields[k] {
			body[k] = v
			continue
		}
		if kind == "music" && k == "lyrics" {
			body[k] = v
			continue
		}
		if kind == "trip" && (k == "days" || k == "entries" || k == "budget" || k == "revision" || k == "plans" || k == "confirmed" || k == "journey") {
			body[k] = v
		}
	}

	if kind == "music" {
		if lv, has := body["lyrics"]; has {
			ls, ok := lv.(string)
			if !ok || len([]rune(ls)) > 30000 {
				return nil, errValidation("歌词最多 30000 字")
			}
		}
	}

	if invRaw, has := body["watch_invite"]; has {
		inv, ok := invRaw.(map[string]any)
		if !ok || !exactIntMatch(inv["v"], 1) {
			return nil, errValidation("邀请卡片格式不正确")
		}
		cleanInv := map[string]any{"v": 1}
		if t := truncateRunes(strings.TrimSpace(stringOrEmpty(inv["title"])), 120); t != "" {
			cleanInv["title"] = t
		}
		if sl := truncateRunes(strings.TrimSpace(stringOrEmpty(inv["source_label"])), 40); sl != "" {
			cleanInv["source_label"] = sl
		}
		body["watch_invite"] = cleanInv
	}

	if dv, has := body["dur"]; has {
		durVal := int64(-1)
		if f, ok := strictFiniteFloat(dv); ok {
			durVal = int64(f)
		} else if sv, ok := dv.(string); ok {
			if iv, err := strconv.ParseInt(strings.TrimSpace(sv), 10, 64); err == nil {
				durVal = iv
			}
		}
		if durVal < 0 {
			delete(body, "dur")
		} else {
			if durVal > 86400 {
				durVal = 86400
			}
			body["dur"] = durVal
		}
	}

	if kind == "album" {
		if lmRaw, has := body["lock_mode"]; has {
			mode := strings.ToLower(strings.TrimSpace(stringOrEmpty(lmRaw)))
			if mode == "" {
				mode = "none"
			}
			if mode != "none" && mode != "shared" && mode != "personal" {
				return nil, errValidation("加密相册类型不正确")
			}
			if mode == "none" {
				delete(body, "lock_mode")
			} else {
				body["lock_mode"] = mode
			}
		} else if previous != nil {
			if pm := stringOrEmpty(previous["lock_mode"]); pm == "shared" || pm == "personal" {
				body["lock_mode"] = pm
			}
		}
	} else {
		delete(body, "lock_mode")
	}

	if aoRaw, has := body["album_only"]; has {
		if _, isBool := aoRaw.(bool); !isBool {
			return nil, errValidation("标记格式不正确")
		}
	} else if kind == "post" && previous != nil {
		if b, ok := previous["album_only"].(bool); ok && b {
			body["album_only"] = true
		}
	}

	if locRaw, has := body["location"]; has {
		lm, ok := locRaw.(map[string]any)
		if !ok {
			return nil, errValidation("位置格式不正确")
		}
		lat, ok1 := strictFiniteFloat(lm["lat"])
		lng, ok2 := strictFiniteFloat(lm["lng"])
		if !ok1 || !ok2 {
			return nil, errValidation("位置坐标不正确")
		}
		if lat < -90 || lat > 90 || lng < -180 || lng > 180 {
			return nil, errValidation("位置坐标超出范围")
		}
		body["location"] = map[string]any{
			"lat": math.RoundToEven(lat*1e5) / 1e5,
			"lng": math.RoundToEven(lng*1e5) / 1e5,
		}
	}

	if songRaw, has := body["song"]; has {
		sm, ok := songRaw.(map[string]any)
		if !ok {
			return nil, errValidation("歌曲格式不正确")
		}
		title, okT := sm["title"].(string)
		if !okT || strings.TrimSpace(title) == "" || len([]rune(title)) > 120 {
			return nil, errValidation("歌名不能为空且不超过 120 字")
		}
		artist := ""
		if av, exists := sm["artist"]; exists && av != nil {
			as, ok := av.(string)
			if !ok || len([]rune(as)) > 200 {
				return nil, errValidation("歌手信息过长")
			}
			artist = as
		}
		mid := ""
		if mv, exists := sm["mid"]; exists && mv != nil {
			ms, ok := mv.(string)
			if !ok || !songMidRe.MatchString(ms) {
				return nil, errValidation("音频编号不正确")
			}
			mid = ms
		}
		src := cleanMusicURL(stringOrEmpty(sm["src"]))
		art := cleanMusicURL(stringOrEmpty(sm["art"]))
		provider := truncateRunes(strings.ToLower(strings.TrimSpace(stringOrEmpty(sm["provider"]))), 32)
		songID := stringOrEmpty(sm["song_id"])
		if songID == "" {
			songID = stringOrEmpty(sm["id"])
		}
		songID = truncateRunes(strings.TrimSpace(songID), 64)
		if mid == "" && src == "" && songID == "" {
			return nil, errValidation("这首歌没有可播放的音频")
		}
		dur := int64(0)
		if df, ok := strictFiniteFloat(sm["dur"]); ok {
			dur = int64(df)
		}
		if dur < 0 {
			dur = 0
		} else if dur > 3600 {
			dur = 3600
		}
		songClean := map[string]any{
			"title":  truncateRunes(strings.TrimSpace(title), 120),
			"artist": truncateRunes(strings.TrimSpace(artist), 200),
			"mid":    mid,
			"src":    src,
			"art":    art,
			"dur":    dur,
		}
		if provider != "" {
			songClean["provider"] = provider
		}
		if songID != "" {
			songClean["song_id"] = songID
		}
		if kind == "music" {
			var prior map[string]any
			if previous != nil {
				prior, _ = previous["song"].(map[string]any)
			}
			rawArt := stringOrEmpty(sm["art"])
			if rawArt != "" && art == "" && rawArt != stringOrEmpty(prior["art"]) {
				return nil, errValidation("请使用支持的音乐平台封面地址")
			}
			if mid != "" && stringOrEmpty(prior["mid"]) == mid {
				for _, pk := range []string{"sha256", "source_key"} {
					if pv, exists := prior[pk]; exists {
						songClean[pk] = pv
					}
				}
			}
		}
		body["song"] = songClean
	}

	if stRaw, has := body["sticker"]; has {
		stStr, ok := stRaw.(string)
		if !ok || !stickerRe.MatchString(stStr) {
			return nil, errValidation("表情格式不正确")
		}
	}

	for _, key := range []string{"title", "content", "date", "album", "category", "emoji", "target", "completion_post"} {
		v, has := body[key]
		if !has {
			continue
		}
		limit := 200
		if key == "content" {
			limit = 20000
		}
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > limit {
			return nil, errValidation("文字长度或格式不正确")
		}
	}

	for _, key := range []string{"annual", "done"} {
		v, has := body[key]
		if !has {
			continue
		}
		switch t := v.(type) {
		case bool:
		case string:
			if key == "annual" && t != "lunar" {
				return nil, errValidation("重复方式仅支持 每年公历 / 每年农历 / 一次")
			}
		default:
			return nil, errValidation("状态格式不正确")
		}
	}

	if rv, has := body["remind_days"]; has {
		if _, ok := strictIntInRange(rv, 0, 365); !ok {
			return nil, errValidation("提前提醒天数需在 0–365 之间")
		}
	}

	if av, has := body["amount"]; has {
		af, ok := strictFiniteFloat(av)
		if !ok {
			return nil, errValidation("金额格式不正确")
		}
		af = round2(af)
		if af < 0 || af > 100000000 {
			return nil, errValidation("金额需在 0–1 亿之间")
		}
		body["amount"] = model.JSONFloat(af)
	}

	if kind == "ledger" {
		for _, spec := range []struct {
			k string
			l int
		}{
			{"order_no", 100}, {"merchant", 120}, {"item_name", 200}, {"source_app", 64}, {"dedup_key", 128},
		} {
			if raw, has := body[spec.k]; has {
				v := strings.TrimSpace(stringOrEmpty(raw))
				if spec.k == "order_no" {
					v = normalizeOrderNo(v)
				}
				if v != "" {
					body[spec.k] = truncateRunes(v, spec.l)
				} else {
					delete(body, spec.k)
				}
			}
		}
		if raw, has := body["pay_mode"]; has {
			pm := strings.ToLower(strings.TrimSpace(stringOrEmpty(raw)))
			if ledgerPayModes[pm] && pm != "normal" {
				body["pay_mode"] = pm
			} else {
				delete(body, "pay_mode")
			}
		}
		if raw, has := body["daifu_role"]; has {
			dr := strings.ToLower(strings.TrimSpace(stringOrEmpty(raw)))
			if dr == "payer" || dr == "requester" {
				body["daifu_role"] = dr
			} else {
				delete(body, "daifu_role")
			}
		}
		if raw, has := body["auto_captured"]; has {
			if b, ok := raw.(bool); !ok || !b {
				delete(body, "auto_captured")
			}
		}
		if raw, has := body["scope"]; has {
			sc := strings.ToLower(strings.TrimSpace(stringOrEmpty(raw)))
			if sc == "personal" {
				body["scope"] = "personal"
			} else {
				delete(body, "scope")
			}
		}
	} else {
		for _, k := range []string{"order_no", "merchant", "item_name", "source_app", "pay_mode", "daifu_role", "auto_captured", "dedup_key", "scope"} {
			delete(body, k)
		}
	}

	if kind == "period" {
		if v, has := body["cycle"]; has {
			if v == nil || v == "" {
				delete(body, "cycle")
			} else if _, ok := strictIntInRange(v, 15, 60); !ok {
				return nil, errValidation("周期需在 15–60 天、经期需在 1–15 天之间")
			}
		}
		if v, has := body["length"]; has {
			if v == nil || v == "" {
				delete(body, "length")
			} else if _, ok := strictIntInRange(v, 1, 15); !ok {
				return nil, errValidation("周期需在 15–60 天、经期需在 1–15 天之间")
			}
		}
		if fv, has := body["flow"]; has {
			if fv == nil || fv == "" {
				delete(body, "flow")
			} else {
				fs, isStr := fv.(string)
				_, isInt := strictIntInRange(fv, 1, 5)
				if !((isStr && (fs == "少" || fs == "中" || fs == "多")) || isInt) {
					return nil, errValidation("经量只能是 1–5 档")
				}
			}
		}
		for _, spec := range []struct {
			k    string
			hi   int64
			name string
		}{
			{"color", 5, "颜色"}, {"pain", 5, "痛感"}, {"discharge", 5, "白带"}, {"mood", 20, "心情"},
		} {
			if v, has := body[spec.k]; has {
				if v == nil || v == "" {
					delete(body, spec.k)
				} else if _, ok := strictIntInRange(v, 1, spec.hi); !ok {
					return nil, errValidation(spec.name + "的档位不正确")
				}
			}
		}
		if sv, has := body["sex"]; has && sv != nil {
			arr, ok := sv.([]any)
			if !ok || len(arr) > 8 {
				return nil, errValidation("最多记八次")
			}
			entries := make([]map[string]any, 0, len(arr))
			for _, item := range arr {
				if iv, ok := strictIntInRange(item, 1, 10); ok {
					entries = append(entries, map[string]any{"t": "", "w": []int64{iv}})
					continue
				}
				im, ok := item.(map[string]any)
				if !ok {
					return nil, errValidation("避孕方式的选项不正确")
				}
				var wArr []any
				if wm, exists := im["w"]; exists && wm != nil {
					wa, ok := wm.([]any)
					if !ok || len(wa) > 10 {
						return nil, errValidation("避孕方式的选项不正确")
					}
					wArr = wa
				}
				wClean := make([]int64, 0, len(wArr))
				seenW := map[int64]bool{}
				for _, wv := range wArr {
					wi, ok := strictIntInRange(wv, 1, 10)
					if !ok {
						return nil, errValidation("避孕方式的选项不正确")
					}
					if !seenW[wi] {
						seenW[wi] = true
						wClean = append(wClean, wi)
					}
				}
				when := stringOrEmpty(im["t"])
				if when != "" && !periodClockRe.MatchString(when) {
					return nil, errValidation("时间格式不正确")
				}
				entries = append(entries, map[string]any{"t": when, "w": wClean})
			}
			body["sex"] = entries
		}
		for _, spec := range []struct {
			k    string
			lo   float64
			hi   float64
			name string
		}{
			{"weight", 20.0, 300.0, "体重"}, {"temp", 30.0, 45.0, "体温"},
		} {
			if v, has := body[spec.k]; has {
				if f, ok := strictFiniteFloat(v); ok {
					rv := math.RoundToEven(f*10) / 10
					if rv < spec.lo || rv > spec.hi {
						return nil, errValidation(fmt.Sprintf("%s需在 %g–%g 之间", spec.name, spec.lo, spec.hi))
					}
					body[spec.k] = rv
				} else {
					delete(body, spec.k)
				}
			}
		}
		if sy, has := body["symptoms"]; has && sy != nil {
			arr, ok := sy.([]any)
			if !ok || len(arr) > 20 {
				return nil, errValidation("症状最多二十项，每项不超过十六个字")
			}
			cleanSy := make([]string, 0, len(arr))
			seenSy := map[string]bool{}
			for _, it := range arr {
				s, ok := it.(string)
				ts := strings.TrimSpace(s)
				if !ok || ts == "" || len([]rune(ts)) > 16 {
					return nil, errValidation("症状最多二十项，每项不超过十六个字")
				}
				if !seenSy[ts] {
					seenSy[ts] = true
					cleanSy = append(cleanSy, ts)
				}
			}
			body["symptoms"] = cleanSy
		}
	}

	for _, key := range []string{"date", "target", "start"} {
		if dv := stringOrEmpty(body[key]); dv != "" {
			if len(dv) != 10 {
				return nil, errValidation("日期格式不正确")
			}
			if _, err := time.Parse("2006-01-02", dv); err != nil {
				return nil, errValidation("日期格式不正确")
			}
		}
	}

	if kind != "chat" {
		delete(body, "reply_to")
		delete(body, "pinned")
	}
	if rtRaw, has := body["reply_to"]; has {
		if rtRaw == nil || rtRaw == "" {
			delete(body, "reply_to")
		} else if rm, ok := rtRaw.(map[string]any); !ok {
			return nil, errValidation("引用的消息格式不正确")
		} else if len(rm) == 0 {
			delete(body, "reply_to")
		} else {
			qID := strings.TrimSpace(stringOrEmpty(rm["id"]))
			if qID == "" || len([]rune(qID)) > 64 {
				return nil, errValidation("引用的消息格式不正确")
			}
			body["reply_to"] = map[string]any{
				"id":   qID,
				"text": truncateRunes(stringOrEmpty(rm["text"]), 80),
			}
		}
	}
	if pv, has := body["pinned"]; has {
		if _, ok := pv.(bool); !ok {
			return nil, errValidation("置顶状态不正确")
		}
	}

	if kind == "anniversary" && stringOrEmpty(body["date"]) == "" {
		return nil, errValidation("请选择纪念日日期")
	}
	if kind == "period" && stringOrEmpty(body["start"]) == "" && stringOrEmpty(body["date"]) == "" {
		return nil, errValidation("请选择这次经期开始的日期")
	}

	var mids []string
	if mv, has := body["media"]; has && mv != nil {
		switch arr := mv.(type) {
		case []string:
			if len(arr) > 30 {
				return nil, errValidation("每条记录最多添加三十个附件")
			}
			mids = arr
		case []any:
			if len(arr) > 30 {
				return nil, errValidation("每条记录最多添加三十个附件")
			}
			for _, it := range arr {
				ms, ok := it.(string)
				if !ok {
					return nil, errValidation("每条记录最多添加三十个附件")
				}
				mids = append(mids, ms)
			}
		default:
			return nil, errValidation("每条记录最多添加三十个附件")
		}
	}
	uniqueMids := make([]string, 0, len(mids))
	seenMid := map[string]bool{}
	for _, m := range mids {
		if !seenMid[m] {
			seenMid[m] = true
			uniqueMids = append(uniqueMids, m)
		}
	}
	body["media"] = uniqueMids

	if kind == "album" || kind == "anniversary" || kind == "wish" || kind == "habit" || kind == "question" || kind == "music" {
		if strings.TrimSpace(stringOrEmpty(body["title"])) == "" {
			return nil, errValidation("请填写标题")
		}
	}
	if kind == "post" || kind == "diary" || kind == "surprise" || kind == "note" || kind == "chat" {
		if strings.TrimSpace(stringOrEmpty(body["content"])) == "" &&
			len(uniqueMids) == 0 &&
			stringOrEmpty(body["sticker"]) == "" &&
			body["location"] == nil &&
			body["song"] == nil &&
			body["watch_invite"] == nil {
			return nil, errValidation("写点什么或添加一个附件吧")
		}
	}
	if kind == "question" && len(uniqueMids) > 0 {
		return nil, errValidation("问答暂不支持附件")
	}

	for _, mid := range uniqueMids {
		mrow, err := queryMediaFileRowTx(ctx, conn, mid)
		if err != nil {
			return nil, err
		}
		if mrow == nil {
			return nil, errForbidden("附件不可访问")
		}
		vis, err := s.isMediaVisibleTx(ctx, conn, mrow, userID)
		if err != nil {
			return nil, err
		}
		if !vis {
			return nil, errForbidden("附件不可访问")
		}
		if kind == "trip" && !strings.HasPrefix(mrow.Mime, "image/") {
			return nil, errValidation("旅记只支持图片附件")
		}
	}
	if len(uniqueMids) > 0 {
		if err := s.markAttachedTx(ctx, conn, uniqueMids, zoneForKind(kind, body)); err != nil {
			return nil, err
		}
	}

	if aid := stringOrEmpty(body["album"]); aid != "" {
		var aRow store.RecordRow
		qerr := conn.QueryRowContext(
			ctx,
			"SELECT id, kind, author, body, created, updated, deleted, published, client_id FROM records WHERE id=? AND kind='album' AND deleted IS NULL",
			aid,
		).Scan(&aRow.ID, &aRow.Kind, &aRow.Author, &aRow.Body, &aRow.Created, &aRow.Updated, &aRow.Deleted, &aRow.Published, &aRow.ClientID)
		if errors.Is(qerr, sql.ErrNoRows) || (qerr == nil && !isVisibleRow(aRow, userID)) {
			return nil, errValidation("相册不存在")
		}
		if qerr != nil {
			return nil, qerr
		}
	}

	if kind == "surprise" {
		val, ok := strictFiniteFloat(body["publish_at"])
		if !ok || !(val > nowSec && val < nowSec+50*366*86400) {
			return nil, errValidation("请选择未来的公开时间")
		}
	} else {
		delete(body, "publish_at")
	}

	return body, nil
}

func mergeRecordEdit(base, proposed, current map[string]any) (map[string]any, error) {
	if base == nil || jsonDeepEqual(base, current) {
		return proposed, nil
	}
	merged := make(map[string]any, len(current)+len(proposed))
	for k, v := range current {
		merged[k] = v
	}
	keys := make(map[string]struct{}, len(base)+len(proposed))
	for k := range base {
		keys[k] = struct{}{}
	}
	for k := range proposed {
		keys[k] = struct{}{}
	}
	for k := range keys {
		prevVal, hasPrev := base[k]
		propVal, hasProp := proposed[k]
		if hasPrev == hasProp && (!hasPrev || jsonDeepEqual(prevVal, propVal)) {
			continue
		}
		currVal, hasCurr := current[k]
		sameAsPrev := hasCurr == hasPrev && (!hasCurr || jsonDeepEqual(currVal, prevVal))
		sameAsProp := hasCurr == hasProp && (!hasCurr || jsonDeepEqual(currVal, propVal))
		if !sameAsPrev && !sameAsProp {
			return nil, errConflict("对方也修改了同一项，请保留你的修改，刷新后核对再保存")
		}
		if !hasProp {
			delete(merged, k)
		} else {
			merged[k] = propVal
		}
	}
	return merged, nil
}

func (s *Service) loadRelatedTx(ctx context.Context, conn *sql.Conn, rid string, mediaIDs []string) (*store.RelatedData, error) {
	rel := emptyRelatedData()
	lRows, err := conn.QueryContext(ctx, "SELECT user_id FROM likes WHERE record_id=?", rid)
	if err == nil {
		for lRows.Next() {
			var uid string
			if lRows.Scan(&uid) == nil {
				rel.Likes[rid] = append(rel.Likes[rid], uid)
			}
		}
		_ = lRows.Close()
	}
	cRows, err := conn.QueryContext(ctx, "SELECT id, record_id, author, content, created FROM comments WHERE record_id=? ORDER BY created", rid)
	if err == nil {
		for cRows.Next() {
			var cm model.Comment
			var cr float64
			if cRows.Scan(&cm.ID, &cm.RecordID, &cm.Author, &cm.Content, &cr) == nil {
				cm.Created = model.JSONFloat(cr)
				rel.Comments[rid] = append(rel.Comments[rid], cm)
			}
		}
		_ = cRows.Close()
	}
	aRows, err := conn.QueryContext(ctx, "SELECT record_id, author, content FROM answers WHERE record_id=?", rid)
	if err == nil {
		for aRows.Next() {
			var an model.Answer
			if aRows.Scan(&an.RecordID, &an.Author, &an.Content) == nil {
				rel.Answers[rid] = append(rel.Answers[rid], an)
			}
		}
		_ = aRows.Close()
	}
	chRows, err := conn.QueryContext(ctx, "SELECT record_id, author, day FROM checks WHERE record_id=? ORDER BY day DESC", rid)
	if err == nil {
		for chRows.Next() {
			var ch model.Check
			if chRows.Scan(&ch.RecordID, &ch.Author, &ch.Day) == nil {
				rel.Checks[rid] = append(rel.Checks[rid], ch)
			}
		}
		_ = chRows.Close()
	}
	if len(mediaIDs) > 0 {
		marks := strings.TrimSuffix(strings.Repeat("?,", len(mediaIDs)), ",")
		args := make([]any, len(mediaIDs))
		for i, m := range mediaIDs {
			args[i] = m
		}
		mRows, err := conn.QueryContext(ctx, "SELECT id, name, mime, size, status, preview FROM media WHERE id IN ("+marks+")", args...)
		if err == nil {
			for mRows.Next() {
				var ms model.MediaSummary
				var pv sql.NullString
				if mRows.Scan(&ms.ID, &ms.Name, &ms.Mime, &ms.Size, &ms.Status, &pv) == nil {
					if pv.Valid {
						p := pv.String
						ms.Preview = &p
					}
					rel.Media[ms.ID] = ms
				}
			}
			_ = mRows.Close()
		}
	}
	return rel, nil
}

// CreateRecord implements POST /api/records.
func (s *Service) CreateRecord(ctx context.Context, user store.UserRow, kind string, body map[string]any, clientID *string, nowSec float64) (*model.RecordResponse, error) {
	if kind == "period" {
		if clientID != nil && *clientID != "" {
			if existing, err := s.store.FindPeriodByClientID(ctx, user.ID, *clientID); err != nil {
				return nil, err
			} else if existing != nil {
				raw, _, err := s.decodeBody(existing.ID, existing.Kind, existing.Body)
				if err != nil {
					return nil, err
				}
				item := serializePeriodRecord(*existing, raw)
				return &item, nil
			}
		}
		var cleaned map[string]any
		if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			var cerr error
			cleaned, cerr = s.cleanRecordBodyTx(ctx, conn, "period", body, user.ID, nil, nowSec)
			return cerr
		}); err != nil {
			return nil, err
		}
		rid := store.NewUUIDHex()
		encoded, err := s.encodeRecordBody("period", rid, cleaned)
		if err != nil {
			return nil, err
		}
		prow, err := s.store.InsertPeriodRecord(ctx, rid, user.ID, encoded, clientID, nowSec)
		if err != nil {
			return nil, err
		}
		if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			if err := store.BumpSharedTx(ctx, conn, false); err != nil {
				return err
			}
			return store.InsertNoticeTx(ctx, conn, "activity", buildRecordNoticeTitle("period", cleaned, "", ""), rid, user.ID, "", "", nowSec)
		}); err != nil {
			return nil, err
		}
		raw, err := marshalCompactNoEscape(cleaned)
		if err != nil {
			return nil, err
		}
		item := serializePeriodRecord(*prow, json.RawMessage(raw))
		return &item, nil
	}

	var out *model.RecordResponse
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if clientID != nil && *clientID != "" {
			var existing store.RecordRow
			qerr := conn.QueryRowContext(
				ctx,
				`SELECT id, kind, author, body, created, updated, deleted, published, client_id
				 FROM records WHERE author=? AND client_id=?`,
				user.ID, *clientID,
			).Scan(&existing.ID, &existing.Kind, &existing.Author, &existing.Body, &existing.Created, &existing.Updated, &existing.Deleted, &existing.Published, &existing.ClientID)
			if qerr == nil {
				decodedRaw, bodyMap, err := s.decodeBody(existing.ID, existing.Kind, existing.Body)
				if err != nil {
					return err
				}
				rel, err := s.loadRelatedTx(ctx, conn, existing.ID, extractMediaIDs(bodyMap))
				if err != nil {
					return err
				}
				item, err := s.serializeMainRecord(existing, decodedRaw, bodyMap, user.ID, rel)
				if err != nil {
					return err
				}
				out = &item
				return nil
			} else if !errors.Is(qerr, sql.ErrNoRows) {
				return qerr
			}
		}

		cleaned, err := s.cleanRecordBodyTx(ctx, conn, kind, body, user.ID, nil, nowSec)
		if err != nil {
			return err
		}
		rid := store.NewUUIDHex()
		encoded, err := s.encodeRecordBody(kind, rid, cleaned)
		if err != nil {
			return err
		}
		var pubArg any
		if _, isPriv := privateKinds[kind]; !isPriv {
			pubArg = nowSec
		}
		var cidArg any
		if clientID != nil {
			cidArg = *clientID
		}
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO records VALUES (?,?,?,?,?,?,NULL,?,?)",
			rid, kind, user.ID, encoded, nowSec, nowSec, pubArg, cidArg,
		); err != nil {
			return err
		}

		_, isPriv := privateKinds[kind]
		isPersonalLedger := kind == "ledger" && stringOrEmpty(cleaned["scope"]) == "personal"
		if !isPriv && !isPersonalLedger {
			event := "activity"
			var title string
			switch kind {
			case "chat":
				event = "chat"
				if cleaned["watch_invite"] != nil {
					title = "TA 邀请你一起看视频，快来"
				} else {
					title = "收到一条新消息"
				}
			case "note":
				event = "note"
				title = "对方留了一条留言"
			default:
				firstMime, albumName := s.noticeMetaTx(ctx, conn, cleaned)
				title = buildRecordNoticeTitle(kind, cleaned, firstMime, albumName)
			}
			if err := store.InsertNoticeTx(ctx, conn, event, title, rid, user.ID, "", "", nowSec); err != nil {
				return err
			}
		}

		row, err := store.GetRecordTx(ctx, conn, rid)
		if err != nil {
			return err
		}
		rawPlain, err := marshalCompactNoEscape(cleaned)
		if err != nil {
			return err
		}
		rel, err := s.loadRelatedTx(ctx, conn, rid, extractMediaIDs(cleaned))
		if err != nil {
			return err
		}
		item, err := s.serializeMainRecord(*row, json.RawMessage(rawPlain), cleaned, user.ID, rel)
		if err != nil {
			return err
		}
		out = &item
		return nil
	})
	if err == nil {
		s.wakeDelivery()
	}
	return out, err
}

// UpdateRecord implements PUT /api/records/{rid}.
func (s *Service) UpdateRecord(ctx context.Context, user store.UserRow, rid, kind string, body, baseBody map[string]any, nowSec float64) (*model.RecordResponse, error) {
	if prow, err := s.store.GetPeriodRecordByID(ctx, rid); err != nil {
		return nil, err
	} else if prow != nil {
		if kind != "period" {
			return nil, errValidation("已发布内容不能改变可见范围，请另建记录")
		}
		_, oldBody, err := s.decodeBody(prow.ID, prow.Kind, prow.Body)
		if err != nil {
			return nil, err
		}
		var cleaned map[string]any
		if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			var cerr error
			cleaned, cerr = s.cleanRecordBodyTx(ctx, conn, "period", body, user.ID, oldBody, nowSec)
			return cerr
		}); err != nil {
			return nil, err
		}
		encoded, err := s.encodeRecordBody("period", rid, cleaned)
		if err != nil {
			return nil, err
		}
		updated, err := s.store.UpdatePeriodRecord(ctx, rid, encoded, nowSec)
		if err != nil {
			return nil, err
		}
		if err := s.bumpSharedStandalone(ctx); err != nil {
			return nil, err
		}
		rawPlain, err := marshalCompactNoEscape(cleaned)
		if err != nil {
			return nil, err
		}
		item := serializePeriodRecord(*updated, json.RawMessage(rawPlain))
		return &item, nil
	}

	var out *model.RecordResponse
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, true)
		if err != nil {
			return err
		}
		validDraftPub := row.Kind == "draft" && (kind == "post" || kind == "diary" || kind == "surprise")
		if kind != row.Kind && !validDraftPub {
			return errValidation("已发布内容不能改变可见范围，请另建记录")
		}
		_, oldBody, err := s.decodeBody(row.ID, row.Kind, row.Body)
		if err != nil {
			return err
		}
		proposed := body
		if kind == row.Kind && kind != "trip" {
			proposed, err = mergeRecordEdit(baseBody, proposed, oldBody)
			if err != nil {
				return err
			}
		}
		cleaned, err := s.cleanRecordBodyTx(ctx, conn, kind, proposed, user.ID, oldBody, nowSec)
		if err != nil {
			return err
		}
		if kind == "period" && row.Author != user.ID {
			if prevSh, exists := oldBody["shared"]; exists {
				cleaned["shared"] = prevSh
			} else {
				cleaned["shared"] = true
			}
		}
		if kind == "album" && row.Author != user.ID {
			oldMode := stringOrEmpty(oldBody["lock_mode"])
			if (oldMode == "shared" || oldMode == "personal") && stringOrEmpty(cleaned["lock_mode"]) != oldMode {
				return errForbidden("只有相册创建者可以修改加密保护模式")
			}
		}

		var pubArg any
		if row.Kind == "draft" && kind == "post" {
			pubArg = nowSec
		} else if row.Published.Valid {
			pubArg = row.Published.Float64
		}

		encoded, err := s.encodeRecordBody(kind, rid, cleaned)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			"UPDATE records SET kind=?, body=?, updated=?, published=? WHERE id=?",
			kind, encoded, nowSec, pubArg, rid,
		); err != nil {
			return err
		}

		newMedia := extractMediaIDs(cleaned)
		oldMedia := extractMediaIDs(oldBody)
		removed := make(map[string]struct{})
		for _, mid := range oldMedia {
			if !slices.Contains(newMedia, mid) {
				removed[mid] = struct{}{}
			}
		}
		if len(removed) > 0 {
			shared, err := s.findSharedMidsExcludingTx(ctx, conn, rid, removed)
			if err != nil {
				return err
			}
			for mid := range removed {
				if _, still := shared[mid]; !still {
					if _, err := conn.ExecContext(ctx, "UPDATE media SET attached=0 WHERE id=?", mid); err != nil {
						return err
					}
				}
			}
		}

		if row.Kind == "draft" && kind == "post" {
			firstMime, albumName := s.noticeMetaTx(ctx, conn, cleaned)
			title := buildRecordNoticeTitle("post", cleaned, firstMime, albumName)
			if err := store.InsertNoticeTx(ctx, conn, "activity", title, rid, user.ID, "", "", nowSec); err != nil {
				return err
			}
		}

		refreshed, err := store.GetRecordTx(ctx, conn, rid)
		if err != nil {
			return err
		}
		rawPlain, err := marshalCompactNoEscape(cleaned)
		if err != nil {
			return err
		}
		rel, err := s.loadRelatedTx(ctx, conn, rid, newMedia)
		if err != nil {
			return err
		}
		item, err := s.serializeMainRecord(*refreshed, json.RawMessage(rawPlain), cleaned, user.ID, rel)
		if err != nil {
			return err
		}
		out = &item
		return nil
	})
	return out, err
}
