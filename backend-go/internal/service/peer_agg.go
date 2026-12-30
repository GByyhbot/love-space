package service

import (
	"context"
	"encoding/json"
	"math"
	"sort"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const aggDaySec = 86400.0

type aggInterval struct {
	s, e float64
}

type aggSession struct {
	app    string
	masked bool
	start  float64
	end    float64
	ts     float64
	sec    int
}

type aggNowEvent struct {
	app    string
	masked bool
	since  float64
	ts     float64
}

type aggLiveApp struct {
	app    string
	masked bool
	start  float64
	end    float64
	ts     float64
	sec    int
}

type aggUsageLedger struct {
	screenSec         int64
	unlocks           int64
	longestSessionSec int64
	hourly            []int
	sessions          []map[string]any
	foldedCount       int64
	topApps           []map[string]any
	allAppsSec        int64
	currentApp        map[string]any
}

func aggDayBounds(day time.Time, loc *time.Location) (float64, float64) {
	start := float64(time.Date(day.Year(), day.Month(), day.Day(), 0, 0, 0, 0, loc).Unix())
	return start, start + aggDaySec
}

func mergeIntervals(intervals []aggInterval, gap float64) []aggInterval {
	items := make([]aggInterval, 0, len(intervals))
	for _, iv := range intervals {
		if iv.e > iv.s {
			items = append(items, iv)
		}
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].s != items[j].s {
			return items[i].s < items[j].s
		}
		return items[i].e < items[j].e
	})
	out := make([]aggInterval, 0, len(items))
	for _, iv := range items {
		if len(out) > 0 && iv.s <= out[len(out)-1].e+gap {
			if iv.e > out[len(out)-1].e {
				out[len(out)-1].e = iv.e
			}
		} else {
			out = append(out, iv)
		}
	}
	return out
}

func intersectIntervals(iv aggInterval, windows []aggInterval) []aggInterval {
	var out []aggInterval
	for _, w := range windows {
		a := math.Max(iv.s, w.s)
		b := math.Min(iv.e, w.e)
		if b > a {
			out = append(out, aggInterval{s: a, e: b})
		}
	}
	return out
}

func subtractIntervals(intervals, mask []aggInterval) []aggInterval {
	var out []aggInterval
	for _, iv := range intervals {
		cur := []aggInterval{iv}
		for _, m := range mask {
			var nxt []aggInterval
			for _, c := range cur {
				if m.e <= c.s || m.s >= c.e {
					nxt = append(nxt, c)
					continue
				}
				if c.s < m.s {
					nxt = append(nxt, aggInterval{s: c.s, e: m.s})
				}
				if m.e < c.e {
					nxt = append(nxt, aggInterval{s: m.e, e: c.e})
				}
			}
			cur = nxt
			if len(cur) == 0 {
				break
			}
		}
		for _, c := range cur {
			if c.e-c.s > 0 {
				out = append(out, c)
			}
		}
	}
	return out
}

func hourlyFromWindows(windows []aggInterval, start float64) []int {
	hourly := make([]int, 24)
	for _, w := range windows {
		cur := w.s
		for cur < w.e {
			idx := int(math.Floor((cur - start) / 3600.0))
			if idx < 0 || idx > 23 {
				break
			}
			chunkEnd := math.Min(w.e, start+float64(idx+1)*3600.0)
			hourly[idx] += int(math.RoundToEven(chunkEnd - cur))
			cur = chunkEnd
		}
	}
	return hourly
}

func parsePayloadDict(raw string) map[string]any {
	if strings.TrimSpace(raw) == "" {
		return map[string]any{}
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(raw), &m); err != nil || m == nil {
		return map[string]any{}
	}
	return m
}

// pyNumber matches Python isinstance(v, (int, float)) (excluding nil/string).
func pyNumber(v any) (float64, bool) {
	switch x := v.(type) {
	case float64:
		if math.IsNaN(x) || math.IsInf(x, 0) {
			return 0, false
		}
		return x, true
	case int:
		return float64(x), true
	case int64:
		return float64(x), true
	case bool:
		if x {
			return 1, true
		}
		return 0, true
	default:
		return 0, false
	}
}

