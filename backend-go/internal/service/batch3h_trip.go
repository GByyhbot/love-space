package service

import (
	"math"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	tripDateRe     = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)
	tripClockRe    = regexp.MustCompile(`^(?:|(?:[01]\d|2[0-3]):[0-5]\d)$`)
	tripCodeRe     = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
	tripDailyKeyRe = regexp.MustCompile(`^[1-9][0-9]{0,2}$`)
	tripDeadlineRe = regexp.MustCompile(`^(?:|\d{4}-\d{2}-\d{2} [0-2]\d:[0-5]\d)$`)

	tripModes = map[string]bool{
		"默认": true, "步行": true, "骑行": true, "自驾": true, "打车": true, "公交": true,
		"地铁": true, "高铁": true, "火车": true, "飞机": true, "轮船": true, "其他": true,
	}
	tripVisitKinds = map[string]bool{
		"地点": true, "出发": true, "景点": true, "餐饮": true, "住宿": true,
		"车站": true, "机场": true, "返程": true, "其他": true,
	}
	tripVisitSources  = map[string]bool{"手动": true, "订单": true, "AI": true}
	tripVisitBookings = map[string]bool{"无": true, "待订": true, "已订": true, "已取消": true}
	tripCategories    = map[string]bool{"交通": true, "住宿": true, "餐饮": true, "门票": true, "购物": true, "其他": true}
	tripEntryTypes    = map[string]bool{"stop": true, "pack": true, "cost": true}
	tripPaces         = map[string]bool{"轻松": true, "适中": true, "紧凑": true}

	tripAllowedFields = map[string]bool{
		"title": true, "date": true, "days": true, "budget": true,
		"revision": true, "journey": true, "entries": true, "media": true,
	}
	tripEntryAllowedFields = map[string]bool{
		"uid": true, "type": true, "name": true, "day": true, "time": true,
		"note": true, "done": true, "photo": true, "lat": true, "lng": true, "cents": true,
		"visit": true, "leg": true, "rank": true, "arrived": true, "left": true,
		"diary": true, "target": true, "transit": true, "category": true,
		"payer": true, "refund": true, "settled": true, "task": true, "receipt": true,
	}
	tripDetailOnlyFields = map[string]bool{
		"visit": true, "leg": true, "rank": true, "arrived": true, "left": true,
		"diary": true, "target": true, "transit": true, "category": true,
		"payer": true, "refund": true, "settled": true, "task": true, "receipt": true,
	}
	tripJourneyFields = map[string]bool{"mode": true, "daily": true, "origin": true, "returning": true, "fuel": true, "price": true}
	tripLegFields     = map[string]bool{"mode": true, "minutes": true, "buffer": true, "estimate": true, "km": true}
	tripVisitFields   = map[string]bool{
		"kind": true, "stay": true, "estimate": true, "per_person": true, "locked": true,
		"source": true, "booking": true, "nights": true, "deadline": true, "code": true, "alternative": true,
	}
	tripAvailFields = map[string]bool{
		"start": true, "end": true, "likes": true, "places": true, "avoid": true, "pace": true, "share_ai": true,
	}
)

const tripMaxMoney = int64(10_000_000_000)

func strictIntInRange(v any, lo, hi int64) (int64, bool) {
	if _, isBool := v.(bool); isBool {
		return 0, false
	}
	f, ok := v.(float64)
	if !ok || math.IsNaN(f) || math.IsInf(f, 0) || math.Trunc(f) != f {
		return 0, false
	}
	iv := int64(f)
	if iv < lo || iv > hi {
		return 0, false
	}
	return iv, true
}

func strictTrimStr(v any, minLen, maxLen int) (string, bool) {
	s, ok := v.(string)
	if !ok {
		return "", false
	}
	t := strings.TrimSpace(s)
	n := len([]rune(t))
	if n < minLen || n > maxLen {
		return "", false
	}
	return t, true
}

func hasOnlyKeys(m map[string]any, allowed map[string]bool) bool {
	for k := range m {
		if !allowed[k] {
			return false
		}
	}
	return true
}

