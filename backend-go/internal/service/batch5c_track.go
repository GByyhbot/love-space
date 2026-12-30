package service

import (
	"context"
	"math"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	trkMaxAccNative   = 50.0
	trkMaxAccAmap     = 100.0
	trkMaxImpliedSpd  = 45.0
	trkStayRadiusM    = 80.0
	trkStayMinSec     = 300.0
	trkGridStep       = 0.005
	trkStillMax       = 0.5
	trkWalkMax        = 2.5
	trkBikeMax        = 7.0
	trkContGapSec     = 30.0 * 60.0
	trkFastGapSec     = 90.0
	trkMovingGapSec   = 150.0
	trkDaySec         = 86400.0
	trkHomeEnterM     = 150.0
	trkTSMSThreshold  = 1e11
)

var trkDateRe = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)

type trkPoint struct {
	TS        float64
	Lat       float64
	Lng       float64
	Acc       *float64
	Speed     *float64
	PlaceName string
	Trigger   string
	Src       string
}

func (p trkPoint) toMap() map[string]any {
	var acc, spd any
	if p.Acc != nil {
		acc = *p.Acc
	}
	if p.Speed != nil {
		spd = *p.Speed
	}
	return map[string]any{
		"ts":         p.TS,
		"lat":        p.Lat,
		"lng":        p.Lng,
		"acc":        acc,
		"speed":      spd,
		"place_name": p.PlaceName,
		"trigger":    p.Trigger,
	}
}

func (p trkPoint) toDisplayMap(lat, lng float64, pn string, spd float64) map[string]any {
	var acc any
	if p.Acc != nil {
		acc = *p.Acc
	}
	return map[string]any{
		"ts":         p.TS,
		"lat":        lat,
		"lng":        lng,
		"acc":        acc,
		"speed":      spd,
		"place_name": pn,
	}
}

func trkToSec(v float64) float64 {
	if v > trkTSMSThreshold {
		return v / 1000.0
	}
	return v
}

func trkRound1(v float64) float64 {
	return math.Round(v*10) / 10
}

func trkHaversineM(lat1, lng1, lat2, lng2 float64) float64 {
	const R = 6371000.0
	dlat := (lat2 - lat1) * math.Pi / 180.0
	dlng := (lng2 - lng1) * math.Pi / 180.0
	a := math.Sin(dlat/2)*math.Sin(dlat/2) +
		math.Cos(lat1*math.Pi/180.0)*math.Cos(lat2*math.Pi/180.0)*
			math.Sin(dlng/2)*math.Sin(dlng/2)
	if a > 1.0 {
		a = 1.0
	}
	return 2 * R * math.Asin(math.Sqrt(a))
}

func trkGridRound(v float64) float64 {
	return math.Round(v/trkGridStep) * trkGridStep
}

func trkAccLimit(src string) float64 {
	if strings.ToLower(strings.TrimSpace(src)) == "amap" {
		return trkMaxAccAmap
	}
	return trkMaxAccNative
}

func trkFilterPoints(rows []trkPoint) []trkPoint {
	pts := make([]trkPoint, 0, len(rows))
	for _, r := range rows {
		if r.Lat < -90 || r.Lat > 90 || r.Lng < -180 || r.Lng > 180 {
			continue
		}
		if r.Acc != nil && (*r.Acc < 0 || *r.Acc > trkAccLimit(r.Src)) {
			continue
		}
		pts = append(pts, trkPoint{
			TS:        r.TS,
			Lat:       r.Lat,
			Lng:       r.Lng,
			Acc:       r.Acc,
			Speed:     r.Speed,
			PlaceName: strings.TrimSpace(r.PlaceName),
			Trigger:   strings.TrimSpace(r.Trigger),
			Src:       r.Src,
		})
	}
	sort.SliceStable(pts, func(i, j int) bool {
		if pts[i].TS != pts[j].TS {
			return pts[i].TS < pts[j].TS
		}
		ai := math.Inf(1)
		if pts[i].Acc != nil {
			ai = *pts[i].Acc
		}
		aj := math.Inf(1)
		if pts[j].Acc != nil {
			aj = *pts[j].Acc
		}
		return ai < aj
	})
	kept := make([]trkPoint, 0, len(pts))
	for _, p := range pts {
		if len(kept) > 0 {
			prev := kept[len(kept)-1]
			dts := p.TS - prev.TS
			if dts == 0 {
				continue
			}
			if dts > 0 && trkHaversineM(prev.Lat, prev.Lng, p.Lat, p.Lng)/dts > trkMaxImpliedSpd {
				continue
			}
		}
		kept = append(kept, p)
	}
	return kept
}

