package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	peerMaskedPkg  = "masked.other"
	peerMaskedName = "其他应用"
	peerPokeLimit  = 6
)

var (
	peerStateKinds = map[string]bool{
		"state.battery": true, "state.net": true, "state.unlock": true, "state.screen": true,
	}
	peerUsageKinds = map[string]bool{
		"usage.session": true, "usage.now": true,
	}
	peerNetKinds = map[string]bool{
		"wifi": true, "cell": true, "none": true,
	}
	peerPokeScenes = map[string]bool{
		"poke": true, "hug": true, "care": true,
	}
	peerLevelLabels = map[string]map[string]string{
		"location_level": {"exact": "精确轨迹", "street": "仅街区", "off": "关闭"},
		"usage_level":    {"full": "时长+分布", "screen_only": "仅亮灭屏", "off": "关闭"},
		"app_level":      {"stream": "精确时间流", "top5": "仅 Top5", "off": "关闭"},
		"network_level":  {"ssid": "显示 SSID", "type_only": "仅网络类型", "off": "关闭"},
	}
	peerLevelOrder = []string{"location_level", "usage_level", "app_level", "network_level"}
	peerLevelNames = map[string]string{
		"location_level": "位置与轨迹",
		"usage_level":    "手机使用情况",
		"app_level":      "软件打开记录",
		"network_level":  "网络与 Wi-Fi",
	}
)

// PeerReportInput mirrors report_routes.py:ReportIn.
type PeerReportInput struct {
	Scene     string
	Summary   string
	Note      string
	PlaceName string
	Push      *bool
	ClientID  string
	TS        *float64
	Kind      string
	Payload   map[string]any
}

func stringSliceFromAny(v any) []string {
	switch arr := v.(type) {
	case []string:
		return append([]string{}, arr...)
	case []any:
		out := make([]string, 0, len(arr))
		for _, it := range arr {
			if it != nil {
				out = append(out, fmt.Sprint(it))
			}
		}
		return out
	default:
		return []string{}
	}
}

func mergePeerPolicy(base, patch map[string]any) map[string]any {
	merged := make(map[string]any, len(base)+len(patch))
	for k, v := range base {
		merged[k] = v
	}
	for k, v := range patch {
		merged[k] = v
	}
	// Ensure sensitive_pkgs survives as []any for normalizePeerPolicy.
	if _, ok := merged["sensitive_pkgs"].([]string); ok {
		ss := merged["sensitive_pkgs"].([]string)
		aa := make([]any, len(ss))
		for i, s := range ss {
			aa[i] = s
		}
		merged["sensitive_pkgs"] = aa
	}
	return normalizePeerPolicy(merged)
}

func switchesFromPolicyMap(pol map[string]any, events bool, trackPtr *bool) map[string]bool {
	locOn := pol["location_level"] != "off"
	trackOn := locOn
	if trackPtr != nil {
		trackOn = *trackPtr
	}
	return map[string]bool{
		"location": locOn,
		"track":    trackOn,
		"usage":    pol["usage_level"] != "off",
		"events":   events,
	}
}

func policyFromSwitchesWithBase(sw map[string]bool, base map[string]any) map[string]any {
	p := mergePeerPolicy(base, nil)
	if sw["location"] {
		p["location_level"] = "exact"
	} else {
		p["location_level"] = "off"
	}
	if sw["usage"] {
		p["usage_level"] = "full"
		p["app_level"] = "stream"
	} else {
		p["usage_level"] = "off"
		p["app_level"] = "off"
	}
	if sw["events"] {
		p["network_level"] = "ssid"
	} else {
		p["network_level"] = "off"
	}
	return p
}

type policyChangeItem struct {
	Action string `json:"action"`
	Detail string `json:"detail"`
}

func fmtAuditTS(ts any, loc *time.Location) string {
	f, ok := strictFiniteFloat(ts)
	if !ok {
		return "稍后"
	}
	sec := int64(f)
	nsec := int64((f - float64(sec)) * 1e9)
	return time.Unix(sec, nsec).In(loc).Format("01-02 15:04")
}