func (s *Service) collectUsageSlice(
	ctx context.Context,
	userID string,
	start, end, dayCap float64,
	isToday bool,
	hasFloor bool,
	floorTS float64,
) ([]aggInterval, []aggSession, []aggNowEvent, *aggLiveApp, error) {
	clipStart := start
	if hasFloor && floorTS > clipStart {
		clipStart = floorTS
	}
	lo := start - 6*3600
	hi := end + 6*3600

	screenRows, err := s.store.ListPeerEventsByTypeWindow(ctx, userID, "state.screen", lo, hi)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	var closedWindows []aggInterval
	hasLastOff := false
	lastOff := 0.0
	for _, r := range screenRows {
		p := parsePayloadDict(r.Payload)
		sec, secOK := pyNumber(p["session_sec"])
		if r.TS <= dayCap {
			onBool, hasOn := p["on"].(bool)
			if (hasOn && !onBool) || (secOK && sec > 0) {
				if !hasLastOff || r.TS > lastOff {
					lastOff = r.TS
					hasLastOff = true
				}
			}
		}
		if secOK && sec > 0 {
			s0 := math.Max(clipStart, r.TS-sec)
			e0 := math.Min(dayCap, r.TS)
			if e0 > s0 {
				closedWindows = append(closedWindows, aggInterval{s: s0, e: e0})
			}
		}
	}
	closedScreenWindows := mergeIntervals(closedWindows, 1.0)

	sessLo := lo
	if hasFloor {
		sessLo = clipStart - 6*3600
	}
	sessRows, err := s.store.ListPeerEventsByTypeWindow(ctx, userID, "usage.session", sessLo, hi)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	rawSessions := make([]aggSession, 0, len(sessRows))
	for _, r := range sessRows {
		p := parsePayloadDict(r.Payload)
		var s0 float64
		if sv, has := p["start"]; has && sv != nil {
			if f, ok := pyNumber(sv); ok {
				s0 = store.TSToSec(f)
			}
		} else {
			dur, _ := pyNumber(p["dur"])
			s0 = r.TS - dur
		}
		e0 := r.TS
		if ev, has := p["end"]; has && ev != nil {
			if f, ok := pyNumber(ev); ok {
				e0 = store.TSToSec(f)
			}
		}
		a := math.Max(clipStart, s0)
		b := math.Min(dayCap, e0)
		if b <= a || (hasFloor && b-a < 1.0) {
			continue
		}
		app := strings.TrimSpace(stringOrEmpty(p["app"]))
		if app == "" {
			app = "某个应用"
		}
		masked, _ := p["masked"].(bool)
		rawSessions = append(rawSessions, aggSession{
			app:    app,
			masked: masked,
			start:  a,
			end:    b,
			ts:     r.TS,
		})
	}

	nowLo := lo
	if hasFloor {
		nowLo = clipStart
	}
	nowRows, err := s.store.ListPeerEventsByTypeWindow(ctx, userID, "usage.now", nowLo, dayCap)
	if err != nil {
		return nil, nil, nil, nil, err
	}
	nowEvents := make([]aggNowEvent, 0, len(nowRows))
	for _, r := range nowRows {
		if hasFloor && r.TS <= floorTS {
			continue
		}
		p := parsePayloadDict(r.Payload)
		app := strings.TrimSpace(stringOrEmpty(p["app"]))
		if app == "" {
			continue
		}
		since := r.TS
		if sv, has := p["since"]; has && sv != nil {
			if f, ok := pyNumber(sv); ok {
				since = store.TSToSec(f)
			}
		}
		masked, _ := p["masked"].(bool)
		nowEvents = append(nowEvents, aggNowEvent{
			app:    app,
			masked: masked,
			since:  since,
			ts:     r.TS,
		})
	}

	var live *aggLiveApp
	if isToday && len(nowEvents) > 0 {
		latest := nowEvents[len(nowEvents)-1]
		dead := false
		if hasLastOff {
			if latest.ts <= lastOff+5.0 || latest.since < lastOff {
				dead = true
			}
		}
		if !dead {
			for _, s_ := range rawSessions {
				if s_.end >= latest.since && (s_.end >= latest.ts-2.0 || s_.start > latest.since) {
					dead = true
					break
				}
			}
		}
		if !dead && dayCap-latest.ts > 600 {
			dead = true
		}
		if !dead {
			liveStart := math.Max(clipStart, latest.since)
			if hasLastOff && lastOff > liveStart {
				liveStart = lastOff
			}
			if dayCap-liveStart >= 1.0 {
				live = &aggLiveApp{
					app:    latest.app,
					masked: latest.masked,
					start:  liveStart,
					end:    dayCap,
					ts:     latest.ts,
					sec:    int(math.RoundToEven(dayCap - liveStart)),
				}
			}
		}
	}

	var active []aggInterval
	if len(closedScreenWindows) > 0 {
		active = append([]aggInterval{}, closedScreenWindows...)
		var orphans []aggInterval
		for _, s_ := range rawSessions {
			if len(intersectIntervals(aggInterval{s: s_.start, e: s_.end}, active)) == 0 {
				orphans = append(orphans, aggInterval{s: s_.start, e: s_.end})
			}
		}
		if len(orphans) > 0 {
			active = mergeIntervals(append(active, orphans...), 1.0)
		}
		if live != nil {
			active = mergeIntervals(append(active, aggInterval{s: live.start, e: live.end}), 1.0)
		}
	} else if len(rawSessions) > 0 || live != nil {
		base := make([]aggInterval, 0, len(rawSessions)+1)
		for _, s_ := range rawSessions {
			base = append(base, aggInterval{s: s_.start, e: s_.end})
		}
		if live != nil {
			base = append(base, aggInterval{s: live.start, e: live.end})
		}
		active = mergeIntervals(base, 1.0)
	}

	return active, rawSessions, nowEvents, live, nil
}