func trkTotalDistMaps(pts []map[string]any) float64 {
	total := 0.0
	for i := 1; i < len(pts); i++ {
		total += trkHaversineM(pts[i-1]["lat"].(float64), pts[i-1]["lng"].(float64), pts[i]["lat"].(float64), pts[i]["lng"].(float64))
	}
	return total
}

func trkTotalDistPts(pts []trkPoint) float64 {
	total := 0.0
	for i := 1; i < len(pts); i++ {
		total += trkHaversineM(pts[i-1].Lat, pts[i-1].Lng, pts[i].Lat, pts[i].Lng)
	}
	return total
}

func trkSafeAcc(p trkPoint) float64 {
	if p.Acc == nil || *p.Acc <= 0 {
		return 50.0
	}
	if *p.Acc < 1.0 {
		return 1.0
	}
	return *p.Acc
}

func trkSelectRealAnchor(members []trkPoint) trkPoint {
	if len(members) == 1 {
		return members[0]
	}
	var sumW, sumLat, sumLng float64
	for _, m := range members {
		a := trkSafeAcc(m)
		w := 1.0 / (a * a)
		sumW += w
		sumLat += w * m.Lat
		sumLng += w * m.Lng
	}
	cLat, cLng := sumLat/sumW, sumLng/sumW
	best := members[0]
	bestAcc := trkSafeAcc(best)
	bestDist := trkHaversineM(best.Lat, best.Lng, cLat, cLng)
	for _, cand := range members[1:] {
		ca := trkSafeAcc(cand)
		d := trkHaversineM(cand.Lat, cand.Lng, cLat, cLng)
		if d < bestDist-1e-6 || (math.Abs(d-bestDist) <= 1e-6 && ca < bestAcc) {
			best = cand
			bestAcc = ca
			bestDist = d
		}
	}
	return best
}

func trkSpeedVal(p trkPoint) float64 {
	if p.Speed == nil {
		return 0.0
	}
	return *p.Speed
}

func trkBreaksContinuity(a, b trkPoint, sameStay bool) bool {
	gap := b.TS - a.TS
	if gap > trkContGapSec {
		return true
	}
	fast := math.Min(trkSpeedVal(a), trkSpeedVal(b)) >= trkWalkMax
	limit := trkMovingGapSec
	if fast {
		limit = trkFastGapSec
	}
	if gap <= limit {
		return false
	}
	return math.Max(math.Abs(trkSpeedVal(a)), math.Abs(trkSpeedVal(b))) > trkStillMax || !sameStay
}

type trkStayRange struct {
	startI int
	endI   int
	anchor trkPoint
}

