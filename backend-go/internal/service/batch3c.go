package service

import (
	"context"
	"crypto/ecdh"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/url"
	"reflect"
	"sort"
	"strings"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	poseAIConfigMaxBytes = 16 * 1024
	peerLocBatchMax      = 50
	peerEventsBatchMax   = 100
	peerGridStep         = 0.005

	peerHomeMaxAge       = 180.0
	peerHomeEnterM       = 150.0
	peerHomeExitM        = 300.0
	peerHomeConfirmSec   = 30.0
	peerHomeHeartbeatGap = 20.0 * 60.0
)

var peerDefaultPushTypes = map[string]bool{
	"arrive_place": true,
	"leave_place":  true,
	"sos":          true,
	"location_off": true,
	"battery_low":  true,
}

func errPayloadTooLarge(msg string) error { return &DomainError{Status: 413, Detail: msg} }

func haversineMeters(lat1, lng1, lat2, lng2 float64) float64 {
	const r = 6371000.0
	rad := func(d float64) float64 { return d * math.Pi / 180.0 }
	dlat := rad(lat2 - lat1)
	dlng := rad(lng2 - lng1)
	a := math.Sin(dlat/2)*math.Sin(dlat/2) +
		math.Cos(rad(lat1))*math.Cos(rad(lat2))*math.Sin(dlng/2)*math.Sin(dlng/2)
	if a > 1.0 {
		a = 1.0
	}
	return 2 * r * math.Asin(math.Sqrt(a))
}

func gridRound(v float64) float64 {
	return math.RoundToEven(v/peerGridStep) * peerGridStep
}

func strictFiniteFloat(v any) (float64, bool) {
	if _, isBool := v.(bool); isBool {
		return 0, false
	}
	f, err := toFiniteFloat(v)
	return f, err == nil
}

