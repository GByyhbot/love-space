package service

import (
	"archive/zip"
	"context"
	"encoding/json"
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

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	mdLocalTZ      = time.FixedZone("CST", 8*3600)
	mdIllegalRe    = regexp.MustCompile(`[\\/:*?"<>|\x00-\x1f]+`)
	mdMultiSpaceRe = regexp.MustCompile(`\s+`)
	mdTitleMention = regexp.MustCompile(`\[\[([^\[\]]{1,60})\]\]`)
	mdDayRe        = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)

	mdKindLabels = map[string]string{
		"post":          "时光动态",
		"diary":         "私密日记",
		"draft":         "草稿",
		"surprise":      "定时惊喜",
		"anniversary":   "纪念日",
		"wish":          "共同愿望",
		"personal_wish": "个人心愿",
		"mood":          "每日心情",
		"note":          "留言板",
		"question":      "情侣问答",
		"habit":         "共同打卡",
		"chat":          "聊天",
		"album":         "相册",
		"quest":         "恋爱清单",
		"ledger":        "共同账本",
		"period":        "生理期",
		"music":         "音乐",
	}

	pyHTMLEscaper = strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		">", "&gt;",
		`"`, "&quot;",
		"'", "&#x27;",
	)
)

const mdZipRoot = "恋爱空间-第二大脑/"

func htmlEscapePy(s string) string {
	return pyHTMLEscaper.Replace(s)
}

func (s *Service) loadVisibleExportRecords(ctx context.Context, userID string) ([]model.RecordResponse, error) {
	visRows, bodies, err := s.loadAllVisibleRecordsSorted(ctx, userID, true)
	if err != nil {
		return nil, err
	}
	filteredRows := make([]store.RecordRow, 0, len(visRows))
	for i, r := range visRows {
		if r.Kind == "period" && r.Author != userID && !isTruthy(bodies[i]["shared"]) {
			continue
		}
		filteredRows = append(filteredRows, r)
	}
	records, err := s.serializeRecordsBatch(ctx, filteredRows, userID)
	if err != nil {
		return nil, err
	}

	periodRows, err := s.store.QueryPeriodRecords(ctx, store.PeriodRecordQuery{})
	if err != nil {
		return nil, err
	}
	for _, pr := range periodRows {
		raw, _, derr := s.decodeBody(pr.ID, "period", pr.Body)
		if derr != nil {
			continue
		}
		// Match app/period.py:visible(): all non-deleted period.db rows are visible to both partners.
		records = append(records, serializePeriodRecord(pr, raw))
	}

	sort.SliceStable(records, func(i, j int) bool {
		return float64(records[i].Created) < float64(records[j].Created)
	})
	return records, nil
}

func (s *Service) loadMediaMap(ctx context.Context) (map[string]store.MediaFileRow, error) {
	out := make(map[string]store.MediaFileRow)
	db := s.store.MainDB()
	var hasMedia int
	if err := db.QueryRowContext(ctx, `SELECT count(*) FROM sqlite_master WHERE type='table' AND name='media'`).Scan(&hasMedia); err != nil || hasMedia == 0 {
		return out, err
	}
	hasCol := func(col string) bool {
		rows, err := db.QueryContext(ctx, `PRAGMA table_info(media)`)
		if err != nil {
			return false
		}
		defer rows.Close()
		for rows.Next() {
			var cid int
			var name, ctype string
			var notnull int
			var dflt any
			var pk int
			if rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk) == nil && name == col {
				return true
			}
		}
		return false
	}
	zoneSel := "'inbox' AS zone"
	if hasCol("zone") {
		zoneSel = "COALESCE(zone, 'inbox') AS zone"
	}
	musicSel := "'' AS music_file"
	if hasCol("music_file") {
		musicSel = "COALESCE(music_file, '') AS music_file"
	}
	rows, err := db.QueryContext(ctx, `SELECT id, name, mime, ext, created, `+zoneSel+`, `+musicSel+` FROM media`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var m store.MediaFileRow
		if err := rows.Scan(&m.ID, &m.Name, &m.Mime, &m.Ext, &m.Created, &m.Zone, &m.MusicFile); err != nil {
			return nil, err
		}
		out[m.ID] = m
	}
	return out, rows.Err()
}

func (s *Service) loadUsersForExport(ctx context.Context) (map[string]string, []map[string]any, error) {
	nameMap := make(map[string]string)
	users := make([]map[string]any, 0)
	rows, err := s.store.MainDB().QueryContext(ctx, `SELECT id, name FROM users`)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id, name string
		if err := rows.Scan(&id, &name); err != nil {
			return nil, nil, err
		}
		nameMap[id] = name
		users = append(users, map[string]any{"id": id, "name": name})
	}
	return nameMap, users, rows.Err()
}