func describePolicyChanges(oldPol, newPol map[string]any, loc *time.Location) []policyChangeItem {
	changes := make([]policyChangeItem, 0)
	if isTruthy(oldPol["global_off"]) != isTruthy(newPol["global_off"]) {
		detail := "恢复了报备"
		if isTruthy(newPol["global_off"]) {
			detail = "完全关闭了报备"
		}
		changes = append(changes, policyChangeItem{Action: "global_off", Detail: detail})
	}
	oldUntil, hasOld := strictFiniteFloat(oldPol["paused_until"])
	newUntil, hasNew := strictFiniteFloat(newPol["paused_until"])
	if oldUntil == 0 {
		hasOld = false
	}
	if newUntil == 0 {
		hasNew = false
	}
	if hasOld != hasNew || (hasOld && hasNew && oldUntil != newUntil) {
		if hasNew {
			changes = append(changes, policyChangeItem{Action: "pause", Detail: "暂停报备至 " + fmtAuditTS(newUntil, loc)})
		} else {
			changes = append(changes, policyChangeItem{Action: "resume", Detail: "结束了暂停，恢复报备"})
		}
	}
	for _, key := range peerLevelOrder {
		ov := stringOrEmpty(oldPol[key])
		nv := stringOrEmpty(newPol[key])
		if ov != nv {
			label := peerLevelLabels[key][nv]
			if label == "" {
				label = nv
			}
			changes = append(changes, policyChangeItem{
				Action: key,
				Detail: "把" + peerLevelNames[key] + "调为" + label,
			})
		}
	}
	oldBat := oldPol["battery"] != false
	newBat := newPol["battery"] != false
	if oldBat != newBat {
		d := "关闭了电量与充电上报"
		if newBat {
			d = "开启了电量与充电上报"
		}
		changes = append(changes, policyChangeItem{Action: "battery", Detail: d})
	}
	oldAlert := oldPol["battery_alert"] != false
	newAlert := newPol["battery_alert"] != false
	if oldAlert != newAlert {
		d := "关闭了低电量提醒"
		if newAlert {
			d = "开启了低电量提醒"
		}
		changes = append(changes, policyChangeItem{Action: "battery_alert", Detail: d})
	}
	oldFold := oldPol["fold_short"] != false
	newFold := newPol["fold_short"] != false
	if oldFold != newFold {
		d := "关闭了短暂切换折叠"
		if newFold {
			d = "开启了短暂切换折叠"
		}
		changes = append(changes, policyChangeItem{Action: "fold_short", Detail: d})
	}
	oldPkgs := stringSliceFromAny(oldPol["sensitive_pkgs"])
	newPkgs := stringSliceFromAny(newPol["sensitive_pkgs"])
	if !slices.Equal(oldPkgs, newPkgs) {
		added, removed := 0, 0
		for _, p := range newPkgs {
			if !slices.Contains(oldPkgs, p) {
				added++
			}
		}
		for _, p := range oldPkgs {
			if !slices.Contains(newPkgs, p) {
				removed++
			}
		}
		parts := make([]string, 0, 2)
		if added > 0 {
			parts = append(parts, fmt.Sprintf("新增 %d 个", added))
		}
		if removed > 0 {
			parts = append(parts, fmt.Sprintf("移除 %d 个", removed))
		}
		changes = append(changes, policyChangeItem{
			Action: "sensitive_pkgs",
			Detail: "调整了敏感应用清单（" + strings.Join(parts, "、") + "）",
		})
	}
	return changes
}

func spaceLocTx(ctx context.Context, conn *sql.Conn) *time.Location {
	var raw string
	tzName := "Asia/Shanghai"
	if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='space'").Scan(&raw); err == nil && raw != "" {
		var m map[string]any
		if json.Unmarshal([]byte(raw), &m) == nil && m != nil {
			if tz, ok := m["timezone"].(string); ok && strings.TrimSpace(tz) != "" {
				tzName = strings.TrimSpace(tz)
			}
		}
	}
	return resolveSpaceLocation(map[string]any{"timezone": tzName})
}

func loadReportPresetsTx(ctx context.Context, conn *sql.Conn) []map[string]any {
	var raw string
	if err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key='peer_report_presets'").Scan(&raw); err != nil || strings.TrimSpace(raw) == "" {
		return defaultReportPresets
	}
	var items []map[string]any
	if json.Unmarshal([]byte(raw), &items) != nil || len(items) == 0 {
		return defaultReportPresets
	}
	return items
}