func trkClusterStays(pts []trkPoint) ([]map[string]any, []trkStayRange) {
	stays := make([]map[string]any, 0)
	ranges := make([]trkStayRange, 0)
	n := len(pts)
	i := 0
	for i < n {
		members := []trkPoint{pts[i]}
		j := i
		cLat, cLng := pts[i].Lat, pts[i].Lng
		for j+1 < n {
			nxt := pts[j+1]
			if trkBreaksContinuity(pts[j], nxt, true) {
				break
			}
			if trkHaversineM(cLat, cLng, nxt.Lat, nxt.Lng) > trkStayRadiusM {
				break
			}
			j++
			members = append(members, nxt)
			var sLat, sLng float64
			for _, m := range members {
				sLat += m.Lat
				sLng += m.Lng
			}
			cLat = sLat / float64(len(members))
			cLng = sLng / float64(len(members))
		}
		span := pts[j].TS - pts[i].TS
		if span >= trkStayMinSec && len(members) >= 2 {
			anchor := trkSelectRealAnchor(members)
			var leftAt any
			if j+1 < n {
				la := pts[j+1].TS
				if trkBreaksContinuity(pts[j], pts[j+1], false) {
					la = pts[j].TS
				}
				leftAt = la
			}
			stays = append(stays, map[string]any{
				"lat":          anchor.Lat,
				"lng":          anchor.Lng,
				"arrived_at":   pts[i].TS,
				"left_at":      leftAt,
				"duration_sec": int(span),
				"points":       len(members),
			})
			ranges = append(ranges, trkStayRange{startI: i, endI: j, anchor: anchor})
		}
		i = j + 1
	}
	return stays, ranges
}

func trkSpeedSegments(pts []map[string]any) []map[string]any {
	segs := make([]map[string]any, 0)
	for i := 1; i < len(pts); i++ {
		a, b := pts[i-1], pts[i]
		tsA, tsB := a["ts"].(float64), b["ts"].(float64)
		dts := tsB - tsA
		if dts <= 0 {
			continue
		}
		dist := trkHaversineM(a["lat"].(float64), a["lng"].(float64), b["lat"].(float64), b["lng"].(float64))
		v := dist / dts
		kind := "drive"
		if v < trkStillMax {
			kind = "still"
		} else if v <= trkWalkMax {
			kind = "walk"
		}
		if len(segs) > 0 && segs[len(segs)-1]["type"] == kind {
			segs[len(segs)-1]["end_ts"] = tsB
			segs[len(segs)-1]["distance_m"] = segs[len(segs)-1]["distance_m"].(float64) + dist
		} else {
			segs = append(segs, map[string]any{
				"type":       kind,
				"start_ts":   tsA,
				"end_ts":     tsB,
				"distance_m": dist,
			})
		}
	}
	for _, s := range segs {
		s["distance_m"] = trkRound1(s["distance_m"].(float64))
	}
	return segs
}

func trkClassifyTransport(seg []trkPoint) string {
	if len(seg) < 2 {
		return "walk"
	}
	var speeds []float64
	for i := 1; i < len(seg); i++ {
		dt := seg[i].TS - seg[i-1].TS
		if dt <= 0 {
			continue
		}
		v := trkHaversineM(seg[i-1].Lat, seg[i-1].Lng, seg[i].Lat, seg[i].Lng) / dt
		if v < trkStillMax {
			continue
		}
		speeds = append(speeds, v)
	}
	if len(speeds) == 0 {
		return "walk"
	}
	sort.Float64s(speeds)
	med := speeds[len(speeds)/2]
	if med < trkWalkMax {
		return "walk"
	}
	if med <= trkBikeMax {
		return "bike"
	}
	return "car"
}

func trkContinuousRuns(rows []trkPoint) [][]trkPoint {
	ordered := make([]trkPoint, len(rows))
	copy(ordered, rows)
	sort.SliceStable(ordered, func(i, j int) bool { return ordered[i].TS < ordered[j].TS })
	var runs [][]trkPoint
	start := 0
	for i := 0; i <= len(ordered); i++ {
		if i < len(ordered) && ordered[i].Trigger == "" {
			continue
		}
		var block []trkPoint
		if start < i {
			block = trkFilterPoints(ordered[start:i])
		}
		start = i + 1
		if len(block) == 0 {
			continue
		}
		stationary := make(map[int]bool)
		_, ranges := trkClusterStays(block)
		for _, rg := range ranges {
			for k := rg.startI + 1; k <= rg.endI; k++ {
				stationary[k] = true
			}
		}
		pos := 0
		for k := 1; k < len(block); k++ {
			if trkBreaksContinuity(block[k-1], block[k], stationary[k]) {
				runs = append(runs, block[pos:k])
				pos = k
			}
		}
		runs = append(runs, block[pos:])
	}
	return runs
}