// SavePoseAIConfig implements PUT /api/pose-ai/config.
func (s *Service) SavePoseAIConfig(ctx context.Context, cfgMap map[string]any, nowSec float64) (int64, bool, error) {
	payload, err := marshalCompactNoEscape(cfgMap)
	if err != nil {
		return 0, false, err
	}
	if len(payload) > poseAIConfigMaxBytes {
		return 0, false, errPayloadTooLarge("配置过大，请检查是否选错了字段")
	}

	var saved int64
	var unchanged bool
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var existing string
		qerr := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='pose_ai_config'").Scan(&existing)
		if qerr == nil && strings.TrimSpace(existing) != "" {
			if pt, derr := s.keys.OpenPoseAI(strings.TrimSpace(existing)); derr == nil {
				var old map[string]any
				if json.Unmarshal(pt, &old) == nil && old != nil {
					if reflect.DeepEqual(old["config"], cfgMap) {
						if sf, ok := strictFiniteFloat(old["saved"]); ok {
							saved = int64(sf)
						}
						unchanged = true
						return nil
					}
				}
			}
		} else if qerr != nil && !errors.Is(qerr, sql.ErrNoRows) {
			return qerr
		}

		saved = int64(nowSec * 1000)
		encoded, err := marshalCompactNoEscape(map[string]any{"config": cfgMap, "saved": saved})
		if err != nil {
			return err
		}
		sealed, err := s.keys.SealPoseAI([]byte(encoded))
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(
			ctx,
			`INSERT INTO settings(key, value) VALUES ('pose_ai_config', ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			sealed,
		)
		return err
	})
	return saved, unchanged, err
}

func decodeStrictBase64URL(val string, wantLen int, label string) error {
	if val == "" || len(val) > 256 {
		return errValidation(label + " 格式不正确")
	}
	raw, err := base64.RawURLEncoding.Strict().DecodeString(val)
	if err != nil || len(raw) != wantLen || base64.RawURLEncoding.EncodeToString(raw) != val {
		return errValidation(label + " 格式不正确")
	}
	return nil
}

// SaveWebPushSubscription implements PUT /api/webpush/subscription.
func (s *Service) SaveWebPushSubscription(ctx context.Context, user store.UserRow, endpoint string, keys map[string]string, nowSec float64) (int64, error) {
	u, err := url.Parse(endpoint)
	if err != nil || len([]rune(endpoint)) > 4096 || u.Scheme != "https" || u.User != nil || u.Fragment != "" {
		return 0, errValidation("浏览器推送地址无效或不受支持")
	}
	port := u.Port()
	if port != "" && port != "443" {
		return 0, errValidation("浏览器推送地址无效或不受支持")
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	trusted := host == "fcm.googleapis.com" ||
		strings.HasSuffix(host, ".push.services.mozilla.com") ||
		strings.HasSuffix(host, ".notify.windows.com") ||
		host == "web.push.apple.com" ||
		strings.HasSuffix(host, ".push.apple.com")
	if host == "" || !trusted {
		return 0, errValidation("浏览器推送地址无效或不受支持")
	}

	p256dh := keys["p256dh"]
	auth := keys["auth"]
	if err := decodeStrictBase64URL(p256dh, 65, "浏览器推送公钥"); err != nil {
		return 0, err
	}
	if err := decodeStrictBase64URL(auth, 16, "浏览器推送认证密钥"); err != nil {
		return 0, err
	}
	pubBytes, _ := base64.RawURLEncoding.Strict().DecodeString(p256dh)
	if _, err := ecdh.P256().NewPublicKey(pubBytes); err != nil {
		return 0, errValidation("浏览器推送公钥格式不正确")
	}

	subJSON, err := marshalCompactNoEscape(map[string]any{
		"endpoint": endpoint,
		"keys": map[string]string{
			"p256dh": p256dh,
			"auth":   auth,
		},
	})
	if err != nil {
		return 0, err
	}
	sealed, err := s.keys.SealWebPushSub([]byte(subJSON))
	if err != nil {
		return 0, err
	}
	digest := crypto.DigestToken(endpoint)

	var count int64
	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var oldID, oldUser string
		qerr := conn.QueryRowContext(
			ctx,
			"SELECT id, user_id FROM webpush_subscriptions WHERE endpoint_hash=?",
			digest,
		).Scan(&oldID, &oldUser)
		if qerr == nil && oldUser != user.ID {
			if _, err := conn.ExecContext(ctx, "DELETE FROM webpush_subscriptions WHERE id=?", oldID); err != nil {
				return err
			}
			qerr = sql.ErrNoRows
		} else if qerr != nil && !errors.Is(qerr, sql.ErrNoRows) {
			return qerr
		}

		if errors.Is(qerr, sql.ErrNoRows) {
			if _, err := conn.ExecContext(
				ctx,
				"INSERT INTO webpush_subscriptions(id,user_id,endpoint_hash,payload,created,updated) VALUES (?,?,?,?,?,?)",
				store.NewUUIDHex(), user.ID, digest, sealed, nowSec, nowSec,
			); err != nil {
				return err
			}
		} else {
			if _, err := conn.ExecContext(
				ctx,
				"UPDATE webpush_subscriptions SET payload=?, updated=? WHERE id=?",
				sealed, nowSec, oldID,
			); err != nil {
				return err
			}
		}
		return conn.QueryRowContext(
			ctx,
			"SELECT count(*) FROM webpush_subscriptions WHERE user_id=?",
			user.ID,
		).Scan(&count)
	})
	return count, err
}

func peerSettingsTx(ctx context.Context, conn *sql.Conn, userID string) (map[string]bool, map[string]any) {
	var raw string
	saved := map[string]any{}
	if err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", "peer_settings:"+userID).Scan(&raw); err == nil && raw != "" {
		var m map[string]any
		if json.Unmarshal([]byte(raw), &m) == nil && m != nil {
			saved = m
		}
	}
	return extractPeerSwitches(saved), extractPeerPolicy(saved)
}

func peerHomeLoadTx(ctx context.Context, conn *sql.Conn, userID string) map[string]any {
	var raw string
	if err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", "peer_home:"+userID).Scan(&raw); err != nil || strings.TrimSpace(raw) == "" {
		return nil
	}
	var m map[string]any
	if json.Unmarshal([]byte(raw), &m) != nil || m == nil {
		return nil
	}
	return m
}

func peerHomeSaveTx(ctx context.Context, conn *sql.Conn, userID string, state map[string]any) error {
	key := "peer_home:" + userID
	if state == nil {
		_, err := conn.ExecContext(ctx, "DELETE FROM app_state WHERE key=?", key)
		return err
	}
	encoded, err := marshalCompactNoEscape(state)
	if err != nil {
		return err
	}
	_, err = conn.ExecContext(
		ctx,
		`INSERT INTO app_state(key, value) VALUES (?, ?)
		 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
		key, encoded,
	)
	return err
}