// PutPeerSettings implements PUT /api/peer/settings.
func (s *Service) PutPeerSettings(ctx context.Context, user store.UserRow, body map[string]any, nowSec float64) (map[string]any, error) {
	var result map[string]any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		oldSw, oldPol := peerSettingsTx(ctx, conn, user.ID)
		oldEvents := oldSw["events"]

		polPatch, hasPolicy := body["policy"].(map[string]any)
		hasSwitch := false
		for _, k := range peerShareKeys {
			if _, ok := body[k]; ok {
				hasSwitch = true
				break
			}
		}

		var outSw map[string]bool
		var newPol map[string]any
		switch {
		case hasPolicy:
			newPol = mergePeerPolicy(oldPol, polPatch)
			events := oldEvents
			if ev, ok := body["events"]; ok {
				events = isTruthy(ev)
			}
			var trackPtr *bool
			if tr, ok := body["track"]; ok {
				b := isTruthy(tr)
				trackPtr = &b
			}
			outSw = switchesFromPolicyMap(newPol, events, trackPtr)
		case hasSwitch:
			outSw = make(map[string]bool, 4)
			for _, k := range peerShareKeys {
				if v, ok := body[k]; ok {
					outSw[k] = isTruthy(v)
				} else {
					outSw[k] = true
				}
			}
			newPol = policyFromSwitchesWithBase(outSw, oldPol)
		default:
			newPol = mergePeerPolicy(oldPol, nil)
			outSw = switchesFromPolicyMap(newPol, oldEvents, nil)
		}

		saved := map[string]any{
			"location": outSw["location"],
			"track":    outSw["track"],
			"events":   outSw["events"],
			"usage":    outSw["usage"],
			"policy":   newPol,
		}
		encoded, err := marshalCompactNoEscape(saved)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO app_state(key, value) VALUES (?, ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			"peer_settings:"+user.ID, encoded,
		); err != nil {
			return err
		}

		loc := spaceLocTx(ctx, conn)
		changes := describePolicyChanges(oldPol, newPol, loc)
		details := make([]string, 0, len(changes))
		for _, ch := range changes {
			details = append(details, ch.Detail)
			if _, err := conn.ExecContext(
				ctx,
				"INSERT INTO peer_policy_audit(id,user,ts,action,detail) VALUES (?,?,?,?,?)",
				store.NewUUIDHex(), user.ID, nowSec, truncateRunes(ch.Action, 32), truncateRunes(ch.Detail, 200),
			); err != nil {
				return err
			}
		}
		if len(changes) > 0 {
			pJSON, err := marshalCompactNoEscape(map[string]any{"changes": changes})
			if err != nil {
				return err
			}
			if _, err := conn.ExecContext(
				ctx,
				`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,payload)
				 VALUES (?,?,?,?,?,0,?,'auto','','','','',?)`,
				store.NewUUIDHex(), user.ID, peerPolicyEvent, nowSec,
				truncateRunes(strings.Join(details, "；"), 200), nowSec, pJSON,
			); err != nil {
				return err
			}
			if _, err := store.BumpPeerRevisionTx(ctx, conn); err != nil {
				return err
			}
		}

		if !peerHomeAllowedTx(ctx, conn, user.ID, nowSec) {
			if _, err := changePeerPlacesTx(ctx, conn, user.ID, map[string]any{"kind": "arrival", "enabled": false}, nowSec); err != nil {
				return err
			}
		}
		if _, err := store.BumpPeerRevisionTx(ctx, conn); err != nil {
			return err
		}

		result = map[string]any{
			"location": saved["location"],
			"track":    saved["track"],
			"events":   saved["events"],
			"usage":    saved["usage"],
			"policy":   saved["policy"],
			"changes":  details,
		}
		return nil
	})
	return result, err
}

func peerTelemetryAllowed(kind string, policy map[string]any, nowSec float64) string {
	halt := peerHaltState(policy, nowSec)
	if isTruthy(halt["halted"]) {
		if halt["reason"] == "off" {
			return "报备已关闭"
		}
		return "报备已暂停"
	}
	if kind == "state.net" && policy["network_level"] == "off" {
		return "网络共享已关闭"
	}
	if (kind == "state.screen" || kind == "state.unlock") && policy["usage_level"] == "off" {
		return "手机使用共享已关闭"
	}
	if kind == "state.battery" && policy["battery"] == false {
		return "电量共享已关闭"
	}
	if strings.HasPrefix(kind, "usage.") {
		if policy["usage_level"] == "off" {
			return "手机使用共享已关闭"
		}
		if policy["app_level"] == "off" {
			return "应用记录共享已关闭"
		}
		if kind == "usage.now" && policy["app_level"] != "stream" {
			return "应用记录不是精确时间流档，不接收正在使用"
		}
	}
	return ""
}

func validatePeerStatePayload(kind string, payload map[string]any) (map[string]any, error) {
	if payload == nil {
		return nil, errValidation("payload 必须是对象")
	}
	reqInt := func(name string, hasLo bool, lo int, hasHi bool, hi int) (int, error) {
		f, ok := strictFiniteFloat(payload[name])
		if !ok {
			return 0, errValidation(name + " 必须是数字")
		}
		iv := int(f)
		if hasLo && iv < lo {
			return 0, errValidation(fmt.Sprintf("%s 不能小于 %d", name, lo))
		}
		if hasHi && iv > hi {
			return 0, errValidation(fmt.Sprintf("%s 不能大于 %d", name, hi))
		}
		return iv, nil
	}

	out := make(map[string]any)
	switch kind {
	case "state.battery":
		lvl, err := reqInt("level", true, 0, true, 100)
		if err != nil {
			return nil, err
		}
		charging, isBool := payload["charging"].(bool)
		if !isBool {
			return nil, errValidation("charging 必须是布尔")
		}
		out["level"] = lvl
		out["charging"] = charging
	case "state.net":
		net, _ := payload["net"].(string)
		if !peerNetKinds[net] {
			return nil, errValidation("net 必须是 wifi/cell/none 之一")
		}
		out["net"] = net
		ssid := ""
		if sv, ok := payload["ssid"].(string); ok {
			ssid = truncateRunes(sv, 64)
		}
		out["ssid"] = ssid
	case "state.unlock":
		cnt, err := reqInt("count", true, 1, false, 0)
		if err != nil {
			return nil, err
		}
		win, err := reqInt("window_sec", true, 0, false, 0)
		if err != nil {
			return nil, err
		}
		out["count"] = cnt
		out["window_sec"] = win
	case "state.screen":
		sec, err := reqInt("session_sec", true, 0, false, 0)
		if err != nil {
			return nil, err
		}
		out["session_sec"] = sec
		out["on"] = isTruthy(payload["on"])
	default:
		return nil, errValidation("未知状态事件类型：" + kind)
	}
	for _, k := range []string{"tier", "policy"} {
		if sv, ok := payload[k].(string); ok && strings.TrimSpace(sv) != "" {
			out[k] = truncateRunes(strings.TrimSpace(sv), 16)
		}
	}
	return out, nil
}