func trkEmptyTrack() map[string]any {
	return map[string]any{
		"level":              "off",
		"points":             []map[string]any{},
		"stays":              []map[string]any{},
		"segments":           []map[string]any{},
		"distance_m":         0.0,
		"display_points":     []map[string]any{},
		"display_segments":   []map[string]any{},
		"display_distance_m": 0.0,
		"snapped":            false,
		"transport_segments": []map[string]any{},
		"transport_summary":  map[string]any{},
		"track_runs":         []map[string]any{},
		"latest":             nil,
	}
}

func (s *Service) trkNameStays(ctx context.Context, stays []map[string]any, pts []trkPoint) {
	type placeFence struct {
		name            string
		lat, lng, rad   float64
	}
	var fences []placeFence
	if rows, err := s.store.MainDB().QueryContext(ctx, `SELECT name, lat, lng, radius FROM peer_places`); err == nil {
		for rows.Next() {
			var pf placeFence
			var rad *float64
			if rows.Scan(&pf.name, &pf.lat, &pf.lng, &rad) == nil {
				pf.rad = 150.0
				if rad != nil && *rad > 0 {
					pf.rad = *rad
				}
				fences = append(fences, pf)
			}
		}
		_ = rows.Close()
	}
	for _, st := range stays {
		sLat, sLng := st["lat"].(float64), st["lng"].(float64)
		bestName := ""
		bestD := math.Inf(1)
		for _, pf := range fences {
			d := trkHaversineM(sLat, sLng, pf.lat, pf.lng)
			if d <= pf.rad && d < bestD {
				bestD = d
				bestName = pf.name
			}
		}
		if bestName != "" {
			st["place_name"] = bestName
			continue
		}
		arrived := st["arrived_at"].(float64)
		leftVal, hasLeft := st["left_at"].(float64)
		counts := make(map[string]int)
		latestTS := make(map[string]float64)
		for _, p := range pts {
			if p.TS < arrived {
				continue
			}
			if hasLeft && p.TS >= leftVal {
				continue
			}
			if p.PlaceName == "" {
				continue
			}
			counts[p.PlaceName]++
			if p.TS >= latestTS[p.PlaceName] {
				latestTS[p.PlaceName] = p.TS
			}
		}
		pick := ""
		pickCnt := -1
		pickTS := -1.0
		for k, cnt := range counts {
			lts := latestTS[k]
			if cnt > pickCnt || (cnt == pickCnt && lts > pickTS) {
				pick, pickCnt, pickTS = k, cnt, lts
			}
		}
		st["place_name"] = pick
	}
}

func (s *Service) trkLabelStays(ctx context.Context, userID string, track map[string]any) {
	if track["level"] != "exact" {
		return
	}
	stays, ok := track["stays"].([]map[string]any)
	if !ok || len(stays) == 0 {
		return
	}
	places, err := s.GetPeerPlaces(ctx, store.UserRow{ID: userID})
	if err != nil {
		return
	}
	type labeled struct {
		label    string
		lat, lng float64
	}
	var refs []labeled
	for _, kv := range [][2]string{{"home", "家"}, {"work", "单位"}} {
		if m, ok := places[kv[0]].(map[string]any); ok {
			lat, ok1 := pyNumber(m["lat"])
			lng, ok2 := pyNumber(m["lng"])
			if ok1 && ok2 {
				refs = append(refs, labeled{label: kv[1], lat: lat, lng: lng})
			}
		}
	}
	if len(refs) == 0 {
		return
	}
	for _, st := range stays {
		sLat, sLng := st["lat"].(float64), st["lng"].(float64)
		best := ""
		bestD := math.Inf(1)
		for _, rf := range refs {
			d := trkHaversineM(sLat, sLng, rf.lat, rf.lng)
			if d <= trkHomeEnterM && d < bestD {
				bestD = d
				best = rf.label
			}
		}
		if best != "" {
			st["place_name"] = best
		}
	}
}