func appendNowRuns(
	nowEvents []aggNowEvent,
	rawSessions []aggSession,
	live *aggLiveApp,
	active []aggInterval,
	claimed *[]aggInterval,
	canonical *[]aggSession,
) []aggSession {
	type runKey struct {
		app   string
		since int64
	}
	type runItem struct {
		app    string
		masked bool
		start  float64
		end    float64
		lastTS float64
	}
	idxByKey := make(map[runKey]int)
	order := make([]runItem, 0)
	for _, ev := range nowEvents {
		k := runKey{app: ev.app, since: int64(math.RoundToEven(ev.since))}
		if idx, exists := idxByKey[k]; exists {
			if ev.ts > order[idx].end {
				order[idx].end = ev.ts
			}
			if ev.ts > order[idx].lastTS {
				order[idx].lastTS = ev.ts
			}
		} else {
			idxByKey[k] = len(order)
			order = append(order, runItem{
				app:    ev.app,
				masked: ev.masked,
				start:  ev.since,
				end:    ev.ts,
				lastTS: ev.ts,
			})
		}
	}
	if live != nil {
		k := runKey{app: live.app, since: int64(math.RoundToEven(live.start))}
		if idx, exists := idxByKey[k]; exists && live.end > order[idx].end {
			order[idx].end = live.end
		}
	}

	startsMap := make(map[float64]struct{}, len(rawSessions)+len(nowEvents))
	for _, s_ := range rawSessions {
		startsMap[s_.start] = struct{}{}
	}
	for _, ev := range nowEvents {
		startsMap[ev.since] = struct{}{}
	}
	otherStarts := make([]float64, 0, len(startsMap))
	for x := range startsMap {
		otherStarts = append(otherStarts, x)
	}
	sort.Float64s(otherStarts)

	var added []aggSession
	for _, run := range order {
		runEnd := run.end
		for _, x := range otherStarts {
			if x > run.start+1.0 {
				if x < runEnd {
					runEnd = x
				}
				break
			}
		}
		for _, iv := range intersectIntervals(aggInterval{s: run.start, e: runEnd}, active) {
			for _, rem := range subtractIntervals([]aggInterval{iv}, *claimed) {
				if rem.e-rem.s >= 1.0 {
					item := aggSession{
						app:    run.app,
						masked: run.masked,
						start:  rem.s,
						end:    rem.e,
						ts:     run.lastTS,
						sec:    int(math.RoundToEven(rem.e - rem.s)),
					}
					*canonical = append(*canonical, item)
					added = append(added, item)
					*claimed = append(*claimed, rem)
				}
			}
		}
		*claimed = mergeIntervals(*claimed, 1.0)
	}
	return added
}