func parseTripJourney(raw any) (map[string]any, bool) {
	m, ok := raw.(map[string]any)
	if !ok || !hasOnlyKeys(m, tripJourneyFields) {
		return nil, false
	}
	out := map[string]any{
		"mode":      "默认",
		"daily":     map[string]any{},
		"origin":    "",
		"returning": "",
		"fuel":      int64(0),
		"price":     int64(0),
	}
	if v, has := m["mode"]; has {
		s, ok := strictTrimStr(v, 1, 10)
		if !ok || !tripModes[s] {
			return nil, false
		}
		out["mode"] = s
	}
	if v, has := m["daily"]; has {
		dm, ok := v.(map[string]any)
		if !ok || len(dm) > 366 {
			return nil, false
		}
		cleanDaily := make(map[string]any, len(dm))
		for k, dv := range dm {
			tk := strings.TrimSpace(k)
			if !tripDailyKeyRe.MatchString(tk) {
				return nil, false
			}
			ms, ok := strictTrimStr(dv, 1, 10)
			if !ok || !tripModes[ms] {
				return nil, false
			}
			cleanDaily[tk] = ms
		}
		out["daily"] = cleanDaily
	}
	if v, has := m["origin"]; has {
		s, ok := strictTrimStr(v, 0, 80)
		if !ok {
			return nil, false
		}
		out["origin"] = s
	}
	if v, has := m["returning"]; has {
		s, ok := strictTrimStr(v, 0, 80)
		if !ok {
			return nil, false
		}
		out["returning"] = s
	}
	if v, has := m["fuel"]; has {
		iv, ok := strictIntInRange(v, 0, 10000)
		if !ok {
			return nil, false
		}
		out["fuel"] = iv
	}
	if v, has := m["price"]; has {
		iv, ok := strictIntInRange(v, 0, tripMaxMoney)
		if !ok {
			return nil, false
		}
		out["price"] = iv
	}
	return out, true
}

func parseTripLeg(raw any) (map[string]any, bool) {
	m, ok := raw.(map[string]any)
	if !ok || !hasOnlyKeys(m, tripLegFields) {
		return nil, false
	}
	out := map[string]any{
		"mode":     "默认",
		"minutes":  int64(0),
		"buffer":   int64(0),
		"estimate": nil,
		"km":       int64(0),
	}
	if v, has := m["mode"]; has {
		s, ok := strictTrimStr(v, 1, 10)
		if !ok || !tripModes[s] {
			return nil, false
		}
		out["mode"] = s
	}
	if v, has := m["minutes"]; has {
		iv, ok := strictIntInRange(v, 0, 10080)
		if !ok {
			return nil, false
		}
		out["minutes"] = iv
	}
	if v, has := m["buffer"]; has {
		iv, ok := strictIntInRange(v, 0, 1440)
		if !ok {
			return nil, false
		}
		out["buffer"] = iv
	}
	if v, has := m["estimate"]; has && v != nil {
		iv, ok := strictIntInRange(v, 0, tripMaxMoney)
		if !ok {
			return nil, false
		}
		out["estimate"] = iv
	}
	if v, has := m["km"]; has {
		iv, ok := strictIntInRange(v, 0, 50000)
		if !ok {
			return nil, false
		}
		out["km"] = iv
	}
	return out, true
}