func (s *Service) trkLatestFor(ctx context.Context, userID string, grid bool) map[string]any {
	var lat, lng, updated float64
	var pn string
	err := s.store.MainDB().QueryRowContext(ctx,
		`SELECT lat, lng, COALESCE(place_name,''), updated FROM peer_location_latest WHERE user=?`, userID,
	).Scan(&lat, &lng, &pn, &updated)
	if err != nil {
		return nil
	}
	if grid {
		lat = trkGridRound(lat)
		lng = trkGridRound(lng)
	}
	return map[string]any{
		"lat":        lat,
		"lng":        lng,
		"place_name": strings.TrimSpace(pn),
		"updated":    trkToSec(updated),
	}
}

func (s *Service) trkBuildDisplay(run []trkPoint, stays []map[string]any, ranges []trkStayRange) ([]map[string]any, []map[string]any, map[string]float64, float64) {
	summary := map[string]float64{"walk_m": 0.0, "bike_m": 0.0, "car_m": 0.0}
	if len(run) == 0 {
		return []map[string]any{}, []map[string]any{}, summary, 0.0
	}
	type movRun struct {
		startI, endI int
		pts          []trkPoint
		prevIdx      int // -1 for None
		nextIdx      int // -1 for None
	}
	byPrev := make(map[int][]movRun)
	cursor := 0
	prevIdx := -1
	for idx, rg := range ranges {
		if cursor < rg.startI {
			seg := make([]trkPoint, rg.startI-cursor)
			copy(seg, run[cursor:rg.startI])
			byPrev[prevIdx] = append(byPrev[prevIdx], movRun{startI: cursor, endI: rg.startI - 1, pts: seg, prevIdx: prevIdx, nextIdx: idx})
		}
		if rg.endI+1 > cursor {
			cursor = rg.endI + 1
		}
		prevIdx = idx
	}
	if cursor < len(run) {
		seg := make([]trkPoint, len(run)-cursor)
		copy(seg, run[cursor:])
		byPrev[prevIdx] = append(byPrev[prevIdx], movRun{startI: cursor, endI: len(run) - 1, pts: seg, prevIdx: prevIdx, nextIdx: -1})
	}

	anchorEndpoints := func(st map[string]any, startI, endI int, anchor trkPoint) []map[string]any {
		lat, lng := st["lat"].(float64), st["lng"].(float64)
		pn := stringOrEmpty(st["place_name"])
		if pn == "" {
			pn = anchor.PlaceName
		}
		eps := []map[string]any{anchor.toDisplayMap(lat, lng, pn, 0.0)}
		eps[0]["ts"] = run[startI].TS
		if endI > startI {
			e2 := anchor.toDisplayMap(lat, lng, pn, 0.0)
			e2["ts"] = run[endI].TS
			eps = append(eps, e2)
		}
		return eps
	}

	display := make([]map[string]any, 0, len(run))
	tSegs := make([]map[string]any, 0)
	emit := func(mr movRun) {
		var preAnchor, nextAnchor map[string]any
		if mr.prevIdx >= 0 && len(display) > 0 {
			preAnchor = display[len(display)-1]
		}
		if mr.nextIdx >= 0 {
			rg := ranges[mr.nextIdx]
			nextAnchor = anchorEndpoints(stays[mr.nextIdx], rg.startI, rg.startI, rg.anchor)[0]
		}
		bridged := make([]map[string]any, 0, len(mr.pts)+2)
		if preAnchor != nil {
			bridged = append(bridged, preAnchor)
		}
		for _, p := range mr.pts {
			bridged = append(bridged, p.toMap())
		}
		if nextAnchor != nil {
			bridged = append(bridged, nextAnchor)
		}
		dist := trkTotalDistMaps(bridged)
		if len(mr.pts) < 2 {
			summary["walk_m"] += dist
			for _, p := range mr.pts {
				display = append(display, p.toMap())
			}
			return
		}
		kind := trkClassifyTransport(mr.pts)
		ptStart := len(display)
		if preAnchor != nil {
			ptStart = len(display) - 1
		}
		for _, p := range mr.pts {
			display = append(display, p.toMap())
		}
		ptEnd := len(display) - 1
		if mr.nextIdx >= 0 {
			ptEnd = len(display)
		}
		summary[kind+"_m"] += dist
		tSegs = append(tSegs, map[string]any{
			"transport":       kind,
			"start_ts":        mr.pts[0].TS,
			"end_ts":          mr.pts[len(mr.pts)-1].TS,
			"distance_m":      trkRound1(dist),
			"raw_distance_m":  trkRound1(dist),
			"snapped":         false,
			"point_start_idx": ptStart,
			"point_end_idx":   ptEnd,
		})
	}

	for _, mr := range byPrev[-1] {
		emit(mr)
	}
	for idx, rg := range ranges {
		display = append(display, anchorEndpoints(stays[idx], rg.startI, rg.endI, rg.anchor)...)
		for _, mr := range byPrev[idx] {
			emit(mr)
		}
	}
	sr := map[string]float64{
		"walk_m": trkRound1(summary["walk_m"]),
		"bike_m": trkRound1(summary["bike_m"]),
		"car_m":  trkRound1(summary["car_m"]),
	}
	totalEff := trkRound1(sr["walk_m"] + sr["bike_m"] + sr["car_m"])
	return display, tSegs, sr, totalEff
}