func (s *Service) loadRawSpaceSetting(ctx context.Context) (any, map[string]any, error) {
	raw, ok, err := s.store.GetSettingRaw(ctx, "space")
	if err != nil {
		return nil, nil, err
	}
	if !ok || len(raw) == 0 {
		return nil, map[string]any{}, nil
	}
	var anyVal any
	if err := json.Unmarshal(raw, &anyVal); err != nil {
		return nil, map[string]any{}, nil
	}
	if m, ok := anyVal.(map[string]any); ok && m != nil {
		return m, m, nil
	}
	return anyVal, map[string]any{}, nil
}

func (s *Service) resolveMediaOriginalPath(m store.MediaFileRow) string {
	filename := m.ID + m.Ext
	if m.Zone == "music" && strings.HasPrefix(m.Mime, "audio/") && m.MusicFile != "" {
		if filepath.Base(m.MusicFile) != m.MusicFile || m.MusicFile == "." || m.MusicFile == ".." {
			return ""
		}
		filename = m.MusicFile
	}

	candidates := make([]string, 0, 6)
	if m.Zone != "" {
		folder := mediaDirAt(s.cfg.DataDir, m.Zone, m.Mime, m.Created)
		candidates = append(candidates, filepath.Join(folder, filename))
		if m.Zone == "music" && strings.HasPrefix(m.Mime, "audio/") && m.MusicFile == "" {
			candidates = append(candidates, filepath.Join(folder, mediaMonthUTC(m.Created), filename))
		}
	}
	candidates = append(candidates, filepath.Join(s.cfg.DataDir, "media", m.ID+m.Ext))
	candidates = append(candidates, legacyMediaPaths(s.cfg.DataDir, m.Mime, m.Created, m.ID+m.Ext)...)
	candidates = append(candidates, filepath.Join(s.cfg.DataDir, "media", "inbox", mediaMonthUTC(m.Created), m.ID+m.Ext))

	for _, p := range candidates {
		if isRegularNoSymlink(p) {
			return p
		}
	}
	return ""
}

func writeFileToZip(zw *zip.Writer, entryName, srcPath string) error {
	f, err := os.Open(srcPath)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return err
	}
	hdr, err := zip.FileInfoHeader(info)
	if err != nil {
		return err
	}
	hdr.Name = entryName
	hdr.Method = zip.Deflate
	w, err := zw.CreateHeader(hdr)
	if err != nil {
		return err
	}
	_, err = io.Copy(w, f)
	return err
}

func parseRecordBodyMap(raw json.RawMessage) map[string]any {
	if len(raw) == 0 {
		return map[string]any{}
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		return map[string]any{}
	}
	return m
}

func extractExportMediaIDs(body map[string]any) []string {
	raw, ok := body["media"]
	if !ok || raw == nil {
		return nil
	}
	switch xs := raw.(type) {
	case []string:
		return xs
	case []any:
		out := make([]string, 0, len(xs))
		for _, v := range xs {
			if s, ok := v.(string); ok {
				out = append(out, s)
			}
		}
		return out
	default:
		return nil
	}
}