func peerHomeAllowedTx(ctx context.Context, conn *sql.Conn, userID string, nowSec float64) bool {
	sw, pol := peerSettingsTx(ctx, conn, userID)
	halt := peerHaltState(pol, nowSec)
	return !isTruthy(halt["halted"]) && pol["location_level"] == "exact" && sw["events"]
}

func peerPlacesReadTx(ctx context.Context, conn *sql.Conn, userID string) map[string]any {
	places := map[string]any{}
	var raw string
	if err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", "peer_map_places:"+userID).Scan(&raw); err == nil && strings.TrimSpace(raw) != "" {
		var m map[string]any
		if json.Unmarshal([]byte(raw), &m) == nil && m != nil {
			places = m
		}
	}
	active := peerHomeLoadTx(ctx, conn, userID)
	if active != nil {
		places["home"] = map[string]any{"lat": active["lat"], "lng": active["lng"]}
	}
	return map[string]any{
		"home":    places["home"],
		"work":    places["work"],
		"arrival": active != nil,
	}
}

func peerPlacesSnapshotTx(ctx context.Context, conn *sql.Conn, userID string) map[string]any {
	res := peerPlacesReadTx(ctx, conn, userID)
	var lat, lng float64
	if err := conn.QueryRowContext(ctx, "SELECT lat, lng FROM peer_location_latest WHERE user=?", userID).Scan(&lat, &lng); err == nil && validMapPoint(lat, lng) {
		res["center"] = map[string]any{"lat": model.JSONFloat(lat), "lng": model.JSONFloat(lng)}
	} else {
		res["center"] = nil
	}
	return res
}

func parseMapPointInput(val any) (map[string]any, error) {
	m, ok := val.(map[string]any)
	if !ok || m == nil {
		return nil, errValidation("请在地图上选择位置")
	}
	lat, okLat := strictFiniteFloat(m["lat"])
	lng, okLng := strictFiniteFloat(m["lng"])
	if !okLat || !okLng || !validMapPoint(lat, lng) {
		return nil, errValidation("位置无效，请重新选点")
	}
	return map[string]any{"lat": model.JSONFloat(lat), "lng": model.JSONFloat(lng)}, nil
}

func resetPeerHomeTx(ctx context.Context, conn *sql.Conn, userID string, places map[string]any, nowSec float64) error {
	home, _ := places["home"].(map[string]any)
	if home != nil && isTruthy(places["arrival"]) {
		return peerHomeSaveTx(ctx, conn, userID, map[string]any{
			"lat":  home["lat"],
			"lng":  home["lng"],
			"last": nowSec,
			"away": false,
		})
	}
	return peerHomeSaveTx(ctx, conn, userID, nil)
}

func changePeerPlacesTx(ctx context.Context, conn *sql.Conn, userID string, body map[string]any, nowSec float64) (map[string]any, error) {
	places := peerPlacesReadTx(ctx, conn, userID)
	kind, _ := body["kind"].(string)
	switch kind {
	case "arrival":
		enabled, isBool := body["enabled"].(bool)
		if !isBool || (enabled && places["home"] == nil) {
			return nil, errValidation("请先在地图上设置家")
		}
		if enabled && !peerHomeAllowedTx(ctx, conn, userID, nowSec) {
			return nil, errValidation("请先开启位置和事件共享")
		}
		if enabled != isTruthy(places["arrival"]) {
			places["arrival"] = enabled
			if err := resetPeerHomeTx(ctx, conn, userID, places, nowSec); err != nil {
				return nil, err
			}
		}
	case "home", "work":
		if del, ok := body["delete"].(bool); ok && del {
			places[kind] = nil
		} else {
			pt, err := parseMapPointInput(body["point"])
			if err != nil {
				return nil, err
			}
			places[kind] = pt
		}
		if kind == "home" {
			if err := resetPeerHomeTx(ctx, conn, userID, places, nowSec); err != nil {
				return nil, err
			}
		}
	default:
		return nil, errValidation("请选择家或单位")
	}

	data := make(map[string]any)
	for _, k := range []string{"home", "work"} {
		if places[k] != nil {
			data[k] = places[k]
		}
	}
	key := "peer_map_places:" + userID
	if len(data) > 0 {
		encoded, err := marshalCompactNoEscape(data)
		if err != nil {
			return nil, err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO app_state(key, value) VALUES (?, ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			key, encoded,
		); err != nil {
			return nil, err
		}
	} else {
		if _, err := conn.ExecContext(ctx, "DELETE FROM app_state WHERE key=?", key); err != nil {
			return nil, err
		}
	}
	return peerPlacesSnapshotTx(ctx, conn, userID), nil
}

// ChangePeerPlaces implements PUT /api/peer/places.
func (s *Service) ChangePeerPlaces(ctx context.Context, user store.UserRow, body map[string]any, nowSec float64) (map[string]any, error) {
	var state map[string]any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var cerr error
		state, cerr = changePeerPlacesTx(ctx, conn, user.ID, body, nowSec)
		if cerr != nil {
			return cerr
		}
		_, cerr = store.BumpPeerRevisionTx(ctx, conn)
		return cerr
	})
	return state, err
}