func formatLiveApp(live *aggLiveApp) map[string]any {
	if live == nil {
		return nil
	}
	return map[string]any{
		"app":    live.app,
		"masked": live.masked,
		"start":  model.JSONFloat(live.start),
		"end":    model.JSONFloat(live.end),
		"ts":     model.JSONFloat(live.ts),
		"sec":    live.sec,
	}
}

func formatCanonicalSessions(canonical []aggSession) []map[string]any {
	out := make([]map[string]any, 0, len(canonical))
	for _, s_ := range canonical {
		if s_.sec > 0 {
			out = append(out, map[string]any{
				"app":    s_.app,
				"sec":    s_.sec,
				"start":  model.JSONFloat(s_.start),
				"end":    model.JSONFloat(s_.end),
				"ts":     model.JSONFloat(s_.ts),
				"masked": s_.masked,
				"folded": false,
			})
		}
	}
	return out
}

func buildTop5(agg map[string]int64) []map[string]any {
	type pair struct {
		app string
		sec int64
	}
	list := make([]pair, 0, len(agg))
	for a, v := range agg {
		list = append(list, pair{app: a, sec: v})
	}
	sort.Slice(list, func(i, j int) bool {
		if list[i].sec != list[j].sec {
			return list[i].sec > list[j].sec
		}
		return list[i].app < list[j].app
	})
	if len(list) > 5 {
		list = list[:5]
	}
	out := make([]map[string]any, 0, len(list))
	for _, p := range list {
		out = append(out, map[string]any{"app": p.app, "sec": p.sec})
	}
	return out
}

func capTop5ToScreen(top5 []map[string]any, screenSec int64) ([]map[string]any, int64) {
	kept := make([]map[string]any, 0, len(top5))
	var acc int64
	for _, it := range top5 {
		sec, _ := it["sec"].(int64)
		rem := screenSec - acc
		if rem < 0 {
			rem = 0
		}
		take := sec
		if rem < take {
			take = rem
		}
		if take > 0 {
			kept = append(kept, map[string]any{"app": it["app"], "sec": take})
			acc += take
		}
	}
	return kept, acc
}