func (s *Service) trackForUser(ctx context.Context, userID, day string, policy map[string]any, loc *time.Location) map[string]any {
	level := stringOrEmpty(policy["location_level"])
	if level == "" {
		level = "exact"
	}
	if level == "off" {
		return trkEmptyTrack()
	}
	tDay, _ := time.ParseInLocation("2006-01-02", day, loc)
	start := float64(tDay.Unix())
	end := start + trkDaySec

	var rows []trkPoint
	dbRows, err := s.store.MainDB().QueryContext(ctx,
		`SELECT ts, lat, lng, acc, speed, COALESCE(place_name,''), COALESCE(trigger,''), COALESCE(src,'')
		 FROM peer_location_points
		 WHERE user=? AND ((ts>=? AND ts<?) OR (ts>=? AND ts<?))
		 ORDER BY ts`,
		userID, start, end, start*1000.0, end*1000.0,
	)
	if err == nil {
		for dbRows.Next() {
			var p trkPoint
			if dbRows.Scan(&p.TS, &p.Lat, &p.Lng, &p.Acc, &p.Speed, &p.PlaceName, &p.Trigger, &p.Src) == nil {
				p.TS = trkToSec(p.TS)
				rows = append(rows, p)
			}
		}
		_ = dbRows.Close()
	}

	pts := trkFilterPoints(rows)
	stays, _ := trkClusterStays(pts)
	s.trkNameStays(ctx, stays, pts)

	if level == "street" {
		for _, st := range stays {
			st["lat"] = trkGridRound(st["lat"].(float64))
			st["lng"] = trkGridRound(st["lng"].(float64))
		}
		return map[string]any{
			"level":              "street",
			"points":             []map[string]any{},
			"stays":              stays,
			"segments":           []map[string]any{},
			"distance_m":         nil,
			"display_points":     []map[string]any{},
			"display_segments":   []map[string]any{},
			"display_distance_m": nil,
			"snapped":            false,
			"transport_segments": []map[string]any{},
			"transport_summary":  map[string]any{},
			"track_runs":         []map[string]any{},
			"latest":             s.trkLatestFor(ctx, userID, true),
		}
	}

	ptMaps := make([]map[string]any, len(pts))
	for i, p := range pts {
		ptMaps[i] = p.toMap()
	}
	trackRuns := make([]map[string]any, 0)
	rawSegs := make([]map[string]any, 0)
	dispPts := make([]map[string]any, 0)
	dispSegs := make([]map[string]any, 0)
	tSegs := make([]map[string]any, 0)
	sumMap := map[string]float64{"walk_m": 0.0, "bike_m": 0.0, "car_m": 0.0}
	totalEff := 0.0
	rawDist := 0.0

	for _, run := range trkContinuousRuns(rows) {
		if len(run) == 0 {
			continue
		}
		rStays, rRanges := trkClusterStays(run)
		s.trkNameStays(ctx, rStays, run)
		d, ts, tot, eff := s.trkBuildDisplay(run, rStays, rRanges)
		startIdx := len(dispPts)
		for _, seg := range ts {
			seg["point_start_idx"] = seg["point_start_idx"].(int) + startIdx
			seg["point_end_idx"] = seg["point_end_idx"].(int) + startIdx
		}
		trackRuns = append(trackRuns, map[string]any{"start_idx": startIdx, "point_count": len(d)})
		dispPts = append(dispPts, d...)
		runMaps := make([]map[string]any, len(run))
		for i, p := range run {
			runMaps[i] = p.toMap()
		}
		rawSegs = append(rawSegs, trkSpeedSegments(runMaps)...)
		dispSegs = append(dispSegs, trkSpeedSegments(d)...)
		tSegs = append(tSegs, ts...)
		sumMap["walk_m"] += tot["walk_m"]
		sumMap["bike_m"] += tot["bike_m"]
		sumMap["car_m"] += tot["car_m"]
		rawDist += trkTotalDistPts(run)
		totalEff += eff
	}

	return map[string]any{
		"level":              "exact",
		"points":             ptMaps,
		"stays":              stays,
		"segments":           rawSegs,
		"distance_m":         trkRound1(rawDist),
		"display_points":     dispPts,
		"display_segments":   dispSegs,
		"display_distance_m": trkRound1(totalEff),
		"snapped":            false,
		"transport_segments": tSegs,
		"transport_summary": map[string]any{
			"walk_m": trkRound1(sumMap["walk_m"]),
			"bike_m": trkRound1(sumMap["bike_m"]),
			"car_m":  trkRound1(sumMap["car_m"]),
		},
		"track_runs": trackRuns,
		"latest":     s.trkLatestFor(ctx, userID, false),
	}
}

