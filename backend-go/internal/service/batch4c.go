package service

import (
	"context"
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	calendarMonthRe = regexp.MustCompile(`^\d{4}-\d{2}$`)
	backupNameRe    = regexp.MustCompile(`^backup-[\w-]+\.zip(\.enc)?$`)
)

func (s *Service) loadAllVisibleRecordsSorted(ctx context.Context, userID string, asc bool) ([]store.RecordRow, []map[string]any, error) {
	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, userID)
	if err != nil {
		return nil, nil, err
	}
	order := "DESC"
	if asc {
		order = "ASC"
	}
	rows, err := s.store.MainDB().QueryContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id
		 FROM records ORDER BY created `+order,
	)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	var visRows []store.RecordRow
	var bodies []map[string]any
	for rows.Next() {
		var r store.RecordRow
		if err := rows.Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.Published, &r.ClientID); err != nil {
			return nil, nil, err
		}
		if !isVisibleRow(r, userID) {
			continue
		}
		_, bodyMap, derr := s.decodeBody(r.ID, r.Kind, r.Body)
		if derr != nil {
			continue
		}
		if r.Kind == "post" && len(otherPersonal) > 0 {
			if alb := stringOrEmpty(bodyMap["album"]); alb != "" {
				if _, hidden := otherPersonal[alb]; hidden {
					continue
				}
			}
		}
		visRows = append(visRows, r)
		bodies = append(bodies, bodyMap)
	}
	return visRows, bodies, rows.Err()
}

// GetCalendar implements GET /api/calendar.
func (s *Service) GetCalendar(ctx context.Context, user store.UserRow, month string, nowSec float64) (map[string]any, error) {
	valid := calendarMonthRe.MatchString(month)
	if valid {
		yr, _ := strconv.Atoi(month[:4])
		mo, _ := strconv.Atoi(month[5:7])
		valid = yr >= 1 && yr <= 9999 && mo >= 1 && mo <= 12
	}
	if !valid {
		space, err := s.loadSpaceMap(ctx)
		if err != nil {
			return nil, err
		}
		month = time.Unix(0, int64(nowSec*1e9)).In(resolveSpaceLocation(space)).Format("2006-01")
	}
	year, _ := strconv.Atoi(month[:4])
	mon, _ := strconv.Atoi(month[5:7])
	first := time.Date(year, time.Month(mon), 1, 0, 0, 0, 0, time.UTC)
	last := first.AddDate(0, 1, 0)

	visRows, bodies, err := s.loadAllVisibleRecordsSorted(ctx, user.ID, false)
	if err != nil {
		return nil, err
	}
	var habitIDs []string
	for _, r := range visRows {
		if r.Kind == "habit" {
			habitIDs = append(habitIDs, r.ID)
		}
	}
	rel, err := s.store.LoadRelated(ctx, habitIDs, nil)
	if err != nil {
		return nil, err
	}

	days := make(map[string]map[string]any)
	ensureDay := func(dd string) map[string]any {
		m, ok := days[dd]
		if !ok {
			m = make(map[string]any)
			days[dd] = m
		}
		return m
	}
	appendDay := func(dd, key string, item map[string]any) {
		dm := ensureDay(dd)
		cur, _ := dm[key].([]map[string]any)
		dm[key] = append(cur, item)
	}

	for i, r := range visRows {
		body := bodies[i]
		switch r.Kind {
		case "mood":
			ds := stringOrEmpty(body["date"])
			if strings.HasPrefix(ds, month) && len(ds) >= 10 {
				emoji := stringOrEmpty(body["emoji"])
				if emoji == "" {
					emoji = "☀️"
				}
				appendDay(ds[8:10], "moods", map[string]any{"author": r.Author, "emoji": emoji})
			}
		case "post":
			ds := stringOrEmpty(body["date"])
			if strings.HasPrefix(ds, month) && len(ds) >= 10 {
				if isTruthy(body["album_only"]) {
					continue
				}
				title := stringOrEmpty(body["title"])
				if title == "" {
					title = truncateRunes(stringOrEmpty(body["content"]), 40)
				}
				appendDay(ds[8:10], "posts", map[string]any{"id": r.ID, "title": title})
			}
		case "anniversary":
			rawDate := stringOrEmpty(body["date"])
			if len(rawDate) < 10 {
				continue
			}
			base, perr := time.Parse("2006-01-02", rawDate[:10])
			if perr != nil {
				continue
			}
			var due *time.Time
			annualVal, hasAnnual := body["annual"]
			if annualVal == "lunar" {
				if lunar, ok := lunarFromSolar(base); ok {
					for _, y := range []int{year, year + 1} {
						if cand, ok2 := lunarAnniversary(lunar, y); ok2 {
							if !cand.Before(first) && !cand.After(last) {
								c := cand
								due = &c
								break
							}
						}
					}
				}
			} else if !hasAnnual || isTruthy(annualVal) {
				cand := time.Date(year, base.Month(), base.Day(), 0, 0, 0, 0, time.UTC)
				if cand.Month() == base.Month() && cand.Day() == base.Day() {
					if cand.Before(first) {
						cand2 := time.Date(year+1, base.Month(), base.Day(), 0, 0, 0, 0, time.UTC)
						if cand2.Month() == base.Month() && cand2.Day() == base.Day() {
							due = &cand2
						}
					} else {
						due = &cand
					}
				}
			} else {
				b := base
				due = &b
			}
			if due != nil && !due.Before(first) && !due.After(last) {
				dd := due.Format("02")
				title := stringOrEmpty(body["title"])
				if title == "" {
					title = "纪念日"
				}
				appendDay(dd, "anniversaries", map[string]any{"id": r.ID, "title": title})
			}
		}
	}

	for _, r := range visRows {
		if r.Kind != "habit" {
			continue
		}
		for _, ch := range rel.Checks[r.ID] {
			if strings.HasPrefix(ch.Day, month) && len(ch.Day) >= 10 {
				appendDay(ch.Day[8:10], "checks", map[string]any{"author": ch.Author})
			}
		}
	}

	return map[string]any{"month": month, "days": days}, nil
}

func icsEscape(s string) string {
	s = strings.ReplaceAll(s, "\\", "\\\\")
	s = strings.ReplaceAll(s, ";", "\\;")
	s = strings.ReplaceAll(s, ",", "\\,")
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	s = strings.ReplaceAll(s, "\n", "\\n")
	return s
}

// ExportICS implements GET /api/export/ics.
func (s *Service) ExportICS(ctx context.Context, user store.UserRow, nowSec float64) (string, string, string, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return "", "", "", err
	}
	nowLocal := time.Unix(0, int64(nowSec*1e9)).In(resolveSpaceLocation(space))
	thisYear := nowLocal.Year()
	stamp := time.Unix(0, int64(nowSec*1e9)).UTC().Format("20060102T150405Z")

	visRows, bodies, err := s.loadAllVisibleRecordsSorted(ctx, user.ID, true)
	if err != nil {
		return "", "", "", err
	}

	lines := []string{
		"BEGIN:VCALENDAR",
		"VERSION:2.0",
		"PRODID:-//Love Space//CN",
		"CALSCALE:GREGORIAN",
		"METHOD:PUBLISH",
		"X-WR-CALNAME:我们的纪念日",
	}
	made := 0
	for i, r := range visRows {
		body := bodies[i]
		day, title, note := "", "", ""
		yearly := false

		switch r.Kind {
		case "anniversary":
			if d := stringOrEmpty(body["date"]); len(d) >= 10 {
				day = d[:10]
				title = stringOrEmpty(body["title"])
				if title == "" {
					title = "纪念日"
				}
				note = stringOrEmpty(body["content"])
				ann := body["annual"]
				yearly = ann == true || ann == "lunar"
				if ann == "lunar" {
					base, perr := time.Parse("2006-01-02", day)
					if perr != nil {
						continue
					}
					lunar, ok := lunarFromSolar(base)
					if !ok {
						continue
					}
					cand, ok := lunarAnniversary(lunar, thisYear)
					if !ok {
						cand, ok = lunarAnniversary(lunar, thisYear+1)
					}
					if !ok {
						continue
					}
					day = cand.Format("2006-01-02")
					yearly = false
				}
			}
		case "wish", "quest":
			doneBool, _ := body["done"].(bool)
			if d := stringOrEmpty(body["date"]); len(d) >= 10 && !doneBool {
				day = d[:10]
				title = stringOrEmpty(body["title"])
				if title == "" {
					if r.Kind == "wish" {
						title = "想做的事"
					} else {
						title = "清单"
					}
				}
				note = stringOrEmpty(body["content"])
			}
		}
		if day == "" || title == "" {
			continue
		}
		if _, err := time.Parse("2006-01-02", day); err != nil {
			continue
		}
		made++
		lines = append(lines,
			"BEGIN:VEVENT",
			"UID:"+r.ID+"@love-space",
			"DTSTAMP:"+stamp,
			"DTSTART;VALUE=DATE:"+strings.ReplaceAll(day, "-", ""),
		)
		if yearly {
			lines = append(lines, "RRULE:FREQ=YEARLY")
		}
		lines = append(lines, "SUMMARY:"+icsEscape(title))
		if note != "" {
			lines = append(lines, "DESCRIPTION:"+icsEscape(truncateRunes(note, 400)))
		}
		lines = append(lines, "TRANSP:TRANSPARENT", "END:VEVENT")
	}
	lines = append(lines, "END:VCALENDAR")
	if made == 0 {
		return "", "", "", errNotFound("还没有可导出的纪念日或计划")
	}
	stampName := nowLocal.Format("20060102")
	ascii := "love-space-" + stampName + ".ics"
	utf8Name := url.QueryEscape("我们的纪念日-" + stampName + ".ics")
	return strings.Join(lines, "\r\n") + "\r\n", ascii, utf8Name, nil
}

// ListBackups implements GET /api/backups.
func (s *Service) ListBackups(ctx context.Context, user store.UserRow) ([]map[string]any, error) {
	if user.Admin == 0 {
		return nil, errForbidden("需要管理员账号")
	}
	history := map[string]any{}
	if raw, ok, err := s.store.GetSettingRaw(ctx, "backup_health_v1"); err == nil && ok && len(raw) > 0 {
		dec := json.NewDecoder(strings.NewReader(string(raw)))
		dec.UseNumber()
		var m map[string]any
		if dec.Decode(&m) == nil && m != nil {
			history = m
		}
	}
	backupDir := filepath.Join(s.cfg.DataDir, "backups")
	if info, err := os.Lstat(backupDir); err != nil || !info.IsDir() {
		return []map[string]any{}, nil
	}
	entries, err := os.ReadDir(backupDir)
	if err != nil {
		return []map[string]any{}, nil
	}
	type bfile struct {
		name  string
		size  int64
		mtime int64
	}
	files := make([]bfile, 0)
	for _, e := range entries {
		name := e.Name()
		if !backupNameRe.MatchString(name) {
			continue
		}
		info, err := os.Lstat(filepath.Join(backupDir, name))
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		files = append(files, bfile{name: name, size: info.Size(), mtime: info.ModTime().UnixNano()})
	}
	sort.Slice(files, func(i, j int) bool {
		if files[i].mtime != files[j].mtime {
			return files[i].mtime > files[j].mtime
		}
		return files[i].name > files[j].name
	})

	out := make([]map[string]any, 0, len(files))
	parseExactInt64 := func(v any) (int64, bool) {
		switch t := v.(type) {
		case json.Number:
			if iv, err := t.Int64(); err == nil {
				return iv, true
			}
		case float64:
			return int64(t), true
		}
		return 0, false
	}
	for _, bf := range files {
		row := map[string]any{}
		if hm, ok := history[bf.name].(map[string]any); ok && hm != nil {
			sz, ok1 := parseExactInt64(hm["size"])
			mt, ok2 := parseExactInt64(hm["mtime"])
			if ok1 && ok2 && sz == bf.size && mt == bf.mtime {
				row = hm
			}
		}
		replica := stringOrEmpty(row["replica"])
		if replica == "" {
			replica = "unknown"
		}
		out = append(out, map[string]any{
			"name":        bf.name,
			"size":        bf.size,
			"created":     float64(bf.mtime) / 1e9,
			"encrypted":   strings.HasSuffix(bf.name, ".enc"),
			"verified_at": row["verified_at"],
			"replica":     replica,
			"copied_at":   row["copied_at"],
		})
	}
	return out, nil
}

// ResolveBackupFile implements GET /api/backups/{name}.
func (s *Service) ResolveBackupFile(user store.UserRow, name string) (string, error) {
	if user.Admin == 0 || !backupNameRe.MatchString(name) {
		return "", errForbidden("无权访问")
	}
	path := filepath.Join(s.cfg.DataDir, "backups", name)
	if !isRegularNoSymlink(path) {
		return "", errNotFound("备份不存在")
	}
	return path, nil
}
