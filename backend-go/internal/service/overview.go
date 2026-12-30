package service

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	hanSegRe      = regexp.MustCompile(`[\p{Han}]{2,}`)
	mdDateRe      = regexp.MustCompile(`^\d{2}-\d{2}$`)
	ymdDateRe     = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)
	yearStopWords = map[string]bool{
		"我们": true, "你们": true, "他们": true, "她们": true, "它们": true,
		"自己": true, "这个": true, "那个": true, "什么": true, "怎么": true,
		"就是": true, "还是": true, "因为": true, "所以": true, "但是": true,
		"然后": true, "如果": true, "这样": true, "那样": true, "可以": true,
		"已经": true, "没有": true, "真的": true, "其实": true, "不是": true,
		"这就": true, "是那": true, "都很": true, "也很": true, "不会": true,
		"觉得": true, "时候": true, "现在": true, "今天": true, "昨天": true,
		"明天": true, "一下": true, "一点": true, "一些": true, "有点": true,
		"好多": true, "一直": true, "知道": true, "看到": true, "感觉": true,
		"心里": true, "开心": true, "喜欢": true, "一个": true, "两个": true,
		"咱们": true, "大家": true, "东西": true, "事情": true, "就会": true,
		"可是": true, "而且": true, "或者": true, "虽然": true, "不过": true,
		"只是": true, "一样": true, "也是": true, "都是": true,
	}
)

func pythonWeekday(wd time.Weekday) int {
	// Python: Mon=0 .. Sun=6; Go: Sun=0 .. Sat=6
	return (int(wd) + 6) % 7
}

func dateOnlyUTC(t time.Time) time.Time {
	return time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC)
}

func (s *Service) serializeRecordsBatch(ctx context.Context, rows []store.RecordRow, userID string) ([]model.RecordResponse, error) {
	if len(rows) == 0 {
		return []model.RecordResponse{}, nil
	}
	type decoded struct {
		row store.RecordRow
		raw json.RawMessage
		bm  map[string]any
	}
	items := make([]decoded, 0, len(rows))
	recIDs := make([]string, len(rows))
	mediaSeen := make(map[string]struct{})
	var mediaIDs []string
	for i, r := range rows {
		raw, bm, err := s.decodeBody(r.ID, r.Kind, r.Body)
		if err != nil {
			return nil, err
		}
		items = append(items, decoded{row: r, raw: raw, bm: bm})
		recIDs[i] = r.ID
		for _, mid := range extractMediaIDs(bm) {
			if _, dup := mediaSeen[mid]; !dup {
				mediaSeen[mid] = struct{}{}
				mediaIDs = append(mediaIDs, mid)
			}
		}
	}
	rel, err := s.store.LoadRelated(ctx, recIDs, mediaIDs)
	if err != nil {
		return nil, err
	}
	out := make([]model.RecordResponse, 0, len(items))
	for _, it := range items {
		ser, err := s.serializeMainRecord(it.row, it.raw, it.bm, userID, rel)
		if err != nil {
			return nil, err
		}
		out = append(out, ser)
	}
	return out, nil
}