func parseTripVisit(raw any) (map[string]any, bool) {
	m, ok := raw.(map[string]any)
	if !ok || !hasOnlyKeys(m, tripVisitFields) {
		return nil, false
	}
	out := map[string]any{
		"kind":        "地点",
		"stay":        int64(0),
		"estimate":    nil,
		"per_person":  false,
		"locked":      false,
		"source":      "手动",
		"booking":     "无",
		"nights":      int64(0),
		"deadline":    "",
		"code":        "",
		"alternative": "",
	}
	if v, has := m["kind"]; has {
		s, ok := strictTrimStr(v, 1, 10)
		if !ok || !tripVisitKinds[s] {
			return nil, false
		}
		out["kind"] = s
	}
	if v, has := m["stay"]; has {
		iv, ok := strictIntInRange(v, 0, 1440)
		if !ok {
			return nil, false
		}
		out["stay"] = iv
	}
	if v, has := m["estimate"]; has && v != nil {
		iv, ok := strictIntInRange(v, 0, tripMaxMoney)
		if !ok {
			return nil, false
		}
		out["estimate"] = iv
	}
	if v, has := m["per_person"]; has {
		b, ok := v.(bool)
		if !ok {
			return nil, false
		}
		out["per_person"] = b
	}
	if v, has := m["locked"]; has {
		b, ok := v.(bool)
		if !ok {
			return nil, false
		}
		out["locked"] = b
	}
	if v, has := m["source"]; has {
		s, ok := strictTrimStr(v, 1, 10)
		if !ok || !tripVisitSources[s] {
			return nil, false
		}
		out["source"] = s
	}
	if v, has := m["booking"]; has {
		s, ok := strictTrimStr(v, 1, 10)
		if !ok || !tripVisitBookings[s] {
			return nil, false
		}
		out["booking"] = s
	}
	if v, has := m["nights"]; has {
		iv, ok := strictIntInRange(v, 0, 366)
		if !ok {
			return nil, false
		}
		out["nights"] = iv
	}
	if v, has := m["deadline"]; has {
		s, ok := strictTrimStr(v, 0, 20)
		if !ok || !tripDeadlineRe.MatchString(s) {
			return nil, false
		}
		out["deadline"] = s
	}
	if v, has := m["code"]; has {
		s, ok := strictTrimStr(v, 0, 40)
		if !ok {
			return nil, false
		}
		out["code"] = s
	}
	if v, has := m["alternative"]; has {
		s, ok := strictTrimStr(v, 0, 120)
		if !ok {
			return nil, false
		}
		out["alternative"] = s
	}
	return out, true
}

func parseTripAvailability(raw any) (map[string]any, error) {
	m, ok := raw.(map[string]any)
	if !ok || !hasOnlyKeys(m, tripAvailFields) {
		return nil, errValidation("请检查可出行日期、节奏和偏好长度")
	}
	start, ok1 := strictTrimStr(m["start"], 10, 10)
	end, ok2 := strictTrimStr(m["end"], 10, 10)
	if !ok1 || !ok2 || !tripDateRe.MatchString(start) || !tripDateRe.MatchString(end) {
		return nil, errValidation("请检查可出行日期、节奏和偏好长度")
	}
	sd, err1 := time.Parse("2006-01-02", start)
	ed, err2 := time.Parse("2006-01-02", end)
	if err1 != nil || err2 != nil || sd.Year() < 2000 || ed.Year() > 2100 || end < start {
		return nil, errValidation("请检查可出行日期、节奏和偏好长度")
	}
	out := map[string]any{
		"start":    start,
		"end":      end,
		"likes":    "",
		"places":   "",
		"avoid":    "",
		"pace":     "适中",
		"share_ai": false,
	}
	for _, k := range []string{"likes", "places", "avoid"} {
		if v, has := m[k]; has {
			s, ok := strictTrimStr(v, 0, 160)
			if !ok {
				return nil, errValidation("请检查可出行日期、节奏和偏好长度")
			}
			out[k] = s
		}
	}
	if v, has := m["pace"]; has {
		s, ok := strictTrimStr(v, 1, 10)
		if !ok || !tripPaces[s] {
			return nil, errValidation("请检查可出行日期、节奏和偏好长度")
		}
		out["pace"] = s
	}
	if v, has := m["share_ai"]; has {
		b, ok := v.(bool)
		if !ok {
			return nil, errValidation("请检查可出行日期、节奏和偏好长度")
		}
		out["share_ai"] = b
	}
	return out, nil
}

