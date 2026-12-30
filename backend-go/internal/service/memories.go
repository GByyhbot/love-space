package service

import (
	"context"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	memoriesPageDays  = 16
	memoriesPageItems = 30
)

type memoryJourney struct {
	ID     string
	Date   string
	Title  string
	Visits []string
	Photos int
}

type memoryGroup struct {
	Date       string
	IDs        []string
	Counts     map[string]int
	Pictures   []string
	PicSeen    map[string]bool
	Authors    map[string]bool
	Journeys   []memoryJourney
	TripPhotos map[string][]string
	Places     []string
	PlaceSeen  map[string]bool
	Moods      []string
	Titles     map[string]string
	Quote      string
}

func memBrief(v any) string {
	if v == nil {
		return ""
	}
	s := strings.Join(strings.Fields(fmt.Sprint(v)), " ")
	r := []rune(s)
	if len(r) > 60 {
		return string(r[:60])
	}
	return s
}

func memDate(v any, created float64, loc *time.Location) time.Time {
	s := fmt.Sprint(v)
	if v != nil && len(s) >= 10 {
		if t, err := time.Parse("2006-01-02", s[:10]); err == nil {
			return t
		}
	}
	tl := time.Unix(int64(math.Floor(created)), 0).In(loc)
	return time.Date(tl.Year(), tl.Month(), tl.Day(), 0, 0, 0, 0, time.UTC)
}

