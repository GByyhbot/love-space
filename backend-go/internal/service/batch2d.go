package service

import (
	"context"
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var strictDayRe = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)

func locationRowToMap(r *store.PeerLocationLatestRow) map[string]any {
	if r == nil {
		return nil
	}
	var acc, speed, stateUpdated any
	if r.Acc.Valid {
		acc = model.JSONFloat(r.Acc.Float64)
	}
	if r.Speed.Valid {
		speed = model.JSONFloat(r.Speed.Float64)
	}
	if r.StateUpdated.Valid {
		stateUpdated = model.JSONFloat(store.TSToSec(r.StateUpdated.Float64))
	}
	var battery, charging any
	if r.Battery.Valid {
		battery = r.Battery.Int64
	}
	if r.Charging.Valid {
		charging = r.Charging.Int64
	}
	var net, wifi any
	if r.Net.Valid {
		net = r.Net.String
	}
	if r.Wifi.Valid {
		wifi = r.Wifi.String
	}
	return map[string]any{
		"user":          r.User,
		"lat":           model.JSONFloat(r.Lat),
		"lng":           model.JSONFloat(r.Lng),
		"acc":           acc,
		"speed":         speed,
		"battery":       battery,
		"charging":      charging,
		"net":           net,
		"wifi":          wifi,
		"place_name":    r.PlaceName,
		"updated":       model.JSONFloat(store.TSToSec(r.Updated)),
		"state_updated": stateUpdated,
	}
}

func trimPeerSnapshot(row map[string]any, policy map[string]any) map[string]any {
	if row == nil {
		return nil
	}
	out := make(map[string]any, len(row))
	for k, v := range row {
		out[k] = v
	}
	netLevel, _ := policy["network_level"].(string)
	if netLevel == "" {
		netLevel = "ssid"
	}
	if netLevel == "off" {
		out["net"] = nil
		out["wifi"] = nil
	} else if netLevel == "type_only" {
		out["wifi"] = nil
	}
	if bat, ok := policy["battery"].(bool); ok && !bat {
		out["battery"] = nil
		out["charging"] = nil
	}
	if policy["location_level"] == "off" {
		out["lat"] = nil
		out["lng"] = nil
		out["acc"] = nil
		out["speed"] = nil
		out["place_name"] = ""
	}
	return out
}

func validMapPoint(lat, lng float64) bool {
	return lat >= -85 && lat <= 85 && lng >= -180 && lng <= 180 && !(lat == 0 && lng == 0)
}

