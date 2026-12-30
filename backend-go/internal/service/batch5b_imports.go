package service

import (
	"archive/zip"
	"bytes"
	"context"
	"database/sql"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	impMaxMessages       = 200_000
	impMaxZipEntries     = 5000
	impMaxZipUnpacked    = 100 * 1024 * 1024
	impMaxZipMemberBytes = 30 * 1024 * 1024
	impMaxImages         = 2000
)

var (
	impTSPart      = `\d{4}[-/年.]\d{1,2}[-/月.]\d{1,2}[日号]?(?:[ T]\d{1,2}:\d{1,2}(?::\d{1,2})?)?`
	impHeadTSFirst = regexp.MustCompile(`^\[?(` + impTSPart + `)\]?\s+(\S.*?)\s*$`)
	impHeadWho1st  = regexp.MustCompile(`^(\S.*?)\s+\[?(` + impTSPart + `)\]?\s*$`)
	impObjHintRe   = regexp.MustCompile(`^消息对象[:：]\s*(.+)$`)
	impDashesRe    = regexp.MustCompile(`^-{5,}$`)
	impTSNormRe    = regexp.MustCompile(`[年月./]`)
	impTSDropRe    = regexp.MustCompile(`[日号]`)
	impMultiSpRe   = regexp.MustCompile(`\s+`)
	impUnixRe      = regexp.MustCompile(`^\d{9,13}$`)

	impPlatforms = map[string]bool{"auto": true, "wechat": true, "qq": true, "douyin": true}
	impImgExts   = map[string]string{
		".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
		".gif": "image/gif", ".webp": "image/webp", ".bmp": "image/bmp",
	}

	impKindMarks = []struct {
		re   *regexp.Regexp
		kind string
	}{
		{regexp.MustCompile(`\[(图片|照片|图像)\]`), "image"},
		{regexp.MustCompile(`\[(语音|语音消息)\]`), "voice"},
		{regexp.MustCompile(`\[(视频|视频消息)\]`), "video"},
		{regexp.MustCompile(`(?i)\[(表情|动画表情|贴纸|sticker)\]`), "sticker"},
		{regexp.MustCompile(`\[(语音通话|视频通话|红包|转账|链接|文件|位置|名片|小程序|撤回了一条消息)\]`), "system"},
		{regexp.MustCompile(`(?i)\.(jpg|jpeg|png|gif|webp|heic|bmp)$`), "image"},
		{regexp.MustCompile(`(?i)\.(mp4|mov|webm|mkv|avi)$`), "video"},
		{regexp.MustCompile(`(?i)\.(amr|mp3|wav|m4a|aac|silk|ogg)$`), "voice"},
	}

	impColAliases = map[string]map[string]bool{
		"time":    {"时间": true, "time": true, "date": true, "send_time": true, "msg_time": true, "msgtime": true, "发送时间": true, "日期时间": true, "strtime": true},
		"sender":  {"发送人": true, "发送者": true, "发言人": true, "sender": true, "from": true, "nickname": true, "name": true, "昵称": true, "talker": true, "author": true, "发送方": true, "talkername": true},
		"content": {"内容": true, "消息": true, "content": true, "message": true, "msg": true, "text": true, "消息内容": true, "消息文本": true, "strcontent": true},
		"kind":    {"类型": true, "type": true, "msgtype": true, "content_type": true, "消息类型": true, "localtype": true},
	}

	impKindTable = map[string]string{
		"1": "text", "text": "text", "文本": "text", "文字": "text", "0": "text",
		"3": "image", "image": "image", "图片": "image", "照片": "image", "pic": "image",
		"34": "voice", "voice": "voice", "语音": "voice", "audio": "voice", "声音": "voice",
		"43": "video", "video": "video", "视频": "video",
		"47": "sticker", "sticker": "sticker", "表情": "sticker", "emoji": "sticker",
		"system": "system", "系统": "system", "通知": "system", "10000": "system",
	}
)

type impMessage struct {
	Sender     string   `json:"sender"`
	Content    string   `json:"content"`
	SentAt     *float64 `json:"sent_at"`
	Kind       string   `json:"kind"`
	MediaName  string   `json:"media_name,omitempty"`
	MediaID    string   `json:"media_id,omitempty"`
	mediaBytes []byte
}

func decodeImportBytes(raw []byte) string {
	raw = bytes.TrimPrefix(raw, []byte{0xef, 0xbb, 0xbf})
	if utf8.Valid(raw) {
		return string(raw)
	}
	return strings.ToValidUTF8(string(raw), "\ufffd")
}