// GetWeekly implements GET /api/weekly.
func (s *Service) GetWeekly(ctx context.Context, user store.UserRow, offset int, now time.Time) (map[string]any, error) {
	if offset > 0 || offset < -52 {
		return nil, errValidation("只能查看最近一年的周报")
	}
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	nowLocal := now.In(loc)
	today := time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, loc)
	monday := today.AddDate(0, 0, -pythonWeekday(today.Weekday())+offset*7)
	sunday := monday.AddDate(0, 0, 6)
	start := float64(monday.Unix())
	end := float64(sunday.AddDate(0, 0, 1).Unix())
	prevStart := start - 7*86400
	cutoff := float64(today.Unix()) - 365*86400

	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	allActive, err := s.store.ListActiveRecordsOrdered(ctx, true) // created DESC
	if err != nil {
		return nil, err
	}

	var weekRows []store.RecordRow
	weekBodies := make(map[string]map[string]any)
	prevTotal := 0
	activeDaySet := make(map[string]struct{})
	var recentDates []time.Time

	for _, r := range allActive {
		if !isVisibleRow(r, user.ID) {
			continue
		}
		var bm map[string]any
		inWeek := r.Created >= start && r.Created < end
		inPrev := r.Created >= prevStart && r.Created < start
		inYear := r.Created >= cutoff
		if !inWeek && !inPrev && !inYear {
			continue
		}
		if len(otherPersonal) > 0 || inWeek {
			_, dmap, derr := s.decodeBody(r.ID, r.Kind, r.Body)
			if derr != nil {
				return nil, derr
			}
			bm = dmap
			if len(otherPersonal) > 0 {
				if alb, _ := bm["album"].(string); alb != "" {
					if _, hidden := otherPersonal[alb]; hidden {
						continue
					}
				}
			}
		}
		if inWeek {
			weekRows = append(weekRows, r)
			weekBodies[r.ID] = bm
		}
		if inPrev {
			prevTotal++
		}
		if inYear {
			dLocal := time.Unix(int64(math.Floor(r.Created)), 0).In(loc)
			dk := dLocal.Format("2006-01-02")
			if _, ok := activeDaySet[dk]; !ok {
				activeDaySet[dk] = struct{}{}
			}
			recentDates = append(recentDates, dateOnlyUTC(dLocal))
		}
	}

	// Sort weekRows created ASC matching Python SQL ORDER BY created
	sort.SliceStable(weekRows, func(i, j int) bool {
		return weekRows[i].Created < weekRows[j].Created
	})

	weekIDs := make([]string, len(weekRows))
	mediaSeen := make(map[string]struct{})
	var mediaIDs []string
	for i, r := range weekRows {
		weekIDs[i] = r.ID
		for _, mid := range extractMediaIDs(weekBodies[r.ID]) {
			if _, dup := mediaSeen[mid]; !dup {
				mediaSeen[mid] = struct{}{}
				mediaIDs = append(mediaIDs, mid)
			}
		}
	}
	likesMap, commentsMap, err := s.store.CountLikesAndCommentsByRecord(ctx, weekIDs)
	if err != nil {
		return nil, err
	}
	photos, err := s.store.CountImageMediaIDs(ctx, mediaIDs)
	if err != nil {
		return nil, err
	}

	byKind := make(map[string]int)
	moods := make(map[string]int)
	daysSet := make(map[string]struct{})
	var presentable []store.RecordRow
	hiddenPosts := 0
	for _, r := range weekRows {
		bm := weekBodies[r.ID]
		byKind[r.Kind]++
		daysSet[time.Unix(int64(math.Floor(r.Created)), 0).In(loc).Format("2006-01-02")] = struct{}{}
		albumOnly := r.Kind == "post" && isTruthy(bm["album_only"])
		if albumOnly {
			hiddenPosts++
		} else {
			presentable = append(presentable, r)
		}
		if r.Kind == "mood" {
			if emoji, _ := bm["emoji"].(string); emoji != "" {
				moods[emoji]++
			}
		}
	}
	if _, ok := byKind["post"]; ok && hiddenPosts > 0 {
		byKind["post"] -= hiddenPosts
		if byKind["post"] <= 0 {
			delete(byKind, "post")
		}
	}

	weight := func(r store.RecordRow) int {
		w := 0
		if len(extractMediaIDs(weekBodies[r.ID])) > 0 {
			w += 2
		}
		return w + 2*likesMap[r.ID] + commentsMap[r.ID]
	}
	sort.SliceStable(presentable, func(i, j int) bool {
		return weight(presentable[i]) > weight(presentable[j])
	})
	if len(presentable) > 4 {
		presentable = presentable[:4]
	}
	sort.SliceStable(presentable, func(i, j int) bool {
		return presentable[i].Created < presentable[j].Created
	})
	highlights, err := s.serializeRecordsBatch(ctx, presentable, user.ID)
	if err != nil {
		return nil, err
	}

	todayUTC := dateOnlyUTC(nowLocal)
	streak := 0
	d := todayUTC
	for streak < 365 {
		if _, ok := activeDaySet[d.Format("2006-01-02")]; !ok {
			break
		}
		streak++
		d = d.AddDate(0, 0, -1)
	}
	var lastDaysAgo *int
	if streak == 0 {
		for _, rd := range recentDates {
			diff := int(todayUTC.Sub(rd).Hours() / 24)
			if diff >= 0 {
				v := diff
				lastDaysAgo = &v
				break
			}
		}
	}

	total := len(weekRows)
	label := "这一周"
	if offset == -1 {
		label = "上一周"
	} else if offset < -1 {
		label = fmt.Sprintf("%d 周前", -offset)
	}
	var msg string
	if total > 0 {
		msg = fmt.Sprintf("%s，你们一起写下了 %d 段回忆", label, total)
		if photos > 0 {
			msg += fmt.Sprintf("、%d 张照片", photos)
		}
		if len(daysSet) > 0 {
			msg += fmt.Sprintf("，有 %d 天留下了痕迹", len(daysSet))
		}
		msg += "。"
	} else {
		msg = fmt.Sprintf("%s还没有记录，一起去写一点吧。", label)
	}

	var topMood *string
	bestCnt := -1
	for emoji, cnt := range moods {
		if cnt > bestCnt || (cnt == bestCnt && (topMood == nil || emoji < *topMood)) {
			e := emoji
			topMood = &e
			bestCnt = cnt
		}
	}
	totalLikes := 0
	for _, v := range likesMap {
		totalLikes += v
	}
	totalComments := 0
	for _, v := range commentsMap {
		totalComments += v
	}

	return map[string]any{
		"offset":               offset,
		"label":                label,
		"start":                monday.Format("2006-01-02"),
		"end":                  sunday.Format("2006-01-02"),
		"total":                total,
		"prev_total":           prevTotal,
		"delta":                total - prevTotal,
		"days_active":          len(daysSet),
		"photos":               photos,
		"by_kind":              byKind,
		"moods":                moods,
		"top_mood":             topMood,
		"likes":                totalLikes,
		"comments":             totalComments,
		"streak":               streak,
		"last_record_days_ago": lastDaysAgo,
		"highlights":           highlights,
		"message":              msg,
	}, nil
}