// ExportUserArchive implements GET /api/export (app/backups.py:user_export).
func (s *Service) ExportUserArchive(ctx context.Context, user store.UserRow, clientIP string, nowSec float64) (string, error) {
	if err := s.rateLimitOrError(ctx, "export", clientIP, 10, 300, nowSec); err != nil {
		return "", err
	}
	records, err := s.loadVisibleExportRecords(ctx, user.ID)
	if err != nil {
		return "", err
	}
	spaceVal, _, err := s.loadRawSpaceSetting(ctx)
	if err != nil {
		return "", err
	}
	_, users, err := s.loadUsersForExport(ctx)
	if err != nil {
		return "", err
	}
	mediaMap, err := s.loadMediaMap(ctx)
	if err != nil {
		return "", err
	}

	tmpDir := filepath.Join(s.cfg.DataDir, "tmp")
	if err := os.MkdirAll(tmpDir, 0o755); err != nil {
		return "", err
	}
	zipPath := filepath.Join(tmpDir, store.NewUUIDHex()+".zip")
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(zipPath)
		}
	}()

	zf, err := os.Create(zipPath)
	if err != nil {
		return "", err
	}
	zw := zip.NewWriter(zf)

	// 1. records.json
	payload := map[string]any{
		"version": 1,
		"space":   spaceVal,
		"users":   users,
		"records": records,
	}
	recordsJSON, err := marshalCompactNoEscape(payload)
	if err != nil {
		_ = zw.Close()
		_ = zf.Close()
		return "", err
	}
	if w, err := zw.Create("records.json"); err != nil {
		_ = zw.Close()
		_ = zf.Close()
		return "", err
	} else if _, err := io.WriteString(w, recordsJSON); err != nil {
		_ = zw.Close()
		_ = zf.Close()
		return "", err
	}

	// 2. 回忆.html
	var htmlBuf strings.Builder
	htmlBuf.WriteString(`<!doctype html><meta charset="utf-8"><title>我们的回忆</title><style>body{max-width:800px;margin:40px auto;font:16px/1.8 sans-serif;padding:20px}article{border-bottom:1px solid #ddd;padding:20px 0}small{color:#888}</style><h1>我们的回忆</h1>`)
	mediaSet := make(map[string]struct{})
	for _, rec := range records {
		body := parseRecordBodyMap(rec.Body)
		content := strings.ReplaceAll(htmlEscapePy(stringOrEmpty(body["content"])), "\n", "<br>")
		title := stringOrEmpty(body["title"])
		date := stringOrEmpty(body["date"])
		if rec.Kind == "period" {
			if start := stringOrEmpty(body["start"]); start != "" {
				if title == "" {
					title = "经期 " + start
				}
				if date == "" {
					date = start
				}
			}
		}
		mids := extractExportMediaIDs(body)
		attachments := make([]string, 0, len(mids))
		for _, mid := range mids {
			if mid != "" {
				mediaSet[mid] = struct{}{}
			}
			if m, ok := mediaMap[mid]; ok {
				attachments = append(attachments, `<a href="media/`+mid+m.Ext+`">`+htmlEscapePy(m.Name)+`</a>`)
			}
		}
		htmlBuf.WriteString(`<article><small>`)
		htmlBuf.WriteString(htmlEscapePy(rec.Kind))
		htmlBuf.WriteString(` · `)
		htmlBuf.WriteString(htmlEscapePy(date))
		htmlBuf.WriteString(`</small><h2>`)
		htmlBuf.WriteString(htmlEscapePy(title))
		htmlBuf.WriteString(`</h2><p>`)
		htmlBuf.WriteString(content)
		htmlBuf.WriteString(`</p>`)
		htmlBuf.WriteString(strings.Join(attachments, " · "))
		htmlBuf.WriteString(`</article>`)
	}
	if w, err := zw.Create("回忆.html"); err != nil {
		_ = zw.Close()
		_ = zf.Close()
		return "", err
	} else if _, err := io.WriteString(w, htmlBuf.String()); err != nil {
		_ = zw.Close()
		_ = zf.Close()
		return "", err
	}

	// 3. media/<mid><ext>
	sortedMids := make([]string, 0, len(mediaSet))
	for mid := range mediaSet {
		sortedMids = append(sortedMids, mid)
	}
	sort.Strings(sortedMids)
	for _, mid := range sortedMids {
		m, ok := mediaMap[mid]
		if !ok {
			continue
		}
		src := s.resolveMediaOriginalPath(m)
		if src == "" {
			continue
		}
		if err := writeFileToZip(zw, "media/"+mid+m.Ext, src); err != nil {
			_ = zw.Close()
			_ = zf.Close()
			return "", err
		}
	}

	if err := zw.Close(); err != nil {
		_ = zf.Close()
		return "", err
	}
	if err := zf.Close(); err != nil {
		return "", err
	}
	cleanup = false
	return zipPath, nil
}

// ── Markdown second-brain export (app/markdown_export.py) ───────────────────

type mdMediaLink struct {
	name string
	mime string
}

type mdMediaFile struct {
	src     string
	arcName string
}

type mdEntry struct {
	rec   *model.RecordResponse
	body  map[string]any
	day   string
	path  string
	title string
}

type mdTextFile struct {
	relPath string
	content string
}

func mdSafe(text string, limit int) string {
	s := mdIllegalRe.ReplaceAllString(text, "_")
	s = strings.TrimSpace(s)
	s = strings.Trim(s, ".")
	s = mdMultiSpaceRe.ReplaceAllString(s, " ")
	runes := []rune(s)
	if len(runes) > limit {
		s = string(runes[:limit])
	}
	s = strings.TrimRight(s, " .")
	if s == "" {
		return "未命名"
	}
	return s
}

func mdLocalTime(created float64) time.Time {
	sec := int64(created)
	nsec := int64((created - float64(sec)) * 1e9)
	return time.Unix(sec, nsec).In(mdLocalTZ)
}

func mdKindLabel(kind string) string {
	if lbl, ok := mdKindLabels[kind]; ok {
		return lbl
	}
	return kind
}