func peerHomeReliable(id string, backfill int64, lat, lng float64, acc sql.NullFloat64, ts, nowSec float64) bool {
	if strings.HasPrefix(id, "pl-hb-") || backfill != 0 {
		return false
	}
	if !acc.Valid || acc.Float64 <= 0 || acc.Float64 > 50 {
		return false
	}
	if nowSec-ts < 0 || nowSec-ts > peerHomeMaxAge {
		return false
	}
	return lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180
}

// SetPeerHome implements PUT /api/peer/home.
func (s *Service) SetPeerHome(ctx context.Context, user store.UserRow, enabled bool, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if enabled {
			if !peerHomeAllowedTx(ctx, conn, user.ID, nowSec) {
				return errValidation("请先开启精确定位和事件共享")
			}
			var id string
			var lat, lng, ts float64
			var acc, speed sql.NullFloat64
			var backfill int64
			err := conn.QueryRowContext(
				ctx,
				`SELECT id, lat, lng, ts, acc, speed, backfill
				 FROM peer_location_points
				 WHERE user=? AND ts BETWEEN ? AND ?
				 ORDER BY ts DESC LIMIT 1`,
				user.ID, nowSec-peerHomeMaxAge, nowSec,
			).Scan(&id, &lat, &lng, &ts, &acc, &speed, &backfill)
			if err != nil || !peerHomeReliable(id, backfill, lat, lng, acc, ts, nowSec) || (speed.Valid && speed.Float64 > 2.5) {
				return errValidation("请在家中静止，等待获取准确定位后重试")
			}
			return peerHomeSaveTx(ctx, conn, user.ID, map[string]any{
				"lat":  lat,
				"lng":  lng,
				"last": nowSec,
				"away": false,
			})
		}
		_, err := changePeerPlacesTx(ctx, conn, user.ID, map[string]any{"kind": "home", "delete": true}, nowSec)
		return err
	})
}

// PostPeerEvents implements POST /api/peer/events.
func (s *Service) PostPeerEvents(ctx context.Context, user store.UserRow, events []any, nowSec float64) (int, error) {
	if len(events) > peerEventsBatchMax {
		return 0, errValidation(fmt.Sprintf("事件一次最多 %d 条", peerEventsBatchMax))
	}
	var accepted int
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		sw, _ := peerSettingsTx(ctx, conn, user.ID)
		if !sw["events"] {
			return errValidation("报备动态已关闭")
		}
		for _, raw := range events {
			ev, ok := raw.(map[string]any)
			if !ok || ev == nil {
				continue
			}
			eid := stringOrEmpty(ev["id"])
			etype := stringOrEmpty(ev["type"])
			ts, okTS := strictFiniteFloat(ev["ts"])
			if eid == "" || etype == "" || !okTS {
				continue
			}
			var one int
			if err := conn.QueryRowContext(ctx, "SELECT 1 FROM peer_events WHERE id=?", eid).Scan(&one); err == nil {
				continue
			}
			summary := truncateRunes(stringOrEmpty(ev["summary"]), 200)
			push := peerDefaultPushTypes[etype]
			pushedVal := 0
			if push {
				pushedVal = 1
			}
			if _, err := conn.ExecContext(
				ctx,
				"INSERT INTO peer_events(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,?,?)",
				eid, user.ID, etype, ts, summary, pushedVal, nowSec,
			); err != nil {
				return err
			}
			if push {
				if err := store.InsertNoticeTx(ctx, conn, "peer", summary, "", user.ID, "", "", nowSec); err != nil {
					return err
				}
			}
			accepted++
		}
		_, err := store.BumpPeerRevisionTx(ctx, conn)
		return err
	})
	return accepted, err
}