func validatePeerUsagePayload(kind string, payload map[string]any) (map[string]any, error) {
	if payload == nil {
		return nil, errValidation("payload 必须是对象")
	}
	masked := payload["masked"] == true
	pkg := truncateRunes(strings.TrimSpace(stringOrEmpty(payload["pkg"])), 128)
	app := truncateRunes(strings.TrimSpace(stringOrEmpty(payload["app"])), 64)
	if masked {
		if pkg != "" && pkg != peerMaskedPkg {
			return nil, errValidation("已脱敏的事件不许携带真实包名")
		}
		pkg = peerMaskedPkg
		app = peerMaskedName
	}
	if kind == "usage.now" {
		if app == "" {
			return nil, errValidation("app 不能为空")
		}
		out := map[string]any{"app": app, "masked": masked, "pkg": pkg}
		if sv, ok := strictFiniteFloat(payload["since"]); ok {
			out["since"] = sv
		}
		return out, nil
	}
	if pkg == "" {
		return nil, errValidation("pkg 不能为空")
	}
	if app == "" {
		return nil, errValidation("app 不能为空")
	}
	s0, okS := strictFiniteFloat(payload["start"])
	if !okS {
		return nil, errValidation("start 必须是数字")
	}
	e0, okE := strictFiniteFloat(payload["end"])
	if !okE {
		return nil, errValidation("end 必须是数字")
	}
	if e0 < s0 {
		return nil, errValidation("end 不能早于 start")
	}
	durF, okD := strictFiniteFloat(payload["dur"])
	if !okD {
		durF = e0 - s0
	}
	if durF < 0 {
		durF = 0
	}
	if durF > 86400 {
		durF = 86400
	}
	return map[string]any{
		"pkg":    pkg,
		"app":    app,
		"start":  s0,
		"end":    e0,
		"dur":    int(durF),
		"masked": masked,
	}, nil
}