func mdTitle(rec model.RecordResponse, body map[string]any) string {
	if t := strings.TrimSpace(stringOrEmpty(body["title"])); t != "" {
		return t
	}
	if rec.Kind == "period" {
		if start := stringOrEmpty(body["start"]); start != "" {
			return "经期 " + start
		}
	}
	if content := strings.TrimSpace(stringOrEmpty(body["content"])); content != "" {
		firstLine := strings.SplitN(content, "\n", 2)[0]
		firstLine = strings.TrimRight(firstLine, "\r")
		runes := []rune(firstLine)
		if len(runes) > 40 {
			return string(runes[:40])
		}
		return firstLine
	}
	if emoji := stringOrEmpty(body["emoji"]); emoji != "" {
		return emoji + " 心情"
	}
	return mdKindLabel(rec.Kind)
}

func mdDay(rec model.RecordResponse, body map[string]any) string {
	d := strings.TrimSpace(stringOrEmpty(body["date"]))
	if d == "" {
		d = strings.TrimSpace(stringOrEmpty(body["start"]))
	}
	if mdDayRe.MatchString(d) {
		return d
	}
	return mdLocalTime(float64(rec.Created)).Format("2006-01-02")
}

func mdYAML(text string) string {
	s := strings.ReplaceAll(text, `"`, `'`)
	s = strings.ReplaceAll(s, "\n", " ")
	return `"` + s + `"`
}

func mdPosixRel(target, current string) string {
	base := path.Dir(current)
	tClean := path.Clean("/" + target)
	bClean := path.Clean("/" + base)
	tParts := strings.Split(strings.TrimPrefix(tClean, "/"), "/")
	bParts := strings.Split(strings.TrimPrefix(bClean, "/"), "/")
	if len(bParts) == 1 && bParts[0] == "" {
		bParts = nil
	}
	if len(tParts) == 1 && tParts[0] == "" {
		tParts = nil
	}
	i := 0
	for i < len(tParts) && i < len(bParts) && tParts[i] == bParts[i] {
		i++
	}
	rel := make([]string, 0, (len(bParts)-i)+(len(tParts)-i))
	for j := i; j < len(bParts); j++ {
		rel = append(rel, "..")
	}
	rel = append(rel, tParts[i:]...)
	if len(rel) == 0 {
		return "."
	}
	return strings.Join(rel, "/")
}

func mdLinkify(text string, titleMap map[string]string, currentPath string) string {
	return mdTitleMention.ReplaceAllStringFunc(text, func(m string) string {
		sub := mdTitleMention.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		t := strings.TrimSpace(sub[1])
		target, ok := titleMap[t]
		if !ok {
			return m
		}
		return fmt.Sprintf("[%s](%s)", t, mdPosixRel(target, currentPath))
	})
}

func mdFormatAmount(v any) float64 {
	switch x := v.(type) {
	case float64:
		return x
	case int:
		return float64(x)
	case int64:
		return float64(x)
	case json.Number:
		f, _ := x.Float64()
		return f
	case string:
		f, _ := strconv.ParseFloat(strings.TrimSpace(x), 64)
		return f
	default:
		return 0
	}
}

func mdStrOrDefault(v any, def string) string {
	if v == nil {
		return def
	}
	switch x := v.(type) {
	case string:
		if x == "" {
			return def
		}
		return x
	case float64:
		if x == 0 {
			return def
		}
		if x == float64(int64(x)) {
			return strconv.FormatInt(int64(x), 10)
		}
		return strconv.FormatFloat(x, 'f', -1, 64)
	case int:
		if x == 0 {
			return def
		}
		return strconv.Itoa(x)
	case int64:
		if x == 0 {
			return def
		}
		return strconv.FormatInt(x, 10)
	case bool:
		if !x {
			return def
		}
		return "True"
	default:
		s := fmt.Sprint(x)
		if s == "" {
			return def
		}
		return s
	}
}

type mdLinkTarget struct {
	label string
	other string
	title string
}