// GetPeerPlaces implements GET /api/peer/places (peer_places.snapshot).
func (s *Service) GetPeerPlaces(ctx context.Context, user store.UserRow) (map[string]any, error) {
	places := make(map[string]any)
	if raw, ok, err := s.store.GetAppStateRaw(ctx, "peer_map_places:"+user.ID); err != nil {
		return nil, err
	} else if ok && strings.TrimSpace(raw) != "" {
		var m map[string]any
		if json.Unmarshal([]byte(raw), &m) == nil && m != nil {
			places = m
		}
	}

	arrival := false
	if rawHome, ok, err := s.store.GetAppStateRaw(ctx, "peer_home:"+user.ID); err != nil {
		return nil, err
	} else if ok && strings.TrimSpace(rawHome) != "" {
		var homeMap map[string]any
		if json.Unmarshal([]byte(rawHome), &homeMap) == nil && homeMap != nil {
			arrival = true
			places["home"] = map[string]any{
				"lat": homeMap["lat"],
				"lng": homeMap["lng"],
			}
		}
	}

	var center any
	locRow, err := s.store.GetPeerLocationLatest(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	if locRow != nil && validMapPoint(locRow.Lat, locRow.Lng) {
		center = map[string]any{
			"lat": model.JSONFloat(locRow.Lat),
			"lng": model.JSONFloat(locRow.Lng),
		}
	}

	return map[string]any{
		"home":    places["home"],
		"work":    places["work"],
		"arrival": arrival,
		"center":  center,
	}, nil
}

// GetPeerStatus implements GET /api/peer/status.
func (s *Service) GetPeerStatus(ctx context.Context, user store.UserRow, nowTime time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	nowSec := float64(nowTime.UnixNano()) / 1e9

	mineSaved, err := s.rawPeerSettings(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	mine := extractPeerSwitches(mineSaved)
	myPolicy := extractPeerPolicy(mineSaved)

	pid, err := s.store.FindPeerPartnerID(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	peerSaved, err := s.rawPeerSettings(ctx, pid)
	if err != nil {
		return nil, err
	}
	theirs := extractPeerSwitches(peerSaved)
	peerPolicy := extractPeerPolicy(peerSaved)

	userIDs := []string{user.ID}
	if pid != "" {
		userIDs = append(userIDs, pid)
	}
	locMap, err := s.store.ListPeerLocationLatest(ctx, userIDs)
	if err != nil {
		return nil, err
	}
	peerRev, err := s.store.GetPeerRevision(ctx)
	if err != nil {
		return nil, err
	}

	var peerCurrent, mineCurrent map[string]any
	if pid != "" {
		peerCurrent, err = s.peerCurrentApp(ctx, pid, peerPolicy, loc, nowTime)
		if err != nil {
			return nil, err
		}
	}
	mineCurrent, err = s.peerCurrentApp(ctx, user.ID, myPolicy, loc, nowTime)
	if err != nil {
		return nil, err
	}

	var mineLoc, peerLoc map[string]any
	if r, ok := locMap[user.ID]; ok {
		mineLoc = locationRowToMap(&r)
	}
	if pid != "" {
		if r, ok := locMap[pid]; ok {
			peerLoc = locationRowToMap(&r)
		}
	}

	halt := peerHaltState(peerPolicy, nowSec)
	mineHalt := peerHaltState(myPolicy, nowSec)
	if isTruthy(mineHalt["halted"]) {
		mineCurrent = nil
	}
	if isTruthy(halt["halted"]) {
		peerLoc = nil
		peerCurrent = nil
	} else if peerLoc != nil {
		peerLoc = trimPeerSnapshot(peerLoc, peerPolicy)
	}

	return map[string]any{
		"revision": peerRev,
		"mine": map[string]any{
			"settings":    mine,
			"policy":      myPolicy,
			"location":    mineLoc,
			"enabled":     mine["location"],
			"current_app": mineCurrent,
			"halted":      mineHalt,
		},
		"peer": map[string]any{
			"settings":    theirs,
			"policy":      peerPolicy,
			"location":    peerLoc,
			"enabled":     theirs["location"],
			"closed_off":  !theirs["location"],
			"halted":      halt,
			"current_app": peerCurrent,
		},
	}, nil
}

// GetPeerStateDaily implements GET /api/peer/state-daily.
func (s *Service) GetPeerStateDaily(ctx context.Context, user store.UserRow, dateParam string, nowTime time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	day := dateParam
	if day == "" {
		day = nowTime.In(loc).Format("2006-01-02")
	}
	dayParsed, perr := time.Parse("2006-01-02", day)
	if perr != nil || dayParsed.Format("2006-01-02") != day {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}
	nowSec := float64(nowTime.UnixNano()) / 1e9

	pid, err := s.store.FindPeerPartnerID(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	peerSaved, err := s.rawPeerSettings(ctx, pid)
	if err != nil {
		return nil, err
	}
	theirsOn := extractPeerSwitches(peerSaved)["events"]
	peerPolicy := extractPeerPolicy(peerSaved)
	halt := peerHaltState(peerPolicy, nowSec)

	myLed, err := s.reconcileUsageDay(ctx, user.ID, day, loc, nowSec)
	if err != nil {
		return nil, err
	}
	peerLed, err := s.reconcileUsageDay(ctx, pid, day, loc, nowSec)
	if err != nil {
		return nil, err
	}
	usageOff := peerPolicy["usage_level"] == "off"
	peerHidden := (!theirsOn) || usageOff || isTruthy(halt["halted"])
	var peerScreen, peerUnlocks int64
	if !peerHidden {
		peerScreen = peerLed.screenSec
		peerUnlocks = peerLed.unlocks
	}
	return map[string]any{
		"date": day,
		"mine": map[string]any{
			"screen_sec": myLed.screenSec,
			"unlocks":    myLed.unlocks,
		},
		"peer": map[string]any{
			"closed_off": peerHidden,
			"halted":     halt,
			"screen_sec": peerScreen,
			"unlocks":    peerUnlocks,
		},
	}, nil
}

// GetPeerUsageDaily implements GET /api/peer/usage-daily.
func (s *Service) GetPeerUsageDaily(ctx context.Context, user store.UserRow, dateParam string, nowTime time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	day := dateParam
	if day == "" {
		day = nowTime.In(loc).Format("2006-01-02")
	}
	if !strictDayRe.MatchString(day) {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}
	if _, perr := time.Parse("2006-01-02", day); perr != nil {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}
	nowSec := float64(nowTime.UnixNano()) / 1e9

	pid, err := s.store.FindPeerPartnerID(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	mineSaved, err := s.rawPeerSettings(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	myPolicy := extractPeerPolicy(mineSaved)
	peerSaved, err := s.rawPeerSettings(ctx, pid)
	if err != nil {
		return nil, err
	}
	peerPolicy := extractPeerPolicy(peerSaved)

	mineBody, mineOff, err := s.peerUsageDailyFor(ctx, user.ID, day, myPolicy, loc, nowSec)
	if err != nil {
		return nil, err
	}
	peerBody, peerOff, err := s.peerUsageDailyFor(ctx, pid, day, peerPolicy, loc, nowSec)
	if err != nil {
		return nil, err
	}
	peerCurrent, err := s.peerCurrentApp(ctx, pid, peerPolicy, loc, nowTime)
	if err != nil {
		return nil, err
	}
	mineCurrent, err := s.peerCurrentApp(ctx, user.ID, myPolicy, loc, nowTime)
	if err != nil {
		return nil, err
	}

	mineHalt := peerHaltState(myPolicy, nowSec)
	peerHalt := peerHaltState(peerPolicy, nowSec)

	mineClosed := mineOff || isTruthy(mineHalt["halted"])
	peerClosed := peerOff || isTruthy(peerHalt["halted"])

	mineOut := map[string]any{
		"closed_off":  mineClosed,
		"halted":      mineHalt,
		"current_app": nil,
	}
	if !mineClosed {
		mineOut["current_app"] = mineCurrent
		for k, v := range mineBody {
			mineOut[k] = v
		}
	}

	peerOut := map[string]any{
		"closed_off":  peerClosed,
		"halted":      peerHalt,
		"current_app": nil,
	}
	if !peerClosed {
		peerOut["current_app"] = peerCurrent
		for k, v := range peerBody {
			peerOut[k] = v
		}
	}

	return map[string]any{
		"date": day,
		"mine": mineOut,
		"peer": peerOut,
	}, nil
}

// ListImports implements GET /api/imports.
func (s *Service) ListImports(ctx context.Context) ([]map[string]any, error) {
	rows, err := s.store.ListImports(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]map[string]any, 0, len(rows))
	for _, r := range rows {
		var startAt, endAt any
		if r.StartAt.Valid {
			startAt = model.JSONFloat(r.StartAt.Float64)
		}
		if r.EndAt.Valid {
			endAt = model.JSONFloat(r.EndAt.Float64)
		}
		out = append(out, map[string]any{
			"id":            r.ID,
			"platform":      r.Platform,
			"title":         r.Title,
			"author":        r.Author,
			"participants":  r.Participants,
			"me":            r.Me,
			"message_count": r.MessageCount,
			"start_at":      startAt,
			"end_at":        endAt,
			"created":       model.JSONFloat(r.Created),
			"last":          r.Last,
		})
	}
	return out, nil
}

// ListImportMessages implements GET /api/imports/{iid}/messages.
func (s *Service) ListImportMessages(ctx context.Context, iid string, cursor int64, direction string, limit int, q, day string) (map[string]any, error) {
	if limit < 1 {
		limit = 1
	} else if limit > 500 {
		limit = 500
	}
	exists, err := s.store.ImportExists(ctx, iid)
	if err != nil {
		return nil, err
	}
	if !exists {
		return nil, errNotFound("聊天记录不存在")
	}
	qr := []rune(q)
	if len(qr) > 100 {
		q = string(qr[:100])
	}
	validDay := ""
	if strictDayRe.MatchString(day) {
		validDay = day
	}
	rows, total, err := s.store.ListImportMessages(ctx, iid, cursor, direction, limit, q, validDay)
	if err != nil {
		return nil, err
	}
	// Preserve Python order: reverse() already happened in store, now check has_more and slice [:limit].
	hasMore := len(rows) > limit
	if hasMore {
		rows = rows[:limit]
	}
	msgs := make([]map[string]any, 0, len(rows))
	for _, r := range rows {
		var sentAt any
		if r.SentAt.Valid {
			sentAt = model.JSONFloat(r.SentAt.Float64)
		}
		msgs = append(msgs, map[string]any{
			"id":        r.ID,
			"import_id": r.ImportID,
			"sender":    r.Sender,
			"content":   r.Content,
			"kind":      r.Kind,
			"sent_at":   sentAt,
			"day":       r.Day,
			"mine":      r.Mine,
			"media_id":  r.MediaID,
		})
	}
	var earliest, latest any
	if len(rows) > 0 {
		earliest = rows[0].ID
		latest = rows[len(rows)-1].ID
	}
	return map[string]any{
		"messages": msgs,
		"total":    total,
		"has_more": hasMore,
		"earliest": earliest,
		"latest":   latest,
	}, nil
}

// GetWebPushStatus implements GET /api/webpush.
func (s *Service) GetWebPushStatus(ctx context.Context, user store.UserRow) (map[string]any, error) {
	count, err := s.store.CountWebPushSubscriptions(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	pub, err := s.keys.WebPushPublicKey()
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"public_key": pub,
		"devices":    count,
	}, nil
}

// ListChannels implements GET /api/channels.
func (s *Service) ListChannels(ctx context.Context, user store.UserRow) ([]map[string]any, error) {
	rows, err := s.store.ListChannels(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	out := make([]map[string]any, 0, len(rows))
	for _, r := range rows {
		var events any = []any{}
		if err := json.Unmarshal([]byte(r.Events), &events); err != nil {
			return nil, err
		}
		out = append(out, map[string]any{
			"id":          r.ID,
			"owner":       r.Owner,
			"kind":        r.Kind,
			"name":        r.Name,
			"events":      events,
			"enabled":     r.Enabled,
			"quiet_start": r.QuietStart,
			"quiet_end":   r.QuietEnd,
			"interval":    r.Interval,
		})
	}
	return out, nil
}

// ListDeliveries implements GET /api/deliveries.
func (s *Service) ListDeliveries(ctx context.Context, user store.UserRow) ([]map[string]any, error) {
	rows, err := s.store.ListDeliveries(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	out := make([]map[string]any, 0, len(rows))
	for _, r := range rows {
		var errVal, sentAt any
		if r.Error.Valid {
			errVal = r.Error.String
		}
		if r.SentAt.Valid {
			sentAt = model.JSONFloat(r.SentAt.Float64)
		}
		out = append(out, map[string]any{
			"id":       r.ID,
			"status":   r.Status,
			"attempts": r.Attempts,
			"error":    errVal,
			"sent_at":  sentAt,
			"title":    r.Title,
			"name":     r.Name,
		})
	}
	return out, nil
}