func extractYearWords(texts []string, limit int) []map[string]any {
	counter := make(map[string]int)
	for _, text := range texts {
		runes := []rune(text)
		if len(runes) > 2000 {
			runes = runes[:2000]
		}
		for _, seg := range hanSegRe.FindAllString(string(runes), -1) {
			sr := []rune(seg)
			for i := 0; i < len(sr)-1; i++ {
				if sr[i] == sr[i+1] {
					continue
				}
				w := string(sr[i : i+2])
				if yearStopWords[w] {
					continue
				}
				counter[w]++
			}
		}
	}
	type pair struct {
		w string
		n int
	}
	pairs := make([]pair, 0, len(counter))
	for w, n := range counter {
		if n >= 2 {
			pairs = append(pairs, pair{w, n})
		}
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].n != pairs[j].n {
			return pairs[i].n > pairs[j].n
		}
		return pairs[i].w < pairs[j].w
	})
	if len(pairs) > limit {
		pairs = pairs[:limit]
	}
	out := make([]map[string]any, 0, len(pairs))
	for _, p := range pairs {
		out = append(out, map[string]any{"w": p.w, "n": p.n})
	}
	return out
}

// GetYearbook implements GET /api/yearbook.
func (s *Service) GetYearbook(ctx context.Context, user store.UserRow, year int, now time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	currentYear := now.In(loc).Year()
	if year != 0 && (year < 1970 || year > currentYear+5) {
		return nil, errValidation("年份超出有效范围")
	}
	targetYear := year
	if targetYear == 0 {
		targetYear = currentYear
	}
	yStr := strconv.Itoa(targetYear)

	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	allRows, err := s.store.ListActiveRecordsOrdered(ctx, false) // created ASC
	if err != nil {
		return nil, err
	}
	var candidates []store.RecordRow
	for _, r := range allRows {
		if r.Kind == "chat" || r.Kind == "album" || !isVisibleRow(r, user.ID) {
			continue
		}
		if len(otherPersonal) > 0 {
			_, bm, derr := s.decodeBody(r.ID, r.Kind, r.Body)
			if derr != nil {
				return nil, derr
			}
			if alb, _ := bm["album"].(string); alb != "" {
				if _, hidden := otherPersonal[alb]; hidden {
					continue
				}
			}
		}
		candidates = append(candidates, r)
	}
	serRows, err := s.serializeRecordsBatch(ctx, candidates, user.ID)
	if err != nil {
		return nil, err
	}
	likeCnt, commentCnt, err := s.store.CountLikesAndCommentsByRecord(ctx, nil)
	if err != nil {
		return nil, err
	}

	byKind := make(map[string]int)
	byMonth := make(map[int]int)
	byWeekday := make(map[int]int)
	moods := make(map[string]int)
	daySet := make(map[string]struct{})
	moodDaySet := make(map[string]struct{})
	var wordsTexts []string
	total := 0
	photos := 0
	moodCount := 0
	wishesDone := 0
	annivCount := 0
	interactions := 0

	for _, r := range serRows {
		var bm map[string]any
		_ = json.Unmarshal(r.Body, &bm)
		if r.Kind == "post" && isTruthy(bm["album_only"]) {
			continue
		}
		day, _ := bm["date"].(string)
		if len(day) >= 10 {
			day = day[:10]
		} else {
			day = ""
		}
		if day == "" {
			day = time.Unix(int64(math.Floor(float64(r.Created))), 0).In(loc).Format("2006-01-02")
		}
		if !strings.HasPrefix(day, yStr) {
			continue
		}
		total++
		byKind[r.Kind]++
		if len(day) >= 7 {
			if mNum, merr := strconv.Atoi(day[5:7]); merr == nil {
				byMonth[mNum]++
			}
		}
		if dtParsed, perr := time.Parse("2006-01-02", day); perr == nil {
			byWeekday[pythonWeekday(dtParsed.Weekday())]++
		}
		if r.Kind == "mood" {
			moodCount++
			moodDaySet[day] = struct{}{}
			emoji, _ := bm["emoji"].(string)
			if emoji == "" {
				emoji = "☀️"
			}
			moods[emoji]++
		} else if r.Kind == "wish" && isTruthy(bm["done"]) {
			wishesDone++
		} else if r.Kind == "anniversary" {
			annivCount++
		}
		for _, m := range r.Media {
			if strings.HasPrefix(m.Mime, "image/") {
				photos++
			}
		}
		if day != "" {
			daySet[day] = struct{}{}
		}
		title, _ := bm["title"].(string)
		content, _ := bm["content"].(string)
		wordsTexts = append(wordsTexts, title+" "+content)
		interactions += likeCnt[r.ID] + commentCnt[r.ID]
	}

	sortedDays := make([]string, 0, len(daySet))
	for d := range daySet {
		sortedDays = append(sortedDays, d)
	}
	sort.Strings(sortedDays)
	streak := 0
	run := 0
	var prevDate time.Time
	hasPrev := false
	for _, ds := range sortedDays {
		cur, perr := time.Parse("2006-01-02", ds)
		if perr != nil {
			run = 1
			hasPrev = false
		} else if hasPrev && int(cur.Sub(prevDate).Hours()/24) == 1 {
			run++
		} else {
			run = 1
			hasPrev = true
		}
		if run > streak {
			streak = run
		}
		prevDate = cur
	}

	var bestMonth any
	bmKey, bmCnt := -1, -1
	for k, v := range byMonth {
		if v > bmCnt || (v == bmCnt && k < bmKey) {
			bmKey, bmCnt = k, v
		}
	}
	if bmCnt >= 0 {
		bestMonth = map[string]any{"month": bmKey, "count": bmCnt}
	}

	var bestWeekday any
	bwKey, bwCnt := -1, -1
	for k, v := range byWeekday {
		if v > bwCnt || (v == bwCnt && k < bwKey) {
			bwKey, bwCnt = k, v
		}
	}
	if bwCnt >= 0 {
		bestWeekday = map[string]any{"weekday": bwKey, "count": bwCnt}
	}

	var topKind any
	tkKey, tkCnt := "", -1
	for k, v := range byKind {
		if v > tkCnt || (v == tkCnt && k < tkKey) {
			tkKey, tkCnt = k, v
		}
	}
	if tkCnt >= 0 {
		topKind = map[string]any{"kind": tkKey, "count": tkCnt}
	}

	type emojiCount struct {
		e string
		n int
	}
	ecs := make([]emojiCount, 0, len(moods))
	for e, n := range moods {
		ecs = append(ecs, emojiCount{e, n})
	}
	sort.Slice(ecs, func(i, j int) bool {
		if ecs[i].n != ecs[j].n {
			return ecs[i].n > ecs[j].n
		}
		return ecs[i].e < ecs[j].e
	})
	if len(ecs) > 3 {
		ecs = ecs[:3]
	}
	moodTop := make([]map[string]any, 0, len(ecs))
	for _, ec := range ecs {
		moodTop = append(moodTop, map[string]any{"emoji": ec.e, "n": ec.n})
	}

	return map[string]any{
		"year":          targetYear,
		"is_current":    targetYear == currentYear,
		"total":         total,
		"by_kind":       byKind,
		"photos":        photos,
		"moods":         moodCount,
		"mood_days":     len(moodDaySet),
		"wishes_done":   wishesDone,
		"anniversaries": annivCount,
		"active_days":   len(sortedDays),
		"streak":        streak,
		"best_month":    bestMonth,
		"best_weekday":  bestWeekday,
		"top_kind":      topKind,
		"mood_top":      moodTop,
		"words":         extractYearWords(wordsTexts, 8),
		"interactions":  interactions,
	}, nil
}