func mdRenderRecord(rec model.RecordResponse, body map[string]any, authors map[string]string, mediaLinks map[string]mdMediaLink, prevNext []mdLinkTarget, sameDay [][2]string, curPath string, titleMap map[string]string) string {
	title := mdTitle(rec, body)
	authorName := authors[rec.Author]
	if authorName == "" {
		authorName = "未知"
	}
	out := []string{
		"---",
		"title: " + mdYAML(title),
		"kind: " + rec.Kind,
		"kind_label: " + mdKindLabel(rec.Kind),
		"date: " + mdDay(rec, body),
		"author: " + mdYAML(authorName),
		"created: " + mdLocalTime(float64(rec.Created)).Format("2006-01-02T15:04:05-07:00"),
		"record: " + rec.ID,
		"---",
		"",
		"# " + title,
		"",
	}

	if emoji := stringOrEmpty(body["emoji"]); emoji != "" {
		out = append(out, "**心情**："+emoji, "")
	}
	if rec.Kind != "personal_wish" {
		if content := strings.TrimSpace(stringOrEmpty(body["content"])); content != "" {
			out = append(out, mdLinkify(content, titleMap, curPath), "")
		}
	}
	if note := stringOrEmpty(body["note"]); strings.TrimSpace(note) != "" && note != stringOrEmpty(body["content"]) {
		out = append(out, "> "+note, "")
	}
	if date := stringOrEmpty(body["date"]); date != "" {
		extra := ""
		if isTruthy(body["annual"]) {
			extra = " （每年重复）"
		}
		out = append(out, "- 日期："+date+extra)
	}
	switch rec.Kind {
	case "wish":
		status := "还在期待"
		if isTruthy(body["done"]) {
			status = "已实现"
		}
		out = append(out, "- 状态："+status)
	case "quest":
		status := "还没做"
		if isTruthy(body["done"]) {
			status = "已完成"
		}
		cat := stringOrEmpty(body["category"])
		if cat == "" {
			cat = "日常"
		}
		out = append(out, "- 状态："+status, "- 分类："+cat)
	case "ledger":
		amount := mdFormatAmount(body["amount"])
		cat := stringOrEmpty(body["category"])
		if cat == "" {
			cat = "其他"
		}
		out = append(out, fmt.Sprintf("- 金额：¥%.2f", amount), "- 分类："+cat)
	case "period":
		out = append(out,
			"- 开始："+mdStrOrDefault(body["start"], "—"),
			"- 经期："+mdStrOrDefault(body["length"], "5")+" 天",
		)
		if isTruthy(body["cycle"]) {
			out = append(out, "- 周期："+mdStrOrDefault(body["cycle"], "")+" 天")
		}
		if flow := stringOrEmpty(body["flow"]); flow != "" {
			out = append(out, "- 经量："+flow)
		}
		if syms, ok := body["symptoms"].([]any); ok && len(syms) > 0 {
			parts := make([]string, 0, len(syms))
			for _, sym := range syms {
				parts = append(parts, fmt.Sprint(sym))
			}
			out = append(out, "- 症状："+strings.Join(parts, "、"))
		}
		shared := "否（仅自己可见）"
		if isTruthy(body["shared"]) {
			shared = "是"
		}
		out = append(out, "- 共享给 TA："+shared)
	case "habit":
		out = append(out, fmt.Sprintf("- 打卡：%d 次", len(rec.Checks)))
		if len(rec.Checks) > 0 {
			daySet := make(map[string]struct{})
			for _, c := range rec.Checks {
				if c.Day != "" {
					daySet[c.Day] = struct{}{}
				}
			}
			if len(daySet) > 0 {
				days := make([]string, 0, len(daySet))
				for d := range daySet {
					days = append(days, d)
				}
				sort.Strings(days)
				out = append(out, "- 打卡日期："+strings.Join(days, "、"))
			}
		}
	case "question":
		if len(rec.Answers) > 0 {
			out = append(out, "", "## 回答")
			for _, ans := range rec.Answers {
				who := authors[ans.Author]
				if who == "" {
					who = "?"
				}
				out = append(out, "**"+who+"**："+strings.TrimSpace(ans.Content), "")
			}
		}
		if rec.HasAnswers && rec.AnswerCount < 2 {
			out = append(out, "> 另一方的回答还没揭晓，导出时只有你自己的答案。", "")
		}
	case "personal_wish":
		// 带密码的心愿永远只导标题：严禁把密文或明文内容写入 Markdown
		out = append(out, "> 内容受独立密码保护，不写入 Markdown 导出；请在 App 内输入密码查看。", "")
	}

	if len(out) > 0 && out[len(out)-1] != "" {
		out = append(out, "")
	}

	mids := extractExportMediaIDs(body)
	var attachments []mdMediaLink
	for _, mid := range mids {
		if ml, ok := mediaLinks[mid]; ok {
			attachments = append(attachments, ml)
		}
	}
	if len(attachments) > 0 {
		out = append(out, "## 附件", "")
		for _, ml := range attachments {
			link := mdPosixRel("media/"+ml.name, curPath)
			if strings.HasPrefix(ml.mime, "image/") {
				out = append(out, fmt.Sprintf("![%s](%s)", ml.name, link))
			} else {
				out = append(out, fmt.Sprintf("- [%s](%s)", ml.name, link))
			}
		}
		out = append(out, "")
	}

	if len(prevNext) > 0 {
		out = append(out, "## 同类前后", "")
		for _, pn := range prevNext {
			if pn.other != "" {
				out = append(out, fmt.Sprintf("- %s：[%s](%s)", pn.label, pn.title, mdPosixRel(pn.other, curPath)))
			} else {
				out = append(out, fmt.Sprintf("- %s：—", pn.label))
			}
		}
		out = append(out, "")
	}

	if len(sameDay) > 0 {
		out = append(out, "## 同一天", "")
		for _, sd := range sameDay {
			out = append(out, fmt.Sprintf("- [%s](%s)", sd[1], mdPosixRel(sd[0], curPath)))
		}
		out = append(out, "")
	}
	return strings.Join(out, "\n")
}