type peerSample struct {
	id       string
	ts       float64
	lat      float64
	lng      float64
	acc      sql.NullFloat64
	speed    sql.NullFloat64
	backfill int64
}

func peerHomeObserveTx(ctx context.Context, conn *sql.Conn, userID string, samples []peerSample, nowSec float64) error {
	state := peerHomeLoadTx(ctx, conn, userID)
	if state == nil || !peerHomeAllowedTx(ctx, conn, userID, nowSec) {
		return nil
	}
	sLat, okSLat := strictFiniteFloat(state["lat"])
	sLng, okSLng := strictFiniteFloat(state["lng"])
	last, _ := strictFiniteFloat(state["last"])
	if !okSLat || !okSLng {
		return nil
	}
	away := isTruthy(state["away"])
	hasSince := false
	since := 0.0
	if sv, ok := strictFiniteFloat(state["since"]); ok {
		hasSince = true
		since = sv
	}

	sort.SliceStable(samples, func(i, j int) bool {
		return samples[i].ts < samples[j].ts
	})
	for _, p := range samples {
		if p.ts <= last || !peerHomeReliable(p.id, p.backfill, p.lat, p.lng, p.acc, p.ts, nowSec) {
			continue
		}
		if p.ts-last > peerHomeHeartbeatGap {
			hasSince = false
		}
		last = p.ts
		dist := haversineMeters(sLat, sLng, p.lat, p.lng)
		var candidate bool
		if away {
			candidate = dist+p.acc.Float64 <= peerHomeEnterM && (!p.speed.Valid || p.speed.Float64 <= 2.5)
		} else {
			candidate = dist-p.acc.Float64 >= peerHomeExitM
		}
		if !candidate {
			hasSince = false
			continue
		}
		if !hasSince {
			since = p.ts
			hasSince = true
		}
		if p.ts-since < peerHomeConfirmSec {
			continue
		}
		hasSince = false
		away = !away
		if away {
			continue
		}
		const summary = "TA 已到家（自动提醒）"
		if _, err := conn.ExecContext(
			ctx,
			"INSERT INTO peer_events(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,1,?)",
			store.NewUUIDHex(), userID, "arrive_place", p.ts, summary, nowSec,
		); err != nil {
			return err
		}
		if err := store.InsertNoticeTx(ctx, conn, "peer", summary, "", userID, "", "", nowSec); err != nil {
			return err
		}
	}

	out := map[string]any{
		"lat":  sLat,
		"lng":  sLng,
		"last": last,
		"away": away,
	}
	if hasSince {
		out["since"] = since
	}
	return peerHomeSaveTx(ctx, conn, userID, out)
}

func nullableFloatArg(v any) any {
	if v == nil {
		return nil
	}
	if f, ok := strictFiniteFloat(v); ok {
		return f
	}
	return nil
}