func tripPlanningUpdate(data, previous map[string]any, userID string) (map[string]any, error) {
	if previous == nil || userID == "" {
		return nil, errValidation("请先创建旅记")
	}
	plans := map[string]any{}
	if pm, ok := previous["plans"].(map[string]any); ok {
		for k, v := range pm {
			plans[k] = v
		}
	}
	confirmed := stringSliceFromAny(previous["confirmed"])
	prevRevF, _ := strictFiniteFloat(previous["revision"])
	prevRev := int64(prevRevF)

	_, hasMyPlan := data["my_plan"]
	_, hasBasePlan := data["base_plan"]
	_, hasConfirm := data["confirm"]
	_, hasRev := data["revision"]

	switch {
	case len(data) == 2 && hasMyPlan && hasBasePlan:
		if !jsonDeepEqual(data["base_plan"], plans[userID]) {
			return nil, errConflict("你的出行偏好已在另一设备修改，请刷新后再试")
		}
		plan, err := parseTripAvailability(data["my_plan"])
		if err != nil {
			return nil, err
		}
		if !jsonDeepEqual(plans[userID], plan) {
			plans[userID] = plan
			confirmed = []string{}
		}
	case len(data) == 2 && hasConfirm && hasRev:
		confirm, isBool := data["confirm"].(bool)
		if !isBool {
			return nil, errValidation("请单独保存偏好或确认行程")
		}
		rev, ok := strictIntInRange(data["revision"], 0, math.MaxInt64)
		if !ok || rev != prevRev {
			return nil, errConflict("行程有更新，请刷新核对后再确认")
		}
		if confirm {
			hasStop := false
			if entries, ok := previous["entries"].([]any); ok {
				for _, e := range entries {
					if em, ok := e.(map[string]any); ok && em["type"] == "stop" {
						hasStop = true
						break
					}
				}
			}
			if !hasStop {
				return nil, errValidation("请先添加行程地点再确认")
			}
			prevDate := stringOrEmpty(previous["date"])
			prevDaysF, _ := strictFiniteFloat(previous["days"])
			sd, _ := time.Parse("2006-01-02", prevDate)
			endStr := sd.AddDate(0, 0, int(prevDaysF)-1).Format("2006-01-02")
			for _, pv := range plans {
				if pm, ok := pv.(map[string]any); ok {
					if stringOrEmpty(pm["start"]) > prevDate || stringOrEmpty(pm["end"]) < endStr {
						return nil, errValidation("行程超出已填写的可出行时间，请先协商日期")
					}
				}
			}
			found := false
			for _, u := range confirmed {
				if u == userID {
					found = true
					break
				}
			}
			if !found {
				confirmed = append(confirmed, userID)
			}
		} else {
			filtered := make([]string, 0, len(confirmed))
			for _, u := range confirmed {
				if u != userID {
					filtered = append(filtered, u)
				}
			}
			confirmed = filtered
		}
	default:
		return nil, errValidation("请单独保存偏好或确认行程")
	}

	out := make(map[string]any, len(previous)+3)
	for k, v := range previous {
		out[k] = v
	}
	out["plans"] = plans
	out["confirmed"] = confirmed
	out["revision"] = prevRev + 1
	return out, nil
}

func jsonDeepEqual(a, b any) bool {
	if a == nil && b == nil {
		return true
	}
	ja, err1 := marshalCompactNoEscape(a)
	jb, err2 := marshalCompactNoEscape(b)
	if err1 != nil || err2 != nil {
		return reflect.DeepEqual(a, b)
	}
	return reflect.DeepEqual(jsonToAny(ja), jsonToAny(jb))
}

func tripItinerarySig(body map[string]any) any {
	stops := make([]map[string]any, 0)
	var entries []any
	switch ev := body["entries"].(type) {
	case []any:
		entries = ev
	case []map[string]any:
		entries = make([]any, len(ev))
		for i, m := range ev {
			entries[i] = m
		}
	}
	for _, raw := range entries {
		em, ok := raw.(map[string]any)
		if !ok || em["type"] != "stop" {
			continue
		}
		stop := make(map[string]any, 9)
		for _, k := range []string{"day", "time", "name", "note", "lat", "lng", "visit", "leg", "rank"} {
			stop[k] = em[k]
		}
		stops = append(stops, stop)
	}
	budget, _ := strictFiniteFloat(body["budget"])
	return []any{body["title"], body["date"], body["days"], int64(budget), body["journey"], stops}
}