func mdRenderChat(day string, items []mdEntry, authors map[string]string, mediaLinks map[string]mdMediaLink, curPath string) string {
	out := []string{
		"---",
		fmt.Sprintf(`title: "%s 聊天记录"`, day),
		"kind: chat",
		"kind_label: 聊天",
		"date: " + day,
		"---",
		"",
		"# " + day + " 聊天记录",
		"",
	}
	sorted := make([]mdEntry, len(items))
	copy(sorted, items)
	sort.SliceStable(sorted, func(i, j int) bool {
		return float64(sorted[i].rec.Created) < float64(sorted[j].rec.Created)
	})
	for _, it := range sorted {
		stamp := mdLocalTime(float64(it.rec.Created)).Format("15:04")
		who := authors[it.rec.Author]
		if who == "" {
			who = "?"
		}
		if isTruthy(it.body["recalled"]) {
			out = append(out, fmt.Sprintf("**%s %s**：《撤回了一条消息》", who, stamp))
		} else if sticker := stringOrEmpty(it.body["sticker"]); sticker != "" {
			out = append(out, fmt.Sprintf("**%s %s**：_[贴纸] %s_", who, stamp, sticker))
		} else {
			text := strings.ReplaceAll(stringOrEmpty(it.body["content"]), "\n", "  \n")
			out = append(out, fmt.Sprintf("**%s %s**：%s", who, stamp, text))
		}
		for _, mid := range extractExportMediaIDs(it.body) {
			if ml, ok := mediaLinks[mid]; ok {
				link := mdPosixRel("media/"+ml.name, curPath)
				if strings.HasPrefix(ml.mime, "image/") {
					out = append(out, fmt.Sprintf("![%s](%s)", ml.name, link))
				} else {
					out = append(out, fmt.Sprintf("- [%s](%s)", ml.name, link))
				}
			}
		}
		out = append(out, "")
	}
	return strings.Join(out, "\n")
}