func (s *Service) reconcileUsageDay(ctx context.Context, userID, dayStr string, loc *time.Location, nowSec float64) (*aggUsageLedger, error) {
	dayParsed, err := time.Parse("2006-01-02", dayStr)
	if err != nil {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}
	start, end := aggDayBounds(dayParsed, loc)
	dayCap := math.Min(end, nowSec)
	isToday := nowSec >= start && nowSec < end

	snap, err := s.store.GetPeerUsageSnapshot(ctx, userID, dayStr)
	if err != nil {
		return nil, err
	}

	if snap != nil {
		snapEnd := math.Max(start, math.Min(dayCap, snap.SnapshotEnd))

		var rawWin []aggInterval
		var winArr []any
		if json.Unmarshal([]byte(snap.ScreenWindowsJSON), &winArr) == nil {
			for _, w := range winArr {
				pair, ok := w.([]any)
				if !ok || len(pair) != 2 {
					continue
				}
				f0, ok0 := pyNumber(pair[0])
				f1, ok1 := pyNumber(pair[1])
				if !ok0 || !ok1 {
					continue
				}
				s0 := math.Max(start, f0)
				e0 := math.Min(snapEnd, f1)
				if e0 > s0 {
					rawWin = append(rawWin, aggInterval{s: s0, e: e0})
				}
			}
		}
		snapWindows := mergeIntervals(rawWin, 1.0)

		var snapSessions []aggSession
		var sessArr []any
		if json.Unmarshal([]byte(snap.SessionsJSON), &sessArr) == nil {
			for _, item := range sessArr {
				m, ok := item.(map[string]any)
				if !ok {
					continue
				}
				f0, _ := pyNumber(m["start"])
				f1, _ := pyNumber(m["end"])
				s0 := math.Max(start, f0)
				e0 := math.Min(snapEnd, f1)
				if e0-s0 >= 1.0 {
					app := strings.TrimSpace(stringOrEmpty(m["app"]))
					if app == "" {
						app = "某个应用"
					}
					masked, _ := m["masked"].(bool)
					snapSessions = append(snapSessions, aggSession{
						app:    app,
						masked: masked,
						start:  s0,
						end:    e0,
						ts:     e0,
					})
				}
			}
		}

		tailActive, tailRawSessions, tailNow, live, err := s.collectUsageSlice(
			ctx, userID, start, end, dayCap, isToday, true, snapEnd,
		)
		if err != nil {
			return nil, err
		}

		var claimed []aggInterval
		var canonical []aggSession

		sort.SliceStable(snapSessions, func(i, j int) bool {
			if snapSessions[i].ts != snapSessions[j].ts {
				return snapSessions[i].ts > snapSessions[j].ts
			}
			return snapSessions[i].end > snapSessions[j].end
		})
		winSet := snapWindows
		if len(winSet) == 0 {
			winSet = []aggInterval{{s: start, e: snapEnd}}
		}
		for _, s_ := range snapSessions {
			for _, iv := range intersectIntervals(aggInterval{s: s_.start, e: s_.end}, winSet) {
				for _, rem := range subtractIntervals([]aggInterval{iv}, claimed) {
					if rem.e-rem.s >= 1.0 {
						canonical = append(canonical, aggSession{
							app:    s_.app,
							masked: s_.masked,
							start:  rem.s,
							end:    rem.e,
							ts:     s_.ts,
							sec:    int(math.RoundToEven(rem.e - rem.s)),
						})
						claimed = append(claimed, rem)
					}
				}
			}
			claimed = mergeIntervals(claimed, 1.0)
		}

		var tailCanonical []aggSession
		sort.SliceStable(tailRawSessions, func(i, j int) bool {
			if tailRawSessions[i].ts != tailRawSessions[j].ts {
				return tailRawSessions[i].ts > tailRawSessions[j].ts
			}
			return tailRawSessions[i].end > tailRawSessions[j].end
		})
		for _, s_ := range tailRawSessions {
			for _, iv := range intersectIntervals(aggInterval{s: s_.start, e: s_.end}, tailActive) {
				for _, rem := range subtractIntervals([]aggInterval{iv}, claimed) {
					if rem.e-rem.s >= 1.0 {
						item := aggSession{
							app:    s_.app,
							masked: s_.masked,
							start:  rem.s,
							end:    rem.e,
							ts:     s_.ts,
							sec:    int(math.RoundToEven(rem.e - rem.s)),
						}
						canonical = append(canonical, item)
						tailCanonical = append(tailCanonical, item)
						claimed = append(claimed, rem)
					}
				}
			}
			claimed = mergeIntervals(claimed, 1.0)
		}
		tailCanonical = append(tailCanonical, appendNowRuns(tailNow, tailRawSessions, live, tailActive, &claimed, &canonical)...)

		active := mergeIntervals(append(append([]aggInterval{}, snapWindows...), tailActive...), 1.0)
		var screenSec, longest int64
		var hourly []int
		if len(snapWindows) > 0 {
			for _, w := range active {
				d := int64(math.RoundToEven(w.e - w.s))
				screenSec += d
				if d > longest {
					longest = d
				}
			}
			hourly = hourlyFromWindows(active, start)
		} else {
			var tailSec, tailMax int64
			for _, w := range tailActive {
				d := int64(math.RoundToEven(w.e - w.s))
				tailSec += d
				if d > tailMax {
					tailMax = d
				}
			}
			screenSec = snap.ScreenSec + tailSec
			baseLongest := int64(0)
			if screenSec == snap.ScreenSec {
				baseLongest = snap.ScreenSec
			}
			longest = baseLongest
			if tailMax > longest {
				longest = tailMax
			}
			baseHourly := make([]int, 24)
			var parsedH []int
			if json.Unmarshal([]byte(snap.HourlyJSON), &parsedH) == nil && len(parsedH) == 24 {
				baseHourly = parsedH
			}
			tailHourly := hourlyFromWindows(tailActive, start)
			hourly = make([]int, 24)
			for i := range 24 {
				hourly[i] = baseHourly[i] + tailHourly[i]
			}
		}

		dailyRow, err := s.store.GetPeerUsageDaily(ctx, userID, dayStr)
		if err != nil {
			return nil, err
		}
		unlocks := snap.Unlocks
		if dailyRow != nil && dailyRow.Unlocks > unlocks {
			unlocks = dailyRow.Unlocks
		}

		folded := snap.FoldedCount
		for _, s_ := range tailCanonical {
			if s_.sec > 0 && s_.sec < 10 {
				folded++
			}
		}

		sort.SliceStable(canonical, func(i, j int) bool {
			if canonical[i].end != canonical[j].end {
				return canonical[i].end > canonical[j].end
			}
			return canonical[i].start > canonical[j].start
		})
		sessions := formatCanonicalSessions(canonical)

		agg := make(map[string]int64)
		for _, s_ := range canonical {
			if s_.sec > 0 {
				agg[s_.app] += int64(s_.sec)
			}
		}
		if len(snapSessions) == 0 {
			var parsedTop []map[string]any
			if json.Unmarshal([]byte(snap.TopAppsJSON), &parsedTop) == nil {
				for _, it := range parsedTop {
					aName := stringOrEmpty(it["app"])
					if aName == "" {
						continue
					}
					secF, _ := pyNumber(it["sec"])
					aSec := int64(secF)
					if aSec > 0 {
						agg[aName] += aSec
					}
				}
			}
		}
		var allAppsSec int64
		for _, v := range agg {
			allAppsSec += v
		}
		top5 := buildTop5(agg)
		if screenSec > 0 {
			top5, _ = capTop5ToScreen(top5, screenSec)
			if screenSec < allAppsSec {
				allAppsSec = screenSec
			}
		}
		return &aggUsageLedger{
			screenSec:         screenSec,
			unlocks:           unlocks,
			longestSessionSec: longest,
			hourly:            hourly,
			sessions:          sessions,
			foldedCount:       folded,
			topApps:           top5,
			allAppsSec:        allAppsSec,
			currentApp:        formatLiveApp(live),
		}, nil
	}

	// No snapshot: full reconciliation from peer_events.
	active, rawSessions, nowEvents, live, err := s.collectUsageSlice(
		ctx, userID, start, end, dayCap, isToday, false, 0,
	)
	if err != nil {
		return nil, err
	}

	var claimed []aggInterval
	var canonical []aggSession
	sort.SliceStable(rawSessions, func(i, j int) bool {
		if rawSessions[i].ts != rawSessions[j].ts {
			return rawSessions[i].ts > rawSessions[j].ts
		}
		return rawSessions[i].end > rawSessions[j].end
	})
	for _, s_ := range rawSessions {
		for _, iv := range intersectIntervals(aggInterval{s: s_.start, e: s_.end}, active) {
			for _, rem := range subtractIntervals([]aggInterval{iv}, claimed) {
				if rem.e-rem.s >= 1.0 {
					canonical = append(canonical, aggSession{
						app:    s_.app,
						masked: s_.masked,
						start:  rem.s,
						end:    rem.e,
						ts:     s_.ts,
						sec:    int(math.RoundToEven(rem.e - rem.s)),
					})
					claimed = append(claimed, rem)
				}
			}
		}
		claimed = mergeIntervals(claimed, 1.0)
	}
	appendNowRuns(nowEvents, rawSessions, live, active, &claimed, &canonical)

	var screenSec, unlocks, longest int64
	hourly := make([]int, 24)
	var fallback *store.PeerUsageDailyRow
	if len(active) > 0 {
		for _, w := range active {
			d := int64(math.RoundToEven(w.e - w.s))
			screenSec += d
			if d > longest {
				longest = d
			}
		}
		hourly = hourlyFromWindows(active, start)
		row, err := s.store.GetPeerUsageDaily(ctx, userID, dayStr)
		if err != nil {
			return nil, err
		}
		if row != nil {
			unlocks = row.Unlocks
		}
	} else {
		row, err := s.store.GetPeerUsageDaily(ctx, userID, dayStr)
		if err != nil {
			return nil, err
		}
		fallback = row
		if fallback != nil {
			screenSec = fallback.ScreenSec
			unlocks = fallback.Unlocks
		}
	}

	sort.SliceStable(canonical, func(i, j int) bool {
		if canonical[i].end != canonical[j].end {
			return canonical[i].end > canonical[j].end
		}
		return canonical[i].start > canonical[j].start
	})
	sessions := formatCanonicalSessions(canonical)
	var folded int64
	agg := make(map[string]int64)
	for _, s_ := range canonical {
		if s_.sec > 0 {
			if s_.sec < 10 {
				folded++
			}
			agg[s_.app] += int64(s_.sec)
		}
	}
	var allAppsSec int64
	for _, v := range agg {
		allAppsSec += v
	}
	top5 := buildTop5(agg)
	if len(top5) == 0 && fallback != nil && strings.TrimSpace(fallback.TopApps) != "" {
		var parsed []map[string]any
		if json.Unmarshal([]byte(fallback.TopApps), &parsed) == nil {
			for _, it := range parsed {
				aName := stringOrEmpty(it["app"])
				if aName == "" {
					continue
				}
				secF, _ := pyNumber(it["sec"])
				top5 = append(top5, map[string]any{"app": aName, "sec": int64(secF)})
				if len(top5) >= 5 {
					break
				}
			}
		}
	}
	if screenSec > 0 {
		var acc int64
		top5, acc = capTop5ToScreen(top5, screenSec)
		if len(agg) == 0 && acc > allAppsSec {
			allAppsSec = acc
		}
	}

	return &aggUsageLedger{
		screenSec:         screenSec,
		unlocks:           unlocks,
		longestSessionSec: longest,
		hourly:            hourly,
		sessions:          sessions,
		foldedCount:       folded,
		topApps:           top5,
		allAppsSec:        allAppsSec,
		currentApp:        formatLiveApp(live),
	}, nil
}