// PostPeerLocation implements POST /api/peer/location.
func (s *Service) PostPeerLocation(ctx context.Context, user store.UserRow, points []any, latest map[string]any, nowSec float64) (int, error) {
	if len(points) > peerLocBatchMax {
		return 0, errValidation(fmt.Sprintf("轨迹点一次最多 %d 条", peerLocBatchMax))
	}
	var accepted int
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, pol := peerSettingsTx(ctx, conn, user.ID)
		halt := peerHaltState(pol, nowSec)
		if isTruthy(halt["halted"]) {
			if halt["reason"] == "off" {
				return errValidation("报备已关闭")
			}
			return errValidation("报备已暂停")
		}
		if pol["location_level"] == "off" {
			return errValidation("定位共享已关闭，请先在守护设置中开启")
		}
		street := pol["location_level"] == "street"
		var samples []peerSample

		for _, raw := range points {
			pt, ok := raw.(map[string]any)
			if !ok || pt == nil {
				continue
			}
			pid := stringOrEmpty(pt["id"])
			plat, okLat := strictFiniteFloat(pt["lat"])
			plng, okLng := strictFiniteFloat(pt["lng"])
			if pid == "" || !okLat || !okLng {
				continue
			}
			var one int
			if err := conn.QueryRowContext(ctx, "SELECT 1 FROM peer_location_points WHERE id=?", pid).Scan(&one); err == nil {
				continue
			}
			if plat < -90 || plat > 90 || plng < -180 || plng > 180 {
				continue
			}
			tsRaw, okTS := strictFiniteFloat(pt["ts"])
			if !okTS {
				continue
			}
			ts := store.TSToSec(tsRaw)
			if math.IsNaN(ts) || math.IsInf(ts, 0) || ts <= 0 {
				continue
			}
			var accNull, speedNull sql.NullFloat64
			if av, has := pt["acc"]; has && av != nil {
				af, ok := strictFiniteFloat(av)
				if !ok {
					continue
				}
				accNull = sql.NullFloat64{Float64: af, Valid: true}
			}
			if sv, has := pt["speed"]; has && sv != nil {
				sf, ok := strictFiniteFloat(sv)
				if !ok {
					continue
				}
				speedNull = sql.NullFloat64{Float64: sf, Valid: true}
			}
			if street {
				plat = gridRound(plat)
				plng = gridRound(plng)
			}
			placeName := ""
			if pn, ok := pt["place_name"].(string); ok {
				placeName = truncateRunes(strings.TrimSpace(pn), 80)
			}
			src := "native"
			if prov, ok := pt["provider"].(string); ok && strings.ToLower(strings.TrimSpace(prov)) == "amap" {
				src = "amap"
			}
			trigger := ""
			if tr, ok := pt["trigger"].(string); ok {
				trigger = truncateRunes(strings.TrimSpace(tr), 16)
			}
			backfill := int64(0)
			if isTruthy(pt["backfill"]) {
				backfill = 1
			}
			var accArg, speedArg any
			if accNull.Valid {
				accArg = accNull.Float64
			}
			if speedNull.Valid {
				speedArg = speedNull.Float64
			}
			if _, err := conn.ExecContext(
				ctx,
				`INSERT INTO peer_location_points(id,user,ts,lat,lng,acc,speed,backfill,place_name,src,trigger,created)
				 VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
				pid, user.ID, ts, plat, plng, accArg, speedArg, backfill, placeName, src, trigger, nowSec,
			); err != nil {
				return err
			}
			accepted++
			if !street {
				samples = append(samples, peerSample{
					id:       pid,
					ts:       ts,
					lat:      plat,
					lng:      plng,
					acc:      accNull,
					speed:    speedNull,
					backfill: backfill,
				})
			}
		}

		if len(samples) > 0 {
			if err := peerHomeObserveTx(ctx, conn, user.ID, samples, nowSec); err != nil {
				return err
			}
		}

		if latest != nil {
			stampRaw := nowSec
			if sv, has := latest["ts"]; has {
				if sf, ok := strictFiniteFloat(sv); ok {
					stampRaw = math.Min(store.TSToSec(sf), nowSec)
				} else {
					stampRaw = 0
				}
			}
			llat, okLat := strictFiniteFloat(latest["lat"])
			llng, okLng := strictFiniteFloat(latest["lng"])
			if stampRaw > 0 && okLat && okLng && llat >= -90 && llat <= 90 && llng >= -180 && llng <= 180 {
				if street {
					llat = gridRound(llat)
					llng = gridRound(llng)
				}
				placeName := ""
				if pn, ok := latest["place_name"].(string); ok {
					placeName = truncateRunes(strings.TrimSpace(pn), 80)
				}
				if _, err := conn.ExecContext(
					ctx,
					`INSERT INTO peer_location_latest(user,lat,lng,acc,speed,battery,charging,net,wifi,place_name,updated)
					 VALUES (?,?,?,?,?,?,?,?,?,?,?)
					 ON CONFLICT(user) DO UPDATE SET lat=excluded.lat,
					 lng=excluded.lng,acc=excluded.acc,speed=excluded.speed,
					 battery=excluded.battery,charging=excluded.charging,
					 net=excluded.net,wifi=excluded.wifi,
					 place_name=excluded.place_name,updated=excluded.updated
					 WHERE excluded.updated >= peer_location_latest.updated`,
					user.ID, llat, llng,
					nullableFloatArg(latest["acc"]),
					nullableFloatArg(latest["speed"]),
					latest["battery"],
					latest["charging"],
					latest["net"],
					latest["wifi"],
					placeName,
					stampRaw,
				); err != nil {
					return err
				}
			}
		}

		_, err := store.BumpPeerRevisionTx(ctx, conn)
		return err
	})
	return accepted, err
}