func dedupStrings(in []string) []string {
	seen := make(map[string]bool, len(in))
	out := make([]string, 0, len(in))
	for _, s := range in {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out
}

func (s *Service) buildMemoriesIndex(ctx context.Context, userID string, today time.Time, loc *time.Location) (map[string]*memoryGroup, []string, error) {
	allRows, err := s.store.ListActiveRecordsOrdered(ctx, true) // created DESC, id DESC
	if err != nil {
		return nil, nil, err
	}
	unlockedAlbums := make(map[string]bool)
	for _, r := range allRows {
		if r.Kind != "album" {
			continue
		}
		_, bm, derr := s.decodeBody(r.ID, r.Kind, r.Body)
		if derr != nil {
			return nil, nil, derr
		}
		lm, _ := bm["lock_mode"].(string)
		if lm == "" || lm == "none" {
			unlockedAlbums[r.ID] = true
		}
	}
	images, err := s.store.ListAllImageMediaIDs(ctx)
	if err != nil {
		return nil, nil, err
	}

	groups := make(map[string]*memoryGroup)
	for _, r := range allRows {
		if r.Kind != "post" && r.Kind != "mood" && r.Kind != "anniversary" && r.Kind != "trip" {
			continue
		}
		_, bm, derr := s.decodeBody(r.ID, r.Kind, r.Body)
		if derr != nil {
			return nil, nil, derr
		}
		if alb, _ := bm["album"].(string); alb != "" && !unlockedAlbums[alb] {
			continue
		}
		if !isVisibleRow(r, userID) {
			continue
		}
		d := memDate(bm["date"], r.Created, loc)
		if d.After(today) {
			continue
		}
		kind := r.Kind
		var photos []string
		if rawMedia, ok := bm["media"].([]any); ok {
			for _, item := range rawMedia {
				if mid, ok := item.(string); ok && images[mid] {
					photos = append(photos, mid)
				}
			}
		}
		if kind == "post" && isTruthy(bm["album_only"]) {
			if len(photos) == 0 {
				continue
			}
			kind = "photo"
		}
		var stops []string
		var visits []string
		if kind == "trip" {
			if entries, ok := bm["entries"].([]any); ok {
				for _, eAny := range entries {
					e, ok := eAny.(map[string]any)
					if !ok {
						continue
					}
					if e["type"] == "stop" && (isTruthy(e["done"]) || isTruthy(e["photo"])) {
						if nm := memBrief(e["name"]); nm != "" {
							stops = append(stops, nm)
						}
					}
					if e["type"] == "stop" && isTruthy(e["done"]) {
						if nm, _ := e["name"].(string); nm != "" {
							dayNum := 1
							if dn, err := toInt(e["day"]); err == nil && dn > 0 {
								dayNum = dn
							}
							if dayNum <= int(today.Sub(d).Hours()/24)+1 {
								visits = append(visits, nm)
							}
						}
					}
				}
			}
			if len(stops) == 0 && len(photos) == 0 {
				continue
			}
		}
		dayKey := d.Format("2006-01-02")
		g, exists := groups[dayKey]
		if !exists {
			g = &memoryGroup{
				Date:       dayKey,
				Counts:     make(map[string]int),
				PicSeen:    make(map[string]bool),
				Authors:    make(map[string]bool),
				TripPhotos: make(map[string][]string),
				PlaceSeen:  make(map[string]bool),
				Titles:     make(map[string]string),
			}
			groups[dayKey] = g
		}
		if kind == "trip" {
			uniqueTripPhotos := dedupStrings(photos)
			if len(uniqueTripPhotos) > 0 {
				g.TripPhotos[r.ID] = uniqueTripPhotos
			}
			g.Journeys = append(g.Journeys, memoryJourney{
				ID:     r.ID,
				Date:   dayKey,
				Title:  memBrief(bm["title"]),
				Visits: visits,
				Photos: len(uniqueTripPhotos),
			})
		}
		g.IDs = append(g.IDs, r.ID)
		g.Authors[r.Author] = true
		for _, pid := range photos {
			if !g.PicSeen[pid] {
				g.PicSeen[pid] = true
				g.Pictures = append(g.Pictures, pid)
			}
		}
		for _, st := range stops {
			if st != "" && !g.PlaceSeen[st] {
				g.PlaceSeen[st] = true
				g.Places = append(g.Places, st)
			}
		}
		g.Counts[kind]++
		if kind == "mood" && isTruthy(bm["emoji"]) {
			g.Moods = append(g.Moods, memBrief(bm["emoji"]))
		}
		if (kind == "anniversary" || kind == "trip") && isTruthy(bm["title"]) {
			if _, ok := g.Titles[kind]; !ok {
				g.Titles[kind] = memBrief(bm["title"])
			}
		}
		if (kind == "post" || kind == "mood") && g.Quote == "" {
			if isTruthy(bm["content"]) {
				g.Quote = memBrief(bm["content"])
			} else if isTruthy(bm["title"]) {
				g.Quote = memBrief(bm["title"])
			}
		}
	}

	keys := make([]string, 0, len(groups))
	for k := range groups {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool { return keys[i] > keys[j] })
	return groups, keys, nil
}

func memoryCard(g *memoryGroup) map[string]any {
	title := g.Titles["anniversary"]
	if title == "" {
		title = g.Titles["trip"]
	}
	if title == "" {
		if len(g.Authors) > 1 {
			title = "这一天，我们都留下了记录"
		} else if len(g.Pictures) > 0 {
			title = "镜头里的这一天"
		} else if g.Counts["mood"] > 0 {
			title = "那天的心情"
		} else {
			title = "时光里的一页"
		}
	}
	var facts []string
	for _, pair := range []struct{ kind, unit string }{
		{"anniversary", "个纪念日"},
		{"trip", "段旅记"},
		{"post", "条动态"},
		{"mood", "份心情"},
	} {
		if n := g.Counts[pair.kind]; n > 0 {
			facts = append(facts, fmt.Sprintf("%d %s", n, pair.unit))
		}
	}
	if len(g.Pictures) > 0 {
		facts = append(facts, fmt.Sprintf("%d 张照片", len(g.Pictures)))
	}
	moods := g.Moods
	if len(moods) > 3 {
		moods = moods[:3]
	}
	if moods == nil {
		moods = []string{}
	}
	places := g.Places
	if len(places) > 3 {
		places = places[:3]
	}
	if places == nil {
		places = []string{}
	}
	covers := g.Pictures
	if len(covers) > 3 {
		covers = covers[:3]
	}
	if covers == nil {
		covers = []string{}
	}
	return map[string]any{
		"date":    g.Date,
		"title":   title,
		"summary": strings.Join(facts, " · "),
		"quote":   g.Quote,
		"moods":   moods,
		"places":  places,
		"covers":  covers,
		"count":   len(g.IDs),
	}
}

func validateMemoryParams(month, day, before string, offset int, place string) error {
	checkISO := func(s string) bool {
		t, err := time.Parse("2006-01-02", s)
		return err == nil && t.Format("2006-01-02") == s
	}
	if day != "" && !checkISO(day) {
		return errValidation("日期或翻页参数无效")
	}
	if before != "" && !checkISO(before) {
		return errValidation("日期或翻页参数无效")
	}
	if month != "" && !checkISO(month+"-01") {
		return errValidation("日期或翻页参数无效")
	}
	if offset < 0 || (offset > 0 && day == "") || (day != "" && (month != "" || before != "" || place != "")) {
		return errValidation("日期或翻页参数无效")
	}
	return nil
}

// GetMemories implements GET /api/memories.
func (s *Service) GetMemories(ctx context.Context, user store.UserRow, month, day, before string, offset int, place string, now time.Time) (map[string]any, error) {
	if err := validateMemoryParams(month, day, before, offset, place); err != nil {
		return nil, err
	}
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	today := dateOnlyUTC(now.In(loc))
	groups, orderedKeys, err := s.buildMemoriesIndex(ctx, user.ID, today, loc)
	if err != nil {
		return nil, err
	}

	if day != "" {
		g := groups[day]
		if g == nil {
			return map[string]any{"items": []any{}, "next": nil}, nil
		}
		start := offset
		if start > len(g.IDs) {
			start = len(g.IDs)
		}
		end := start + memoriesPageItems
		if end > len(g.IDs) {
			end = len(g.IDs)
		}
		sliceIDs := g.IDs[start:end]
		rowMap, err := s.store.ListRecordsByIDs(ctx, sliceIDs)
		if err != nil {
			return nil, err
		}
		var rows []store.RecordRow
		for _, id := range sliceIDs {
			if r, ok := rowMap[id]; ok {
				rows = append(rows, r)
			}
		}
		items, err := s.serializeRecordsBatch(ctx, rows, user.ID)
		if err != nil {
			return nil, err
		}
		var next any
		if end < len(g.IDs) {
			next = end
		}
		return map[string]any{"items": items, "next": next}, nil
	}

	months := make([]string, 0)
	monthSeen := make(map[string]bool)
	placeAll := make(map[string]bool)
	var matched []string
	for _, k := range orderedKeys {
		g := groups[k]
		ym := k[:7]
		if !monthSeen[ym] {
			monthSeen[ym] = true
			months = append(months, ym)
		}
		for _, p := range g.Places {
			placeAll[p] = true
		}
		if (month == "" || strings.HasPrefix(k, month)) && (place == "" || g.PlaceSeen[place]) {
			matched = append(matched, k)
		}
	}
	places := make([]string, 0, len(placeAll))
	for p := range placeAll {
		places = append(places, p)
	}
	sort.Strings(places)

	var days []string
	for _, k := range matched {
		if before == "" || k < before {
			days = append(days, k)
		}
	}
	limit := memoriesPageDays
	if len(days) < limit {
		limit = len(days)
	}
	cards := make([]map[string]any, 0, limit)
	for _, d := range days[:limit] {
		cards = append(cards, memoryCard(groups[d]))
	}
	var next any
	if len(days) > memoriesPageDays {
		next = days[memoriesPageDays-1]
	}
	return map[string]any{
		"months": months,
		"places": places,
		"total":  len(matched),
		"days":   cards,
		"next":   next,
	}, nil
}

// GetMemoryStories implements GET /api/memories/stories.
func (s *Service) GetMemoryStories(ctx context.Context, user store.UserRow, month, place string, now time.Time) (map[string]any, error) {
	if err := validateMemoryParams(month, "", "", 0, place); err != nil {
		return nil, err
	}
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	today := dateOnlyUTC(now.In(loc))
	groups, orderedKeys, err := s.buildMemoriesIndex(ctx, user.ID, today, loc)
	if err != nil {
		return nil, err
	}

	var matching []*memoryGroup
	months := make([]string, 0)
	monthSeen := make(map[string]bool)
	for _, k := range orderedKeys {
		g := groups[k]
		if place != "" && !g.PlaceSeen[place] {
			continue
		}
		matching = append(matching, g)
		ym := k[:7]
		if !monthSeen[ym] {
			monthSeen[ym] = true
			months = append(months, ym)
		}
	}
	selected := month
	if selected == "" && len(months) > 0 {
		selected = months[0]
	}
	chapters := make([]map[string]any, 0)
	trips := make([]map[string]any, 0)
	var picIDs []string
	picSeen := make(map[string]bool)
	for i := len(matching) - 1; i >= 0; i-- {
		g := matching[i]
		if g.Date[:7] != selected {
			continue
		}
		card := memoryCard(g)
		pics := make([]string, len(g.Pictures))
		copy(pics, g.Pictures)
		card["pictures"] = pics
		chapters = append(chapters, card)
		for _, pid := range g.Pictures {
			if !picSeen[pid] {
				picSeen[pid] = true
				picIDs = append(picIDs, pid)
			}
		}
		for _, tr := range g.Journeys {
			if tps := g.TripPhotos[tr.ID]; len(tps) > 0 {
				trips = append(trips, map[string]any{
					"id":       tr.ID,
					"date":     tr.Date,
					"title":    tr.Title,
					"pictures": tps,
				})
			}
		}
	}
	mimes, err := s.store.ListMediaMimesByIDs(ctx, picIDs)
	if err != nil {
		return nil, err
	}
	imgs := make([]map[string]any, 0, len(picIDs))
	for _, pid := range picIDs {
		imgs = append(imgs, map[string]any{"id": pid, "mime": mimes[pid]})
	}
	return map[string]any{
		"months":   months,
		"month":    selected,
		"chapters": chapters,
		"trips":    trips,
		"images":   imgs,
	}, nil
}

// GetMemoryAnnual implements GET /api/memories/annual.
func (s *Service) GetMemoryAnnual(ctx context.Context, user store.UserRow, year int, now time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	today := dateOnlyUTC(now.In(loc))
	groups, orderedKeys, err := s.buildMemoriesIndex(ctx, user.ID, today, loc)
	if err != nil {
		return nil, err
	}

	years := make([]int, 0)
	yearSeen := make(map[int]bool)
	for _, k := range orderedKeys {
		y, _ := strconv.Atoi(k[:4])
		if !yearSeen[y] {
			yearSeen[y] = true
			years = append(years, y)
		}
	}
	if year == 0 {
		if len(years) > 0 {
			year = years[0]
		} else {
			year = today.Year()
		}
	}
	if year < 1 || year > 9999 {
		return nil, errValidation("年份无效")
	}

	prefix := fmt.Sprintf("%04d-", year)
	months := make([]int, 12)
	counts := make(map[string]int)
	moods := make(map[string]int)
	pictures := make(map[string]bool)
	journeys := make([]map[string]any, 0)
	visits := make(map[string]int)
	totalVisits := 0
	both := 0
	dayCount := 0
	var highlight *memoryGroup

	for _, k := range orderedKeys {
		if !strings.HasPrefix(k, prefix) {
			continue
		}
		g := groups[k]
		dayCount++
		mIdx, _ := strconv.Atoi(k[5:7])
		if mIdx >= 1 && mIdx <= 12 {
			months[mIdx-1]++
		}
		for ck, cv := range g.Counts {
			counts[ck] += cv
		}
		for _, m := range g.Moods {
			moods[m]++
		}
		for _, p := range g.Pictures {
			pictures[p] = true
		}
		if len(g.Authors) > 1 {
			both++
		}
		for _, tr := range g.Journeys {
			for _, v := range tr.Visits {
				visits[v]++
				totalVisits++
			}
			journeys = append(journeys, map[string]any{
				"id":     tr.ID,
				"date":   tr.Date,
				"title":  tr.Title,
				"visits": len(tr.Visits),
				"photos": tr.Photos,
			})
		}
		// orderedKeys is descending, so strict > prefers the more recent day on ties (matching Python max()).
		if highlight == nil || len(g.IDs) > len(highlight.IDs) {
			highlight = g
		}
	}

	type kv struct {
		k string
		n int
	}
	topMoodsSrc := make([]kv, 0, len(moods))
	for k, n := range moods {
		topMoodsSrc = append(topMoodsSrc, kv{k, n})
	}
	sort.Slice(topMoodsSrc, func(i, j int) bool {
		if topMoodsSrc[i].n != topMoodsSrc[j].n {
			return topMoodsSrc[i].n > topMoodsSrc[j].n
		}
		return topMoodsSrc[i].k < topMoodsSrc[j].k
	})
	if len(topMoodsSrc) > 3 {
		topMoodsSrc = topMoodsSrc[:3]
	}
	topMoods := make([]map[string]any, 0, len(topMoodsSrc))
	for _, x := range topMoodsSrc {
		topMoods = append(topMoods, map[string]any{"emoji": x.k, "count": x.n})
	}

	topPlacesSrc := make([]kv, 0, len(visits))
	for k, n := range visits {
		topPlacesSrc = append(topPlacesSrc, kv{k, n})
	}
	sort.Slice(topPlacesSrc, func(i, j int) bool {
		if topPlacesSrc[i].n != topPlacesSrc[j].n {
			return topPlacesSrc[i].n > topPlacesSrc[j].n
		}
		return topPlacesSrc[i].k < topPlacesSrc[j].k
	})
	if len(topPlacesSrc) > 3 {
		topPlacesSrc = topPlacesSrc[:3]
	}
	topPlaces := make([]map[string]any, 0, len(topPlacesSrc))
	for _, x := range topPlacesSrc {
		topPlaces = append(topPlaces, map[string]any{"name": x.k, "count": x.n})
	}

	var hl any
	if highlight != nil {
		hl = memoryCard(highlight)
	}
	return map[string]any{
		"year":          year,
		"years":         years,
		"months":        months,
		"days":          dayCount,
		"both_days":     both,
		"photos":        len(pictures),
		"posts":         counts["post"],
		"moods":         counts["mood"],
		"anniversaries": counts["anniversary"],
		"top_moods":     topMoods,
		"journeys":      journeys,
		"visits":        totalVisits,
		"top_places":    topPlaces,
		"highlight":     hl,
	}, nil
}