func (s *Service) peerCurrentApp(ctx context.Context, userID string, policy map[string]any, loc *time.Location, nowTime time.Time) (map[string]any, error) {
	if policy["app_level"] != "stream" || policy["usage_level"] == "off" {
		return nil, nil
	}
	dayStr := nowTime.In(loc).Format("2006-01-02")
	led, err := s.reconcileUsageDay(ctx, userID, dayStr, loc, float64(nowTime.UnixNano())/1e9)
	if err != nil {
		return nil, err
	}
	return led.currentApp, nil
}

func (s *Service) peerNetworkEvents(ctx context.Context, userID string, start, end float64, policy map[string]any) ([]map[string]any, error) {
	level, _ := policy["network_level"].(string)
	if level == "" {
		level = "ssid"
	}
	if level == "off" {
		return []map[string]any{}, nil
	}
	rows, err := s.store.ListPeerEventsByTypeWindow(ctx, userID, "state.net", start, end)
	if err != nil {
		return nil, err
	}
	sort.SliceStable(rows, func(i, j int) bool {
		return rows[i].TS > rows[j].TS
	})
	out := make([]map[string]any, 0, len(rows))
	for _, r := range rows {
		p := parsePayloadDict(r.Payload)
		ssid := ""
		if level == "ssid" {
			ssid = stringOrEmpty(p["ssid"])
		}
		out = append(out, map[string]any{
			"ts":   model.JSONFloat(r.TS),
			"net":  stringOrEmpty(p["net"]),
			"ssid": ssid,
		})
	}
	return out, nil
}