func parseImportTS(text string) *float64 {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil
	}
	s := impTSNormRe.ReplaceAllString(text, "-")
	s = impTSDropRe.ReplaceAllString(s, "")
	s = strings.ReplaceAll(s, "T", " ")
	s = strings.TrimSpace(impMultiSpRe.ReplaceAllString(s, " "))
	for _, layout := range []string{"2006-1-2 15:4:5", "2006-1-2 15:4", "2006-1-2"} {
		if t, err := time.ParseInLocation(layout, s, time.Local); err == nil {
			v := float64(t.Unix())
			return &v
		}
	}
	if impUnixRe.MatchString(s) {
		val, err := strconv.ParseInt(s, 10, 64)
		if err == nil {
			v := float64(val)
			if len(s) > 10 {
				v = float64(val) / 1000.0
			}
			return &v
		}
	}
	return nil
}

func detectImportKind(content string) string {
	for _, km := range impKindMarks {
		if km.re.MatchString(content) {
			return km.kind
		}
	}
	return "text"
}

func mapImportKind(raw string) string {
	if k, ok := impKindTable[strings.ToLower(strings.TrimSpace(raw))]; ok {
		return k
	}
	return "text"
}

func parseImportText(text string) ([]impMessage, *string) {
	var msgs []impMessage
	var cur *impMessage
	var hint *string
	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	for _, rawLine := range lines {
		line := strings.TrimRight(rawLine, " \t\r")
		stripped := strings.TrimSpace(line)
		if stripped == "" || strings.HasPrefix(stripped, "=") || impDashesRe.MatchString(stripped) {
			continue
		}
		if m := impObjHintRe.FindStringSubmatch(stripped); len(m) >= 2 {
			h := strings.TrimSpace(m[1])
			hint = &h
			continue
		}
		var tsStr, who string
		if m := impHeadTSFirst.FindStringSubmatch(stripped); len(m) >= 3 {
			tsStr, who = m[1], m[2]
		} else if m := impHeadWho1st.FindStringSubmatch(stripped); len(m) >= 3 {
			who, tsStr = m[1], m[2]
		}
		if tsStr != "" {
			if ts := parseImportTS(tsStr); ts != nil {
				if cur != nil {
					msgs = append(msgs, *cur)
				}
				cur = &impMessage{
					Sender: truncateRunes(strings.TrimSpace(who), 50),
					SentAt: ts,
				}
				continue
			}
		}
		if cur != nil {
			if cur.Content != "" {
				cur.Content += "\n"
			}
			cur.Content += line
		}
	}
	if cur != nil {
		msgs = append(msgs, *cur)
	}
	return msgs, hint
}

func mapImportCols(headers []string) map[string]int {
	mapping := make(map[string]int)
	for idx, h := range headers {
		key := strings.ToLower(strings.TrimSpace(h))
		for canon, aliases := range impColAliases {
			if aliases[key] {
				if _, exists := mapping[canon]; !exists {
					mapping[canon] = idx
				}
			}
		}
	}
	return mapping
}

func parseImportCSV(text string) []impMessage {
	for _, delim := range []rune{',', '\t', ';'} {
		r := csv.NewReader(strings.NewReader(text))
		r.Comma = delim
		r.FieldsPerRecord = -1
		r.LazyQuotes = true
		rows, err := r.ReadAll()
		if err != nil || len(rows) < 2 {
			continue
		}
		cols := mapImportCols(rows[0])
		ci, hasContent := cols["content"]
		if !hasContent {
			continue
		}
		var msgs []impMessage
		for _, row := range rows[1:] {
			if ci >= len(row) {
				continue
			}
			content := strings.TrimSpace(row[ci])
			if content == "" {
				continue
			}
			sender := "对方"
			if si, ok := cols["sender"]; ok && si < len(row) {
				if sv := strings.TrimSpace(row[si]); sv != "" {
					sender = sv
				}
			}
			var sentAt *float64
			if ti, ok := cols["time"]; ok && ti < len(row) {
				sentAt = parseImportTS(row[ti])
			}
			kind := ""
			if ki, ok := cols["kind"]; ok && ki < len(row) {
				kind = mapImportKind(row[ki])
			}
			msgs = append(msgs, impMessage{
				Sender:  truncateRunes(sender, 50),
				Content: content,
				SentAt:  sentAt,
				Kind:    kind,
			})
		}
		return msgs
	}
	return nil
}