func batteryCrossedLowTx(ctx context.Context, conn *sql.Conn, userID string, payload map[string]any, policy map[string]any) (bool, error) {
	if policy["battery"] == false || policy["battery_alert"] == false {
		return false, nil
	}
	key := "peer_batt_armed:" + userID
	setArmed := func(armed bool) error {
		v := "0"
		if armed {
			v = "1"
		}
		_, err := conn.ExecContext(
			ctx,
			`INSERT INTO app_state(key, value) VALUES (?, ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			key, v,
		)
		return err
	}
	lvl, _ := payload["level"].(int)
	if isTruthy(payload["charging"]) || lvl >= 25 {
		return false, setArmed(true)
	}
	if lvl >= 20 {
		return false, nil
	}
	var raw string
	armed := true
	if err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", key).Scan(&raw); err == nil {
		armed = strings.TrimSpace(raw) == "1"
	}
	if !armed {
		return false, nil
	}
	return true, setArmed(false)
}

func mergeTopAppTx(ctx context.Context, conn *sql.Conn, userID, day, app string, dur int, nowSec float64) error {
	if app == "" || dur <= 0 {
		return nil
	}
	var raw string
	agg := make(map[string]int)
	if err := conn.QueryRowContext(ctx, "SELECT top_apps FROM peer_usage_daily WHERE user=? AND day=?", userID, day).Scan(&raw); err == nil && strings.TrimSpace(raw) != "" {
		var items []map[string]any
		if json.Unmarshal([]byte(raw), &items) == nil {
			for _, it := range items {
				name := stringOrEmpty(it["app"])
				if name != "" {
					sf, _ := strictFiniteFloat(it["sec"])
					agg[name] = int(sf)
				}
			}
		}
	}
	agg[app] += dur
	type pair struct {
		App string `json:"app"`
		Sec int    `json:"sec"`
	}
	list := make([]pair, 0, len(agg))
	for a, s := range agg {
		list = append(list, pair{App: a, Sec: s})
	}
	sort.Slice(list, func(i, j int) bool {
		if list[i].Sec != list[j].Sec {
			return list[i].Sec > list[j].Sec
		}
		return list[i].App < list[j].App
	})
	if len(list) > 50 {
		list = list[:50]
	}
	encoded, err := marshalCompactNoEscape(list)
	if err != nil {
		return err
	}
	_, err = conn.ExecContext(
		ctx,
		`INSERT INTO peer_usage_daily(user,day,screen_sec,unlocks,top_apps,updated)
		 VALUES (?,?,0,0,?,?)
		 ON CONFLICT(user,day) DO UPDATE SET top_apps=excluded.top_apps, updated=excluded.updated`,
		userID, day, encoded, nowSec,
	)
	return err
}

func applyStateSideEffectsTx(ctx context.Context, conn *sql.Conn, userID, kind string, payload map[string]any, eventTS, nowSec float64) error {
	switch kind {
	case "state.battery":
		ch := 0
		if isTruthy(payload["charging"]) {
			ch = 1
		}
		_, err := conn.ExecContext(
			ctx,
			"UPDATE peer_location_latest SET battery=?, charging=?, state_updated=? WHERE user=?",
			payload["level"], ch, nowSec, userID,
		)
		return err
	case "state.net":
		_, err := conn.ExecContext(
			ctx,
			"UPDATE peer_location_latest SET net=?, wifi=?, state_updated=? WHERE user=?",
			payload["net"], stringOrEmpty(payload["ssid"]), nowSec, userID,
		)
		return err
	case "state.screen":
		day := time.Unix(int64(eventTS), 0).In(spaceLocTx(ctx, conn)).Format("2006-01-02")
		_, err := conn.ExecContext(
			ctx,
			`INSERT INTO peer_usage_daily(user,day,screen_sec,unlocks,updated)
			 VALUES (?,?,?,0,?)
			 ON CONFLICT(user,day) DO UPDATE SET screen_sec=screen_sec+excluded.screen_sec, updated=excluded.updated`,
			userID, day, payload["session_sec"], nowSec,
		)
		return err
	case "state.unlock":
		day := time.Unix(int64(eventTS), 0).In(spaceLocTx(ctx, conn)).Format("2006-01-02")
		_, err := conn.ExecContext(
			ctx,
			`INSERT INTO peer_usage_daily(user,day,screen_sec,unlocks,updated)
			 VALUES (?,?,0,?,?)
			 ON CONFLICT(user,day) DO UPDATE SET unlocks=unlocks+excluded.unlocks, updated=excluded.updated`,
			userID, day, payload["count"], nowSec,
		)
		return err
	case "usage.session":
		day := time.Unix(int64(eventTS), 0).In(spaceLocTx(ctx, conn)).Format("2006-01-02")
		dur, _ := payload["dur"].(int)
		return mergeTopAppTx(ctx, conn, userID, day, stringOrEmpty(payload["app"]), dur, nowSec)
	}
	return nil
}

func getPeerEventByClientIDTx(ctx context.Context, conn *sql.Conn, userID, clientID string) (*store.PeerEventRow, error) {
	var r store.PeerEventRow
	err := conn.QueryRowContext(
		ctx,
		`SELECT id, user, type, ts, summary, pushed, created, source, scene,
		        note, place_name, client_id, ack_by, ack_emoji, ack_at, payload
		 FROM peer_events WHERE user=? AND client_id=?`,
		userID, clientID,
	).Scan(
		&r.ID, &r.User, &r.Type, &r.TS, &r.Summary, &r.Pushed, &r.Created,
		&r.Source, &r.Scene, &r.Note, &r.PlaceName, &r.ClientID,
		&r.AckBy, &r.AckEmoji, &r.AckAt, &r.Payload,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// PostPeerReport implements POST /api/peer/report.
func (s *Service) PostPeerReport(ctx context.Context, user store.UserRow, in PeerReportInput, nowSec float64) (map[string]any, error) {
	var resp map[string]any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		sw, pol := peerSettingsTx(ctx, conn, user.ID)
		if !sw["events"] {
			return errValidation("报备事件共享已关闭")
		}
		cleanCID := truncateRunes(strings.TrimSpace(in.ClientID), 64)
		eventTS := nowSec
		if in.TS != nil {
			eventTS = *in.TS
		}

		// Telemetry branch (state.* / usage.*)
		if in.Kind != "" {
			if !peerStateKinds[in.Kind] && !peerUsageKinds[in.Kind] {
				return errValidation("未知事件类型：" + in.Kind)
			}
			if reason := peerTelemetryAllowed(in.Kind, pol, nowSec); reason != "" {
				return errValidation(reason)
			}
			var payload map[string]any
			var verr error
			if peerStateKinds[in.Kind] {
				payload, verr = validatePeerStatePayload(in.Kind, in.Payload)
			} else {
				payload, verr = validatePeerUsagePayload(in.Kind, in.Payload)
			}
			if verr != nil {
				return verr
			}
			if cleanCID != "" {
				if existing, err := getPeerEventByClientIDTx(ctx, conn, user.ID, cleanCID); err != nil {
					return err
				} else if existing != nil {
					resp = map[string]any{
						"ok": true, "created": false, "event": serializePeerEvent(*existing), "peer_revision": nil,
					}
					return nil
				}
			}

			low := false
			if in.Kind == "state.battery" {
				var berr error
				low, berr = batteryCrossedLowTx(ctx, conn, user.ID, payload, pol)
				if berr != nil {
					return berr
				}
				if low {
					payload["low"] = true
				}
			}

			eid := store.NewUUIDHex()
			pJSON, err := marshalCompactNoEscape(payload)
			if err != nil {
				return err
			}
			summary := peerStateSummary(in.Kind, payload)
			if _, err := conn.ExecContext(
				ctx,
				`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id,payload)
				 VALUES (?,?,?,?,?,0,?,'auto','','','',?,?)`,
				eid, user.ID, in.Kind, eventTS, summary, nowSec, cleanCID, pJSON,
			); err != nil {
				return err
			}
			if err := applyStateSideEffectsTx(ctx, conn, user.ID, in.Kind, payload, eventTS, nowSec); err != nil {
				return err
			}
			if low {
				var partnerID string
				if err := conn.QueryRowContext(ctx, "SELECT id FROM users WHERE id<>? LIMIT 1", user.ID).Scan(&partnerID); err == nil && partnerID != "" {
					lvl, _ := payload["level"].(int)
					if err := store.InsertNoticeTx(ctx, conn, "peer_battery_low", fmt.Sprintf("TA 的手机电量低了（%d%%）", lvl), "", user.ID, "", partnerID, nowSec); err != nil {
						return err
					}
				}
			}
			rev, err := store.BumpPeerRevisionTx(ctx, conn)
			if err != nil {
				return err
			}
			row, err := store.GetPeerEventTx(ctx, conn, eid)
			if err != nil {
				return err
			}
			resp = map[string]any{
				"ok": true, "created": true, "event": serializePeerEvent(*row), "peer_revision": rev,
			}
			return nil
		}

		// Manual report branch
		presetsList := loadReportPresetsTx(ctx, conn)
		presets := make(map[string]map[string]any, len(presetsList))
		for _, p := range presetsList {
			presets[stringOrEmpty(p["scene"])] = p
		}
		if peerPokeScenes[in.Scene] {
			var recent int
			_ = conn.QueryRowContext(
				ctx,
				"SELECT count(*) FROM peer_events WHERE user=? AND scene=? AND type='manual_report' AND ts>=?",
				user.ID, in.Scene, nowSec-3600,
			).Scan(&recent)
			if recent >= peerPokeLimit {
				return errValidation("这一类每小时最多 6 次，先歇一会儿吧")
			}
		}
		shouldPush := true
		if in.Push != nil {
			shouldPush = *in.Push
		} else if p, ok := presets[in.Scene]; ok {
			if pv, has := p["push"]; has {
				shouldPush = isTruthy(pv)
			}
		}

		if cleanCID != "" {
			if existing, err := getPeerEventByClientIDTx(ctx, conn, user.ID, cleanCID); err != nil {
				return err
			} else if existing != nil {
				resp = map[string]any{
					"ok": true, "created": false, "event": serializePeerEvent(*existing), "peer_revision": nil,
				}
				return nil
			}
		}

		cleanScene := truncateRunes(strings.TrimSpace(in.Scene), 32)
		if cleanScene == "" {
			cleanScene = "custom"
		}
		cleanSummary := truncateRunes(strings.TrimSpace(in.Summary), 120)
		cleanNote := truncateRunes(strings.TrimSpace(in.Note), 500)
		cleanPlace := truncateRunes(strings.TrimSpace(in.PlaceName), 80)
		if cleanSummary == "" {
			if p, ok := presets[cleanScene]; ok && stringOrEmpty(p["summary"]) != "" {
				cleanSummary = stringOrEmpty(p["summary"])
			} else {
				cleanSummary = "发起了一条报备"
			}
		}
		pushedVal := 0
		if shouldPush {
			pushedVal = 1
		}
		eid := store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created,source,scene,note,place_name,client_id)
			 VALUES (?,?,?,?,?,?,?,'manual',?,?,?,?)`,
			eid, user.ID, "manual_report", eventTS, cleanSummary, pushedVal, nowSec,
			cleanScene, cleanNote, cleanPlace, cleanCID,
		); err != nil {
			return err
		}
		rev, err := store.BumpPeerRevisionTx(ctx, conn)
		if err != nil {
			return err
		}
		row, err := store.GetPeerEventTx(ctx, conn, eid)
		if err != nil {
			return err
		}
		evMap := serializePeerEvent(*row)

		var partnerID string
		_ = conn.QueryRowContext(ctx, "SELECT id FROM users WHERE id<>? LIMIT 1", user.ID).Scan(&partnerID)
		if shouldPush && partnerID != "" {
			extra := cleanNote
			if extra == "" {
				extra = cleanPlace
			}
			title := cleanSummary
			if extra != "" {
				title = cleanSummary + " · " + extra
			}
			if peerPokeScenes[in.Scene] {
				title = "TA " + cleanSummary
			}
			title = truncateRunes(title, 120)
			if err := store.InsertNoticeTx(ctx, conn, "peer_report", title, "", user.ID, "", partnerID, nowSec); err != nil {
				return err
			}
		}

		resp = map[string]any{
			"ok": true, "created": true, "event": evMap, "peer_revision": rev,
		}
		return nil
	})
	return resp, err
}