func (s *Service) peerCurrentNetwork(ctx context.Context, userID string, policy map[string]any, fallback []map[string]any) (map[string]any, error) {
	level, _ := policy["network_level"].(string)
	if level == "" {
		level = "ssid"
	}
	if level == "off" {
		return nil, nil
	}
	row, err := s.store.GetPeerLocationLatest(ctx, userID)
	if err != nil {
		return nil, err
	}
	if row != nil && row.Net.Valid && row.Net.String != "" {
		ts := row.Updated
		if row.StateUpdated.Valid {
			ts = row.StateUpdated.Float64
		}
		ssid := ""
		if level == "ssid" && row.Wifi.Valid {
			ssid = row.Wifi.String
		}
		return map[string]any{
			"ts":   model.JSONFloat(store.TSToSec(ts)),
			"net":  row.Net.String,
			"ssid": ssid,
		}, nil
	}
	if len(fallback) > 0 {
		return fallback[0], nil
	}
	return nil, nil
}

func (s *Service) peerUsageDailyFor(ctx context.Context, userID, dayStr string, policy map[string]any, loc *time.Location, nowSec float64) (map[string]any, bool, error) {
	usageLevel, _ := policy["usage_level"].(string)
	if usageLevel == "" {
		usageLevel = "full"
	}
	appLevel, _ := policy["app_level"].(string)
	if appLevel == "" {
		appLevel = "full"
	}
	if usageLevel == "off" {
		return map[string]any{}, true, nil
	}

	led, err := s.reconcileUsageDay(ctx, userID, dayStr, loc, nowSec)
	if err != nil {
		return nil, false, err
	}
	dayParsed, err := time.Parse("2006-01-02", dayStr)
	if err != nil {
		return nil, false, errValidation("日期格式应为 YYYY-MM-DD")
	}
	yDayStr := dayParsed.AddDate(0, 0, -1).Format("2006-01-02")
	yLed, err := s.reconcileUsageDay(ctx, userID, yDayStr, loc, nowSec)
	if err != nil {
		return nil, false, err
	}
	start, end := aggDayBounds(dayParsed, loc)
	netEv, err := s.peerNetworkEvents(ctx, userID, start, end, policy)
	if err != nil {
		return nil, false, err
	}
	curNet, err := s.peerCurrentNetwork(ctx, userID, policy, netEv)
	if err != nil {
		return nil, false, err
	}

	body := map[string]any{
		"screen_sec":           led.screenSec,
		"unlocks":              led.unlocks,
		"longest_session_sec":  led.longestSessionSec,
		"yesterday_screen_sec": yLed.screenSec,
		"network_events":       netEv,
		"current_network":      curNet,
	}
	if usageLevel == "full" {
		body["hourly"] = led.hourly
	}
	if appLevel != "off" && usageLevel == "full" {
		body["top_apps"] = led.topApps
	}
	if appLevel == "stream" && usageLevel == "full" {
		fold := policy["fold_short"] != false
		body["folded_count"] = led.foldedCount
		if fold {
			filtered := make([]map[string]any, 0, len(led.sessions))
			for _, it := range led.sessions {
				if sec, ok := it["sec"].(int); ok && sec >= 10 {
					filtered = append(filtered, it)
				}
			}
			body["sessions"] = filtered
		} else {
			body["sessions"] = led.sessions
		}
	}
	return body, false, nil
}