func cleanTrip(data, previous map[string]any, userID string) (map[string]any, error) {
	if _, hasMyPlan := data["my_plan"]; hasMyPlan {
		return tripPlanningUpdate(data, previous, userID)
	}
	if _, hasConfirm := data["confirm"]; hasConfirm {
		return tripPlanningUpdate(data, previous, userID)
	}

	copyData := make(map[string]any, len(data))
	for k, v := range data {
		copyData[k] = v
	}
	var savedPlans any = map[string]any{}
	var savedConfirmed any = []any{}
	if previous != nil {
		if p, has := previous["plans"]; has && p != nil {
			savedPlans = p
		}
		if c, has := previous["confirmed"]; has && c != nil {
			savedConfirmed = c
		}
	}
	if supplied, has := copyData["plans"]; has {
		delete(copyData, "plans")
		if !jsonDeepEqual(supplied, savedPlans) {
			return nil, errConflict("双方的规划已更新，请刷新后再编辑")
		}
	}
	if supplied, has := copyData["confirmed"]; has {
		delete(copyData, "confirmed")
		if !jsonDeepEqual(supplied, savedConfirmed) {
			return nil, errConflict("双方的规划已更新，请刷新后再编辑")
		}
	}

	badTrip := errValidation("请检查旅记名称、日期、天数、时间和金额")
	if !hasOnlyKeys(copyData, tripAllowedFields) {
		return nil, badTrip
	}
	title, ok := strictTrimStr(copyData["title"], 1, 60)
	if !ok {
		return nil, badTrip
	}
	dateStr, ok := strictTrimStr(copyData["date"], 10, 10)
	if !ok || !tripDateRe.MatchString(dateStr) {
		return nil, badTrip
	}
	days, ok := strictIntInRange(copyData["days"], 1, 366)
	if !ok {
		return nil, badTrip
	}
	startDate, err := time.Parse("2006-01-02", dateStr)
	if err != nil || startDate.Year() < 2000 || startDate.AddDate(0, 0, int(days)-1).Year() > 2100 {
		return nil, badTrip
	}
	budget := int64(0)
	if v, has := copyData["budget"]; has {
		b, ok := strictIntInRange(v, 0, tripMaxMoney)
		if !ok {
			return nil, badTrip
		}
		budget = b
	}
	revision := int64(0)
	if v, has := copyData["revision"]; has {
		rev, ok := strictIntInRange(v, 0, math.MaxInt64)
		if !ok {
			return nil, badTrip
		}
		revision = rev
	}
	prevRev := int64(0)
	if previous != nil {
		if pf, ok := strictFiniteFloat(previous["revision"]); ok {
			prevRev = int64(pf)
		}
	}
	if revision != prevRev {
		return nil, errConflict("另一端已修改旅记，请刷新后再编辑")
	}

	var journey map[string]any
	if v, has := copyData["journey"]; has && v != nil {
		j, ok := parseTripJourney(v)
		if !ok {
			return nil, badTrip
		}
		journey = j
	}
	if journey != nil {
		if daily, ok := journey["daily"].(map[string]any); ok {
			for dk := range daily {
				dn, _ := strconv.Atoi(dk)
				if int64(dn) > days {
					return nil, errValidation("每日交通超出旅程范围")
				}
			}
		}
	}

	var rawEntries []any
	if v, has := copyData["entries"]; has {
		arr, ok := v.([]any)
		if !ok || len(arr) > 2500 {
			return nil, badTrip
		}
		rawEntries = arr
	}
	if v, has := copyData["media"]; has {
		arr, ok := v.([]any)
		if !ok || len(arr) > 30 {
			return nil, badTrip
		}
		for _, item := range arr {
			if _, isStr := item.(string); !isStr {
				return nil, badTrip
			}
		}
	}

	uidSeen := make(map[string]struct{}, len(rawEntries))
	stopUIDs := make(map[string]struct{})
	type parsedEntry struct {
		encoded map[string]any
		typ     string
		uid     string
		day     int64
		cents   int64
		photo   string
		receipt string
		visit   map[string]any
		leg     map[string]any
		arrived string
		left    string
		diary   string
		hasRank bool
		target  string
		transit bool
		payer   string
		refund  int64
		settled bool
		task    bool
		cat     string
	}
	parsed := make([]parsedEntry, 0, len(rawEntries))

	for _, raw := range rawEntries {
		em, ok := raw.(map[string]any)
		if !ok || !hasOnlyKeys(em, tripEntryAllowedFields) {
			return nil, badTrip
		}
		typ, ok := strictTrimStr(em["type"], 1, 10)
		if !ok || !tripEntryTypes[typ] {
			return nil, badTrip
		}
		name, ok := strictTrimStr(em["name"], 1, 80)
		if !ok {
			return nil, badTrip
		}
		day := int64(1)
		if v, has := em["day"]; has {
			d, ok := strictIntInRange(v, 1, 366)
			if !ok {
				return nil, badTrip
			}
			day = d
		}
		tm := ""
		if v, has := em["time"]; has {
			s, ok := strictTrimStr(v, 0, 10)
			if !ok || !tripClockRe.MatchString(s) {
				return nil, badTrip
			}
			tm = s
		}
		note := ""
		if v, has := em["note"]; has {
			s, ok := strictTrimStr(v, 0, 1000)
			if !ok {
				return nil, badTrip
			}
			note = s
		}
		done := false
		if v, has := em["done"]; has {
			b, ok := v.(bool)
			if !ok {
				return nil, badTrip
			}
			done = b
		}
		photo := ""
		if v, has := em["photo"]; has {
			s, ok := strictTrimStr(v, 0, 100)
			if !ok {
				return nil, badTrip
			}
			photo = s
		}
		var latVal, lngVal any
		hasLat, hasLng := false, false
		if v, has := em["lat"]; has && v != nil {
			f, ok := strictFiniteFloat(v)
			if !ok || f < -90 || f > 90 {
				return nil, badTrip
			}
			latVal = f
			hasLat = true
		}
		if v, has := em["lng"]; has && v != nil {
			f, ok := strictFiniteFloat(v)
			if !ok || f < -180 || f > 180 {
				return nil, badTrip
			}
			lngVal = f
			hasLng = true
		}
		cents := int64(0)
		if v, has := em["cents"]; has {
			c, ok := strictIntInRange(v, 0, tripMaxMoney)
			if !ok {
				return nil, badTrip
			}
			cents = c
		}

		eUID := store.NewUUIDHex()
		if v, has := em["uid"]; has {
			s, ok := strictTrimStr(v, 1, 64)
			if !ok || !tripCodeRe.MatchString(s) {
				return nil, badTrip
			}
			eUID = s
		}

		if hasLat != hasLng || (hasLat && typ != "stop") {
			return nil, errValidation("行程地点需要完整坐标")
		}
		if day > days {
			return nil, errValidation("缩短行程前请先移动或删除超出日期的安排和花费")
		}
		if (typ == "cost") != (cents > 0) {
			return nil, errValidation("花费必须大于零，仅花费可填写金额")
		}
		if typ != "stop" && (photo != "" || tm != "") {
			return nil, errValidation("照片和时间只能添加到行程地点")
		}

		pe := parsedEntry{
			typ:     typ,
			uid:     eUID,
			day:     day,
			cents:   cents,
			photo:   photo,
			settled: true,
			cat:     "其他",
		}
		enc := map[string]any{
			"uid":   eUID,
			"type":  typ,
			"name":  name,
			"day":   day,
			"time":  tm,
			"note":  note,
			"done":  done,
			"photo": photo,
			"lat":   latVal,
			"lng":   lngVal,
			"cents": cents,
		}

		// Optional Details fields (only emitted in encoded output if supplied by caller, matching encode_entry).
		for k := range tripDetailOnlyFields {
			v, has := em[k]
			if !has {
				continue
			}
			switch k {
			case "visit":
				if v == nil {
					enc["visit"] = nil
				} else {
					vm, ok := parseTripVisit(v)
					if !ok {
						return nil, badTrip
					}
					pe.visit = vm
					enc["visit"] = vm
				}
			case "leg":
				if v == nil {
					enc["leg"] = nil
				} else {
					lm, ok := parseTripLeg(v)
					if !ok {
						return nil, badTrip
					}
					pe.leg = lm
					enc["leg"] = lm
				}
			case "rank":
				if v == nil {
					enc["rank"] = nil
				} else {
					rk, ok := strictIntInRange(v, 0, 2500)
					if !ok {
						return nil, badTrip
					}
					pe.hasRank = true
					enc["rank"] = rk
				}
			case "arrived":
				s, ok := strictTrimStr(v, 0, 10)
				if !ok || !tripClockRe.MatchString(s) {
					return nil, badTrip
				}
				pe.arrived = s
				enc["arrived"] = s
			case "left":
				s, ok := strictTrimStr(v, 0, 10)
				if !ok || !tripClockRe.MatchString(s) {
					return nil, badTrip
				}
				pe.left = s
				enc["left"] = s
			case "diary":
				s, ok := strictTrimStr(v, 0, 1000)
				if !ok {
					return nil, badTrip
				}
				pe.diary = s
				enc["diary"] = s
			case "target":
				if v == nil {
					enc["target"] = nil
				} else {
					s, ok := strictTrimStr(v, 1, 64)
					if !ok || !tripCodeRe.MatchString(s) {
						return nil, badTrip
					}
					pe.target = s
					enc["target"] = s
				}
			case "transit":
				b, ok := v.(bool)
				if !ok {
					return nil, badTrip
				}
				pe.transit = b
				enc["transit"] = b
			case "category":
				s, ok := strictTrimStr(v, 1, 10)
				if !ok || !tripCategories[s] {
					return nil, badTrip
				}
				pe.cat = s
				enc["category"] = s
			case "payer":
				s, ok := strictTrimStr(v, 0, 60)
				if !ok {
					return nil, badTrip
				}
				pe.payer = s
				enc["payer"] = s
			case "refund":
				rf, ok := strictIntInRange(v, 0, tripMaxMoney)
				if !ok {
					return nil, badTrip
				}
				pe.refund = rf
				enc["refund"] = rf
			case "settled":
				b, ok := v.(bool)
				if !ok {
					return nil, badTrip
				}
				pe.settled = b
				enc["settled"] = b
			case "task":
				b, ok := v.(bool)
				if !ok {
					return nil, badTrip
				}
				pe.task = b
				enc["task"] = b
			case "receipt":
				s, ok := strictTrimStr(v, 0, 100)
				if !ok {
					return nil, badTrip
				}
				pe.receipt = s
				enc["receipt"] = s
			}
		}

		pe.encoded = enc
		if _, dup := uidSeen[eUID]; dup {
			return nil, errValidation("旅记项目编号重复，请刷新重试")
		}
		uidSeen[eUID] = struct{}{}
		if typ == "stop" {
			stopUIDs[eUID] = struct{}{}
		}
		parsed = append(parsed, pe)
	}

	mediaSeen := make(map[string]struct{})
	media := make([]string, 0)
	encodedEntries := make([]map[string]any, 0, len(parsed))
	for _, pe := range parsed {
		if pe.typ != "stop" && (pe.visit != nil || pe.leg != nil || pe.arrived != "" || pe.left != "" || pe.diary != "" || pe.hasRank) {
			return nil, errValidation("只有地点可填写行程详情")
		}
		if pe.typ != "pack" && pe.task {
			return nil, errValidation("请将待办放入准备清单")
		}
		if pe.typ != "cost" && (pe.target != "" || pe.transit || pe.payer != "" || pe.refund > 0 || !pe.settled || pe.receipt != "" || pe.cat != "其他") {
			return nil, errValidation("只有花费可填写支付详情")
		}
		if pe.refund > pe.cents || (pe.transit && pe.target == "") {
			return nil, errValidation("请核对退款金额和关联地点")
		}
		if pe.target != "" {
			if _, exists := stopUIDs[pe.target]; !exists {
				return nil, errValidation("请核对退款金额和关联地点")
			}
		}
		if pe.visit != nil {
			nights, _ := pe.visit["nights"].(int64)
			if nights > 0 && (pe.visit["kind"] != "住宿" || nights+pe.day > days) {
				return nil, errValidation("请检查住宿类型和退房日期")
			}
			if dl := stringOrEmpty(pe.visit["deadline"]); dl != "" {
				if _, err := time.Parse("2006-01-02 15:04", dl); err != nil {
					return nil, errValidation("请检查取消截止时间")
				}
			}
		}
		for _, mid := range []string{pe.photo, pe.receipt} {
			if mid == "" {
				continue
			}
			if _, seen := mediaSeen[mid]; !seen {
				mediaSeen[mid] = struct{}{}
				media = append(media, mid)
			}
		}
		encodedEntries = append(encodedEntries, pe.encoded)
	}
	if len(media) > 30 {
		return nil, errValidation("每趟旅记最多 30 张照片")
	}

	result := map[string]any{
		"title":    title,
		"date":     dateStr,
		"days":     days,
		"budget":   budget,
		"revision": revision + 1,
		"media":    media,
		"entries":  encodedEntries,
	}
	if journey != nil {
		result["journey"] = journey
	}
	if previous != nil {
		result["plans"] = savedPlans
		if jsonDeepEqual(tripItinerarySig(result), tripItinerarySig(previous)) {
			result["confirmed"] = savedConfirmed
		} else {
			result["confirmed"] = []any{}
		}
	}
	return result, nil
}