type usageSnapData struct {
	day           string
	snapshotEnd   float64
	screenSec     int
	unlocks       int
	foldedCount   int
	screenWindows [][]float64
	hourly        []int
	apps          []map[string]any
	sessions      []map[string]any
}

func clampNonNegInt(v any, capVal float64) int {
	f, ok := strictFiniteFloat(v)
	if !ok {
		return 0
	}
	if f < 0 {
		return 0
	}
	if f > capVal {
		return int(capVal)
	}
	return int(f)
}

func validateUsageSnapshot(payload map[string]any) (*usageSnapData, error) {
	day := strings.TrimSpace(stringOrEmpty(payload["day"]))
	parsedDay, perr := time.Parse("2006-01-02", day)
	if perr != nil || parsedDay.Format("2006-01-02") != day {
		return nil, errValidation("day 格式必须是 YYYY-MM-DD")
	}
	snapEnd, okSE := strictFiniteFloat(payload["snapshot_end"])
	if !okSE || snapEnd <= 0 {
		return nil, errValidation("snapshot_end 必须是正数")
	}
	screenSec := clampNonNegInt(payload["screen_sec"], 86400)
	unlocks := clampNonNegInt(payload["unlocks"], 100000)
	foldedCount := clampNonNegInt(payload["folded_count"], 100000)

	windows := make([][]float64, 0)
	if rw, has := payload["screen_windows"]; has && rw != nil {
		arr, ok := rw.([]any)
		if !ok {
			return nil, errValidation("screen_windows 必须是数组")
		}
		for _, w := range arr {
			pair, ok := w.([]any)
			if !ok || len(pair) != 2 {
				return nil, errValidation("screen_windows 元素必须是 [start, end]")
			}
			s0, ok0 := strictFiniteFloat(pair[0])
			e0, ok1 := strictFiniteFloat(pair[1])
			if !ok0 || !ok1 {
				return nil, errValidation("screen_windows 坐标必须是数字")
			}
			if e0 > s0 {
				windows = append(windows, []float64{s0, e0})
			}
		}
	}

	var hourly []int
	if rh, ok := payload["hourly"].([]any); ok && len(rh) == 24 {
		hourly = make([]int, 24)
		for i, x := range rh {
			hourly[i] = clampNonNegInt(x, 3600)
		}
	}

	rawAppsAny := payload["apps"]
	if rawAppsAny == nil {
		rawAppsAny = payload["top_apps"]
	}
	apps := make([]map[string]any, 0)
	if rawAppsAny != nil {
		arr, ok := rawAppsAny.([]any)
		if !ok {
			return nil, errValidation("apps 必须是数组")
		}
		type appKey struct {
			app, pkg string
			masked   bool
		}
		agg := make(map[appKey]int)
		for _, it := range arr {
			m, ok := it.(map[string]any)
			if !ok || m == nil {
				continue
			}
			masked := m["masked"] == true
			pkg := truncateRunes(strings.TrimSpace(stringOrEmpty(m["pkg"])), 128)
			app := truncateRunes(strings.TrimSpace(stringOrEmpty(m["app"])), 64)
			if masked {
				if pkg != "" && pkg != peerMaskedPkg {
					return nil, errValidation("已脱敏的事件不许携带真实包名")
				}
				pkg = peerMaskedPkg
				app = peerMaskedName
			}
			sec := clampNonNegInt(m["sec"], 86400)
			if app == "" || sec <= 0 {
				continue
			}
			k := appKey{app: app, pkg: pkg, masked: masked}
			agg[k] += sec
		}
		type kv struct {
			k   appKey
			sec int
		}
		sorted := make([]kv, 0, len(agg))
		for k, sec := range agg {
			sorted = append(sorted, kv{k: k, sec: sec})
		}
		sort.Slice(sorted, func(i, j int) bool {
			if sorted[i].sec != sorted[j].sec {
				return sorted[i].sec > sorted[j].sec
			}
			return sorted[i].k.app < sorted[j].k.app
		})
		if len(sorted) > 50 {
			sorted = sorted[:50]
		}
		for _, item := range sorted {
			apps = append(apps, map[string]any{
				"pkg":    item.k.pkg,
				"app":    item.k.app,
				"sec":    item.sec,
				"masked": item.k.masked,
			})
		}
	}

	sessions := make([]map[string]any, 0)
	if rs, has := payload["sessions"]; has && rs != nil {
		arr, ok := rs.([]any)
		if !ok {
			return nil, errValidation("sessions 必须是数组")
		}
		for _, it := range arr {
			m, ok := it.(map[string]any)
			if !ok || m == nil {
				continue
			}
			masked := m["masked"] == true
			pkg := truncateRunes(strings.TrimSpace(stringOrEmpty(m["pkg"])), 128)
			app := truncateRunes(strings.TrimSpace(stringOrEmpty(m["app"])), 64)
			if masked {
				if pkg != "" && pkg != peerMaskedPkg {
					return nil, errValidation("已脱敏的事件不许携带真实包名")
				}
				pkg = peerMaskedPkg
				app = peerMaskedName
			}
			s0, ok0 := strictFiniteFloat(m["start"])
			e0, ok1 := strictFiniteFloat(m["end"])
			if !ok0 || !ok1 {
				return nil, errValidation("session start/end 必须是数字")
			}
			if e0 < s0 {
				return nil, errValidation("end 不能早于 start")
			}
			if e0 == s0 {
				continue
			}
			durF, okD := strictFiniteFloat(m["dur"])
			if !okD {
				durF = e0 - s0
			}
			durInt := int(math.RoundToEven(durF))
			if durInt < 1 {
				durInt = 1
			}
			if durInt > 86400 {
				durInt = 86400
			}
			if app == "" {
				app = "某个应用"
			}
			if pkg == "" {
				pkg = app
			}
			sessions = append(sessions, map[string]any{
				"pkg":    pkg,
				"app":    app,
				"start":  s0,
				"end":    e0,
				"dur":    durInt,
				"masked": masked,
			})
		}
	}

	return &usageSnapData{
		day:           day,
		snapshotEnd:   snapEnd,
		screenSec:     screenSec,
		unlocks:       unlocks,
		foldedCount:   foldedCount,
		screenWindows: windows,
		hourly:        hourly,
		apps:          apps,
		sessions:      sessions,
	}, nil
}