func parseImportJSON(text string) []impMessage {
	var parsed any
	if err := json.Unmarshal([]byte(text), &parsed); err != nil {
		return nil
	}
	var list []any
	if m, ok := parsed.(map[string]any); ok {
		for _, k := range []string{"messages", "data", "records", "list"} {
			if arr, ok := m[k].([]any); ok && len(arr) > 0 {
				list = arr
				break
			}
		}
	} else if arr, ok := parsed.([]any); ok {
		list = arr
	}
	var msgs []impMessage
	for _, item := range list {
		im, ok := item.(map[string]any)
		if !ok {
			continue
		}
		lower := make(map[string]any, len(im))
		for k, v := range im {
			lower[strings.ToLower(strings.TrimSpace(k))] = v
		}
		pick := func(canon string) any {
			for alias := range impColAliases[canon] {
				if v, ok := lower[alias]; ok && v != nil {
					return v
				}
			}
			return nil
		}
		cVal := pick("content")
		if cVal == nil {
			continue
		}
		content := strings.TrimSpace(fmt.Sprint(cVal))
		if content == "" {
			continue
		}
		sender := "对方"
		if sv := pick("sender"); sv != nil && strings.TrimSpace(fmt.Sprint(sv)) != "" {
			sender = fmt.Sprint(sv)
		}
		var sentAt *float64
		if tv := pick("time"); tv != nil {
			sentAt = parseImportTS(fmt.Sprint(tv))
		}
		kind := ""
		if kv := pick("kind"); kv != nil && strings.TrimSpace(fmt.Sprint(kv)) != "" {
			kind = mapImportKind(fmt.Sprint(kv))
		}
		msgs = append(msgs, impMessage{
			Sender:  truncateRunes(sender, 50),
			Content: content,
			SentAt:  sentAt,
			Kind:    kind,
		})
	}
	return msgs
}

func parseImportFileBytes(filename string, raw []byte) ([]impMessage, *string) {
	text := decodeImportBytes(raw)
	name := strings.ToLower(filename)
	trimmed := strings.TrimLeft(text, " \t\r\n")
	var first byte
	if len(trimmed) > 0 {
		first = trimmed[0]
	}
	var msgs []impMessage
	var hint *string
	if strings.HasSuffix(name, ".json") || first == '[' || first == '{' {
		msgs = parseImportJSON(text)
	}
	if len(msgs) == 0 && (strings.HasSuffix(name, ".csv") || strings.HasSuffix(name, ".tsv")) {
		msgs = parseImportCSV(text)
	}
	if len(msgs) == 0 {
		msgs, hint = parseImportText(text)
	}
	if len(msgs) == 0 && first != '[' && first != '{' {
		msgs = parseImportCSV(text)
	}
	for i := range msgs {
		if msgs[i].Kind == "" {
			msgs[i].Kind = detectImportKind(msgs[i].Content)
		}
	}
	if len(msgs) > impMaxMessages {
		msgs = msgs[:impMaxMessages]
	}
	return msgs, hint
}

func parseImportZip(raw []byte) ([]impMessage, *string, error) {
	zr, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return nil, nil, &DomainError{Status: 422, Detail: "ZIP 文件已损坏，或实际上不是压缩包，请重新导出后再试"}
	}
	if len(zr.File) > impMaxZipEntries {
		return nil, nil, &DomainError{Status: 422, Detail: "ZIP 文件包含过多条目，请拆分或压缩后再导入"}
	}
	var total uint64
	for _, f := range zr.File {
		if f.FileInfo().IsDir() {
			continue
		}
		total += f.UncompressedSize64
	}
	if total > impMaxZipUnpacked {
		return nil, nil, &DomainError{Status: 422, Detail: "ZIP 文件解压后体积过大，请拆分或压缩后再导入"}
	}

	type textEntry struct {
		size uint64
		name string
		data []byte
	}
	images := make(map[string][]byte)
	var texts []textEntry
	imgCount := 0
	for _, f := range zr.File {
		if f.FileInfo().IsDir() {
			continue
		}
		if f.UncompressedSize64 > impMaxZipMemberBytes {
			return nil, nil, &DomainError{Status: 422, Detail: "ZIP 中的单个文件体积过大，请拆分或压缩后再导入"}
		}
		clean := strings.ReplaceAll(f.Name, "\\", "/")
		if strings.HasPrefix(clean, "/") || strings.Contains("/"+clean+"/", "/../") {
			continue
		}
		ext := strings.ToLower(path.Ext(clean))
		_, isImg := impImgExts[ext]
		isTxt := ext == ".txt" || ext == ".csv" || ext == ".json"
		if !isImg && !isTxt {
			continue
		}
		rc, oerr := f.Open()
		if oerr != nil {
			continue
		}
		b, rerr := io.ReadAll(io.LimitReader(rc, impMaxZipMemberBytes+1))
		_ = rc.Close()
		if rerr != nil || len(b) > impMaxZipMemberBytes {
			return nil, nil, &DomainError{Status: 422, Detail: "ZIP 中的单个文件体积过大，请拆分或压缩后再导入"}
		}
		if isImg {
			imgCount++
			if imgCount > impMaxImages {
				return nil, nil, &DomainError{Status: 422, Detail: "ZIP 中的图片数量过多，请拆分或压缩后再导入"}
			}
			images[strings.ToLower(path.Base(clean))] = b
		} else {
			texts = append(texts, textEntry{size: uint64(len(b)), name: f.Name, data: b})
		}
	}
	if len(texts) == 0 {
		return nil, nil, nil
	}
	sort.Slice(texts, func(i, j int) bool { return texts[i].size > texts[j].size })
	msgs, hint := parseImportFileBytes(texts[0].name, texts[0].data)
	for i := range msgs {
		if msgs[i].Kind != "text" && msgs[i].Kind != "image" {
			continue
		}
		lc := strings.ToLower(msgs[i].Content)
		lcNoUS := strings.ReplaceAll(lc, "_", "")
		for fname, data := range images {
			if strings.Contains(lc, fname) || strings.Contains(lcNoUS, strings.ReplaceAll(fname, "_", "")) {
				msgs[i].mediaBytes = data
				msgs[i].MediaName = fname
				msgs[i].Kind = "image"
				delete(images, fname)
				break
			}
		}
	}
	return msgs, hint, nil
}