// ExportMarkdownArchive implements GET /api/export/markdown (app/markdown_export.py).
func (s *Service) ExportMarkdownArchive(ctx context.Context, user store.UserRow, clientIP string, nowSec float64) (string, string, error) {
	if err := s.rateLimitOrError(ctx, "export", clientIP, 10, 300, nowSec); err != nil {
		return "", "", err
	}
	records, err := s.loadVisibleExportRecords(ctx, user.ID)
	if err != nil {
		return "", "", err
	}
	authors, _, err := s.loadUsersForExport(ctx)
	if err != nil {
		return "", "", err
	}
	_, spaceMap, err := s.loadRawSpaceSetting(ctx)
	if err != nil {
		return "", "", err
	}
	mediaMap, err := s.loadMediaMap(ctx)
	if err != nil {
		return "", "", err
	}
	mediaSources := make(map[string]string, len(mediaMap))
	for mid, m := range mediaMap {
		if src := s.resolveMediaOriginalPath(m); src != "" {
			mediaSources[mid] = src
		}
	}

	// Pass 1: assign paths
	chatByDay := make(map[string][]mdEntry)
	entries := make([]mdEntry, 0, len(records))
	used := make(map[string]bool)
	for i := range records {
		rec := &records[i]
		body := parseRecordBodyMap(rec.Body)
		day := mdDay(*rec, body)
		if rec.Kind == "chat" {
			chatByDay[day] = append(chatByDay[day], mdEntry{rec: rec, body: body, day: day})
			continue
		}
		year, month := day[:4], day[5:7]
		stamp := mdLocalTime(float64(rec.Created)).Format("1504")
		title := mdTitle(*rec, body)
		slug := mdSafe(title, 48)
		p := fmt.Sprintf("%s/%s/%s-%s-%s-%s.md", year, month, day, stamp, mdKindLabel(rec.Kind), slug)
		if used[p] {
			prefix := rec.ID
			if len(prefix) > 4 {
				prefix = prefix[:4]
			}
			p = strings.TrimSuffix(p, ".md") + "-" + prefix + ".md"
		}
		used[p] = true
		entries = append(entries, mdEntry{rec: rec, body: body, day: day, path: p, title: title})
	}
	for day := range chatByDay {
		p := fmt.Sprintf("%s/%s/%s-聊天记录.md", day[:4], day[5:7], day)
		used[p] = true
		entries = append(entries, mdEntry{rec: nil, day: day, path: p, title: day + " 聊天记录"})
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].day != entries[j].day {
			return entries[i].day < entries[j].day
		}
		return entries[i].path < entries[j].path
	})

	// Media link table
	mediaLinks := make(map[string]mdMediaLink)
	mediaFiles := make([]mdMediaFile, 0)
	for _, rec := range records {
		body := parseRecordBodyMap(rec.Body)
		day := mdDay(rec, body)
		for _, mid := range extractExportMediaIDs(body) {
			m, ok := mediaMap[mid]
			if !ok {
				continue
			}
			src, hasSrc := mediaSources[mid]
			if !hasSrc {
				continue
			}
			if _, seen := mediaLinks[mid]; seen {
				continue
			}
			name := fmt.Sprintf("%s-%s%s", day, mid, m.Ext)
			mediaLinks[mid] = mdMediaLink{name: name, mime: m.Mime}
			mediaFiles = append(mediaFiles, mdMediaFile{src: src, arcName: "media/" + name})
		}
	}

	// Pass 2: render
	titleMap := make(map[string]string)
	dayIndex := make(map[string][]mdEntry)
	kindEntries := make(map[string][]mdEntry)
	for _, e := range entries {
		if e.rec != nil {
			if _, exists := titleMap[e.title]; !exists {
				titleMap[e.title] = e.path
			}
			kindEntries[e.rec.Kind] = append(kindEntries[e.rec.Kind], e)
		}
		dayIndex[e.day] = append(dayIndex[e.day], e)
	}

	files := make([]mdTextFile, 0, len(entries)+3)
	nonChatCount := 0
	for _, e := range entries {
		if e.rec == nil {
			files = append(files, mdTextFile{
				relPath: e.path,
				content: mdRenderChat(e.day, chatByDay[e.day], authors, mediaLinks, e.path),
			})
			continue
		}
		nonChatCount++
		sameKind := kindEntries[e.rec.Kind]
		pos := 0
		for i, x := range sameKind {
			if x.path == e.path {
				pos = i
				break
			}
		}
		var prevNext []mdLinkTarget
		if pos > 0 {
			prevNext = append(prevNext, mdLinkTarget{label: "上一条", other: sameKind[pos-1].path, title: sameKind[pos-1].title})
		}
		if pos+1 < len(sameKind) {
			prevNext = append(prevNext, mdLinkTarget{label: "下一条", other: sameKind[pos+1].path, title: sameKind[pos+1].title})
		}
		var sameDay [][2]string
		for _, x := range dayIndex[e.day] {
			if x.path != e.path {
				sameDay = append(sameDay, [2]string{x.path, x.title})
			}
		}
		files = append(files, mdTextFile{
			relPath: e.path,
			content: mdRenderRecord(*e.rec, e.body, authors, mediaLinks, prevNext, sameDay, e.path, titleMap),
		})
	}

	// Indexes
	spaceName := stringOrEmpty(spaceMap["name"])
	if spaceName == "" {
		spaceName = "我们的恋爱空间"
	}
	counts := make(map[string]int)
	monthSet := make(map[string]struct{})
	for _, e := range entries {
		lbl := "聊天"
		if e.rec != nil {
			lbl = mdKindLabel(e.rec.Kind)
		}
		counts[lbl]++
		if utf8.RuneCountInString(e.day) >= 7 {
			monthSet[e.day[:7]] = struct{}{}
		}
	}

	months := make([]string, 0, len(monthSet))
	for m := range monthSet {
		months = append(months, m)
	}
	sort.Strings(months)
	monthLines := []string{"# 按月份", ""}
	for _, mo := range months {
		var parts []string
		for _, x := range entries {
			if len(x.day) >= 7 && x.day[:7] == mo {
				parts = append(parts, fmt.Sprintf("[%s](../%s)", x.title, x.path))
			}
		}
		monthLines = append(monthLines, fmt.Sprintf("- **%s** · %s", mo, strings.Join(parts, "、")))
	}

	type kindGroup struct {
		kind  string
		items []mdEntry
	}
	kgList := make([]kindGroup, 0, len(kindEntries))
	for k, items := range kindEntries {
		kgList = append(kgList, kindGroup{kind: k, items: items})
	}
	sort.Slice(kgList, func(i, j int) bool {
		if len(kgList[i].items) != len(kgList[j].items) {
			return len(kgList[i].items) > len(kgList[j].items)
		}
		return kgList[i].kind < kgList[j].kind
	})
	kindLines := []string{"# 按类型", ""}
	for _, kg := range kgList {
		kindLines = append(kindLines, fmt.Sprintf("## %s（%d）", mdKindLabel(kg.kind), len(kg.items)), "")
		for _, x := range kg.items {
			kindLines = append(kindLines, fmt.Sprintf("- [%s](../%s)", x.title, x.path))
		}
		kindLines = append(kindLines, "")
	}
	if len(chatByDay) > 0 {
		chatDays := make([]string, 0, len(chatByDay))
		for d := range chatByDay {
			chatDays = append(chatDays, d)
		}
		sort.Strings(chatDays)
		kindLines = append(kindLines, fmt.Sprintf("## 聊天（%d 天）", len(chatDays)), "")
		for _, d := range chatDays {
			kindLines = append(kindLines, fmt.Sprintf("- [%s 聊天记录](../%s/%s/%s-聊天记录.md)", d, d[:4], d[5:7], d))
		}
		kindLines = append(kindLines, "")
	}

	type countPair struct {
		label string
		n     int
	}
	countPairs := make([]countPair, 0, len(counts))
	for k, v := range counts {
		countPairs = append(countPairs, countPair{label: k, n: v})
	}
	sort.Slice(countPairs, func(i, j int) bool {
		if countPairs[i].n != countPairs[j].n {
			return countPairs[i].n > countPairs[j].n
		}
		return countPairs[i].label < countPairs[j].label
	})

	readme := []string{
		fmt.Sprintf("# %s · 恋爱第二大脑", spaceName), "",
		fmt.Sprintf("生成时间：%s（东八区）", mdLocalTime(nowSec).Format("2006-01-02 15:04")), "",
		"## 这是什么", "",
		"把两个人写下的记录导出成纯 Markdown。没有数据库、没有专用软件，",
		"用任何文本编辑器都能打开，也可以直接拖进 Obsidian / Logseq 当知识库。", "",
		"## 统计", "",
		fmt.Sprintf("- 记录总数：%d", nonChatCount),
		fmt.Sprintf("- 聊天天数：%d", len(chatByDay)),
		fmt.Sprintf("- 附件：%d 个（都在 `media/`，文件按\"日期-附件ID\"命名）", len(mediaFiles)),
		"", "| 类型 | 条数 |", "| --- | --- |",
	}
	for _, cp := range countPairs {
		readme = append(readme, fmt.Sprintf("| %s | %d |", cp.label, cp.n))
	}
	readme = append(readme, "", "## 怎么用", "",
		"1. 打开 `索引/按月份.md` 或 `索引/按类型.md` 找内容；",
		"2. 每条记录的文末有「同一天」「同类前后」，可以顺着链接一直看下去；",
		"3. 想当知识库用，把整个文件夹拖进 Obsidian，front-matter 里的",
		"   `kind / date / author` 可以直接做筛选和统计；",
		"4. 想给 AI 当长期记忆，把文件夹路径告诉它即可，不需要任何转换。", "",
		"## 隐私说明", "",
		"- 本包只包含**你自己的账号能看到的**内容；对方的私密日记、草稿、定时惊喜不会出现在这里。",
		"- 个人心愿（带密码的那种）只导出标题，正文加密内容不会写入 Markdown。",
		"- 这个包是**明文**的，请像对待日记本一样保管；要加密备份请用 App 内的「完整备份」。", "",
		"## 目录", "", "- [按月份](索引/按月份.md)", "- [按类型](索引/按类型.md)", "",
	)

	files = append(files,
		mdTextFile{relPath: "README.md", content: strings.Join(readme, "\n")},
		mdTextFile{relPath: "索引/按月份.md", content: strings.Join(monthLines, "\n")},
		mdTextFile{relPath: "索引/按类型.md", content: strings.Join(kindLines, "\n")},
	)

	tmpDir := filepath.Join(s.cfg.DataDir, "tmp")
	if err := os.MkdirAll(tmpDir, 0o755); err != nil {
		return "", "", err
	}
	zipPath := filepath.Join(tmpDir, store.NewUUIDHex()+"-md.zip")
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(zipPath)
		}
	}()

	zf, err := os.Create(zipPath)
	if err != nil {
		return "", "", err
	}
	zw := zip.NewWriter(zf)
	for _, tf := range files {
		w, err := zw.Create(mdZipRoot + tf.relPath)
		if err != nil {
			_ = zw.Close()
			_ = zf.Close()
			return "", "", err
		}
		if _, err := io.WriteString(w, tf.content); err != nil {
			_ = zw.Close()
			_ = zf.Close()
			return "", "", err
		}
	}
	for _, mf := range mediaFiles {
		if err := writeFileToZip(zw, mdZipRoot+mf.arcName, mf.src); err != nil {
			_ = zw.Close()
			_ = zf.Close()
			return "", "", err
		}
	}
	if err := zw.Close(); err != nil {
		_ = zf.Close()
		return "", "", err
	}
	if err := zf.Close(); err != nil {
		return "", "", err
	}
	cleanup = false

	stamp := time.Unix(0, int64(nowSec*1e9)).In(resolveSpaceLocation(spaceMap)).Format("20060102")
	filename := fmt.Sprintf("恋爱空间-第二大脑-%s.zip", stamp)
	return zipPath, filename, nil
}