// PostPeerUsageSnapshot implements POST /api/peer/usage-snapshot.
func (s *Service) PostPeerUsageSnapshot(ctx context.Context, user store.UserRow, raw map[string]any, nowSec float64) (bool, any, error) {
	var updated bool
	var revAny any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		sw, pol := peerSettingsTx(ctx, conn, user.ID)
		if !sw["events"] {
			return errValidation("报备事件共享已关闭")
		}
		// Copy and fallback apps from top_apps when empty.
		cp := make(map[string]any, len(raw))
		for k, v := range raw {
			cp[k] = v
		}
		if appsArr, _ := cp["apps"].([]any); len(appsArr) == 0 && cp["top_apps"] != nil {
			cp["apps"] = cp["top_apps"]
		}
		snap, err := validateUsageSnapshot(cp)
		if err != nil {
			return err
		}
		halt := peerHaltState(pol, nowSec)
		if isTruthy(halt["halted"]) {
			if halt["reason"] == "off" {
				return errValidation("报备已关闭")
			}
			return errValidation("报备已暂停")
		}
		if pol["usage_level"] == "off" {
			return errValidation("手机使用共享已关闭")
		}

		apps := snap.apps
		sessions := snap.sessions
		folded := snap.foldedCount
		if pol["app_level"] == "off" || pol["usage_level"] == "screen_only" {
			apps = []map[string]any{}
			sessions = []map[string]any{}
			folded = 0
		}

		var existingEnd float64
		if err := conn.QueryRowContext(
			ctx,
			"SELECT snapshot_end FROM peer_usage_snapshots WHERE user=? AND day=?",
			user.ID, snap.day,
		).Scan(&existingEnd); err == nil && existingEnd > snap.snapshotEnd {
			updated = false
			revAny = nil
			return nil
		}

		hourly := snap.hourly
		if hourly == nil {
			parsedDay, _ := time.Parse("2006-01-02", snap.day)
			loc := spaceLocTx(ctx, conn)
			start := float64(time.Date(parsedDay.Year(), parsedDay.Month(), parsedDay.Day(), 0, 0, 0, 0, loc).Unix())
			ivs := make([]aggInterval, 0, len(snap.screenWindows))
			for _, w := range snap.screenWindows {
				a := math.Max(start, w[0])
				b := math.Min(start+86400.0, w[1])
				if b > a {
					ivs = append(ivs, aggInterval{s: a, e: b})
				}
			}
			hourly = hourlyFromWindows(ivs, start)
		}

		topDailySlice := make([]map[string]any, 0, len(apps))
		for i, a := range apps {
			if i >= 50 {
				break
			}
			topDailySlice = append(topDailySlice, map[string]any{"app": a["app"], "sec": a["sec"]})
		}

		hourlyJSON, _ := marshalCompactNoEscape(hourly)
		appsJSON, _ := marshalCompactNoEscape(apps)
		sessionsJSON, _ := marshalCompactNoEscape(sessions)
		winJSON, _ := marshalCompactNoEscape(snap.screenWindows)
		topDailyJSON, _ := marshalCompactNoEscape(topDailySlice)

		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO peer_usage_snapshots(
				user, day, snapshot_end, screen_sec, unlocks,
				hourly_json, top_apps_json, sessions_json, screen_windows_json,
				folded_count, updated
			 ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			 ON CONFLICT(user, day) DO UPDATE SET
				snapshot_end=excluded.snapshot_end,
				screen_sec=excluded.screen_sec,
				unlocks=excluded.unlocks,
				hourly_json=excluded.hourly_json,
				top_apps_json=excluded.top_apps_json,
				sessions_json=excluded.sessions_json,
				screen_windows_json=excluded.screen_windows_json,
				folded_count=excluded.folded_count,
				updated=excluded.updated`,
			user.ID, snap.day, snap.snapshotEnd, snap.screenSec, snap.unlocks,
			hourlyJSON, appsJSON, sessionsJSON, winJSON, folded, nowSec,
		); err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO peer_usage_daily(user, day, screen_sec, unlocks, top_apps, updated)
			 VALUES (?, ?, ?, ?, ?, ?)
			 ON CONFLICT(user, day) DO UPDATE SET
				screen_sec=excluded.screen_sec,
				unlocks=MAX(peer_usage_daily.unlocks, excluded.unlocks),
				top_apps=excluded.top_apps,
				updated=excluded.updated`,
			user.ID, snap.day, snap.screenSec, snap.unlocks, topDailyJSON, nowSec,
		); err != nil {
			return err
		}
		rev, err := store.BumpPeerRevisionTx(ctx, conn)
		if err != nil {
			return err
		}
		updated = true
		revAny = rev
		return nil
	})
	return updated, revAny, err
}