func summarizeImport(msgs []impMessage) (count int, participants []string, startAt, endAt *float64) {
	count = len(msgs)
	pSet := make(map[string]struct{})
	for _, m := range msgs {
		if m.Sender != "" && m.Sender != "对方" {
			pSet[m.Sender] = struct{}{}
		}
		if m.SentAt != nil {
			v := *m.SentAt
			if startAt == nil || v < *startAt {
				c := v
				startAt = &c
			}
			if endAt == nil || v > *endAt {
				c := v
				endAt = &c
			}
		}
	}
	participants = make([]string, 0, len(pSet))
	for p := range pSet {
		participants = append(participants, p)
	}
	sort.Strings(participants)
	return count, participants, startAt, endAt
}

func sniffImportImageMime(ext string, data []byte) (string, bool) {
	mime, ok := impImgExts[ext]
	if !ok || len(data) < 6 {
		return "", false
	}
	switch mime {
	case "image/jpeg":
		return mime, len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF
	case "image/png":
		return mime, bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'})
	case "image/gif":
		return mime, bytes.HasPrefix(data, []byte("GIF87a")) || bytes.HasPrefix(data, []byte("GIF89a"))
	case "image/webp":
		return mime, len(data) >= 12 && string(data[:4]) == "RIFF" && string(data[8:12]) == "WEBP"
	case "image/bmp":
		return mime, bytes.HasPrefix(data, []byte("BM"))
	}
	return "", false
}

// ImportPreview implements POST /api/imports/preview.
func (s *Service) ImportPreview(ctx context.Context, clientIP, filename string, raw []byte, nowSec float64) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "import", clientIP, 30, 300, nowSec); err != nil {
		return nil, err
	}
	var msgs []impMessage
	var hint *string
	var err error
	if strings.HasSuffix(strings.ToLower(filename), ".zip") {
		msgs, hint, err = parseImportZip(raw)
		if err != nil {
			return nil, err
		}
	} else {
		msgs, hint = parseImportFileBytes(filename, raw)
	}
	if len(msgs) == 0 {
		return nil, errValidation("没有解析到聊天记录，请确认文件里是微信、QQ 或抖音导出的对话内容")
	}
	count, parts, startAt, endAt := summarizeImport(msgs)
	mediaCount := 0
	for _, m := range msgs {
		if len(m.mediaBytes) > 0 {
			mediaCount++
		}
	}
	n := len(msgs)
	if n > 5 {
		n = 5
	}
	sample := make([]impMessage, n)
	copy(sample, msgs[:n])
	return map[string]any{
		"count":        count,
		"participants": parts,
		"start_at":     startAt,
		"end_at":       endAt,
		"title_hint":   hint,
		"sample":       sample,
		"media_count":  mediaCount,
	}, nil
}