// GetPeerTrack implements GET /api/peer/track.
func (s *Service) GetPeerTrack(ctx context.Context, user store.UserRow, dateParam string, now time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	day := strings.TrimSpace(dateParam)
	if day == "" {
		day = now.In(loc).Format("2006-01-02")
	}
	if !trkDateRe.MatchString(day) {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}
	if _, err := time.Parse("2006-01-02", day); err != nil {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}

	nowSec := float64(now.UnixNano()) / 1e9
	mineSaved, err := s.rawPeerSettings(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	mineOn := extractPeerSwitches(mineSaved)["track"]
	minePolicy := extractPeerPolicy(mineSaved)
	mineHalt := peerHaltState(minePolicy, nowSec)

	pid, err := s.store.FindPeerPartnerID(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	peerSaved, err := s.rawPeerSettings(ctx, pid)
	if err != nil {
		return nil, err
	}
	theirsOn := extractPeerSwitches(peerSaved)["track"]
	peerPolicy := extractPeerPolicy(peerSaved)
	peerHalt := peerHaltState(peerPolicy, nowSec)

	var mineBody map[string]any
	if !mineOn || isTruthy(mineHalt["halted"]) {
		mineBody = trkEmptyTrack()
	} else {
		mineBody = s.trackForUser(ctx, user.ID, day, minePolicy, loc)
	}
	s.trkLabelStays(ctx, user.ID, mineBody)

	var peerBody map[string]any
	if !theirsOn || isTruthy(peerHalt["halted"]) || pid == "" {
		peerBody = trkEmptyTrack()
	} else {
		peerBody = s.trackForUser(ctx, pid, day, peerPolicy, loc)
	}

	mineBody["closed_off"] = !mineOn
	mineBody["halted"] = mineHalt
	peerBody["closed_off"] = !theirsOn
	peerBody["halted"] = peerHalt

	return map[string]any{
		"date": day,
		"mine": mineBody,
		"peer": peerBody,
	}, nil
}