// GetOnThisDay implements GET /api/on-this-day.
func (s *Service) GetOnThisDay(ctx context.Context, user store.UserRow, dateParam string, now time.Time) ([]map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	nowLocal := now.In(loc)
	todayYear := nowLocal.Year()
	targetMD := nowLocal.Format("-01-02")

	raw := strings.TrimSpace(dateParam)
	if raw != "" {
		var mm, dd int
		if mdDateRe.MatchString(raw) {
			mm, _ = strconv.Atoi(raw[:2])
			dd, _ = strconv.Atoi(raw[3:5])
		} else if ymdDateRe.MatchString(raw) {
			mm, _ = strconv.Atoi(raw[5:7])
			dd, _ = strconv.Atoi(raw[8:10])
		} else {
			return nil, errValidation("日期格式应为 MM-DD 或 YYYY-MM-DD")
		}
		checkStr := fmt.Sprintf("2024-%02d-%02d", mm, dd)
		if _, perr := time.Parse("2006-01-02", checkStr); perr != nil {
			return nil, errValidation("日期格式应为 MM-DD 或 YYYY-MM-DD")
		}
		targetMD = fmt.Sprintf("-%02d-%02d", mm, dd)
	}

	_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	allRows, err := s.store.ListActiveRecordsOrdered(ctx, false)
	if err != nil {
		return nil, err
	}
	var candidates []store.RecordRow
	for _, r := range allRows {
		if r.Kind == "chat" || r.Kind == "album" || !isVisibleRow(r, user.ID) {
			continue
		}
		if len(otherPersonal) > 0 {
			_, bm, derr := s.decodeBody(r.ID, r.Kind, r.Body)
			if derr != nil {
				return nil, derr
			}
			if alb, _ := bm["album"].(string); alb != "" {
				if _, hidden := otherPersonal[alb]; hidden {
					continue
				}
			}
		}
		candidates = append(candidates, r)
	}
	serRows, err := s.serializeRecordsBatch(ctx, candidates, user.ID)
	if err != nil {
		return nil, err
	}

	groups := make(map[int][]model.RecordResponse)
	for _, r := range serRows {
		var bm map[string]any
		_ = json.Unmarshal(r.Body, &bm)
		if r.Kind == "post" && isTruthy(bm["album_only"]) {
			continue
		}
		dateStr, _ := bm["date"].(string)
		if len(dateStr) >= 10 {
			dateStr = dateStr[:10]
		}
		if len(dateStr) >= 10 && strings.HasSuffix(dateStr, targetMD) {
			if y, yerr := strconv.Atoi(dateStr[:4]); yerr == nil {
				groups[y] = append(groups[y], r)
			}
		}
	}

	years := make([]int, 0, len(groups))
	for y := range groups {
		years = append(years, y)
	}
	sort.Slice(years, func(i, j int) bool { return years[i] > years[j] })
	out := make([]map[string]any, 0, len(years))
	for _, y := range years {
		out = append(out, map[string]any{
			"year":     y,
			"is_today": y == todayYear,
			"items":    groups[y],
		})
	}
	return out, nil
}