// ImportCreate implements POST /api/imports.
func (s *Service) ImportCreate(ctx context.Context, user store.UserRow, clientIP, filename string, raw []byte, platform, title, me string, nowSec float64) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "import", clientIP, 30, 300, nowSec); err != nil {
		return nil, err
	}
	platform = strings.ToLower(strings.TrimSpace(platform))
	if platform == "" {
		platform = "auto"
	}
	if !impPlatforms[platform] {
		return nil, errValidation("不支持的平台")
	}
	var msgs []impMessage
	var hint *string
	var err error
	if strings.HasSuffix(strings.ToLower(filename), ".zip") {
		msgs, hint, err = parseImportZip(raw)
		if err != nil {
			return nil, err
		}
	} else {
		msgs, hint = parseImportFileBytes(filename, raw)
	}
	if len(msgs) == 0 {
		return nil, errValidation("没有解析到聊天记录，请确认文件里是微信、QQ 或抖音导出的对话内容")
	}

	mediaCount := 0
	for i := range msgs {
		data := msgs[i].mediaBytes
		msgs[i].mediaBytes = nil
		if len(data) == 0 {
			continue
		}
		mname := msgs[i].MediaName
		if mname == "" {
			mname = "image.jpg"
		}
		ext := strings.ToLower(path.Ext(mname))
		mime, ok := sniffImportImageMime(ext, data)
		if !ok {
			continue
		}
		mid := store.NewUUIDHex()
		folder := mediaDirAt(s.cfg.DataDir, "chat", mime, nowSec)
		if err := os.MkdirAll(folder, 0o755); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(folder, mid+ext), data, 0o644); err != nil {
			return nil, err
		}
		if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			_, ierr := conn.ExecContext(ctx,
				`INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone) VALUES (?,?,?,?,?,?,?,1,'chat')`,
				mid, user.ID, truncateRunes(path.Base(mname), 200), mime, len(data), ext, nowSec,
			)
			return ierr
		}); err != nil {
			return nil, err
		}
		msgs[i].MediaID = mid
		mediaCount++
	}

	count, parts, startAt, endAt := summarizeImport(msgs)
	if platform == "auto" {
		platform = "wechat"
	}
	finalTitle := strings.TrimSpace(title)
	if finalTitle == "" && hint != nil {
		finalTitle = *hint
	}
	if finalTitle == "" {
		base := filename
		if base == "" {
			base = "聊天记录"
		}
		if idx := strings.LastIndex(base, "."); idx > 0 {
			base = base[:idx]
		}
		finalTitle = base
	}
	finalTitle = truncateRunes(finalTitle, 60)
	finalMe := truncateRunes(strings.TrimSpace(me), 50)
	iid := store.NewUUIDHex()
	partsJSON, _ := marshalCompactNoEscape(parts)

	spaceMap, _ := s.loadSpaceMap(ctx)
	loc := resolveSpaceLocation(spaceMap)

	if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var sArg, eArg any
		if startAt != nil {
			sArg = *startAt
		}
		if endAt != nil {
			eArg = *endAt
		}
		if _, err := conn.ExecContext(ctx,
			`INSERT INTO imports VALUES (?,?,?,?,?,?,?,?,?,?)`,
			iid, platform, finalTitle, user.ID, partsJSON, finalMe, count, sArg, eArg, nowSec,
		); err != nil {
			return err
		}
		stmt, err := conn.PrepareContext(ctx,
			`INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id) VALUES (?,?,?,?,?,?,?,?)`,
		)
		if err != nil {
			return err
		}
		defer stmt.Close()
		for _, m := range msgs {
			var sat any
			dayStr := ""
			if m.SentAt != nil {
				sat = *m.SentAt
				dayStr = time.Unix(int64(*m.SentAt), 0).In(loc).Format("2006-01-02")
			}
			mine := 0
			if finalMe != "" && m.Sender == finalMe {
				mine = 1
			}
			if _, err := stmt.ExecContext(ctx, iid, m.Sender, m.Content, m.Kind, sat, dayStr, mine, m.MediaID); err != nil {
				return err
			}
		}
		return store.InsertNoticeTx(ctx, conn, "activity", "对方导入了一份聊天记录："+finalTitle, "", user.ID, "", "", nowSec)
	}); err != nil {
		return nil, err
	}
	return map[string]any{
		"id":           iid,
		"title":        finalTitle,
		"media_count":  mediaCount,
		"count":        count,
		"participants": parts,
		"start_at":     startAt,
		"end_at":       endAt,
	}, nil
}

// ImportMaxBytes returns configured MAX_IMPORT_MB in bytes (default 50 MiB).
func ImportMaxBytes() int64 {
	mb := 50
	if raw := strings.TrimSpace(os.Getenv("MAX_IMPORT_MB")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			mb = n
		}
	}
	return int64(mb) * 1024 * 1024
}

func isImportConstraintErr(err error) bool {
	var derr *DomainError
	return errors.As(err, &derr)
}
