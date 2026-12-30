package service

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	peerPolicyEvent    = "policy.change"
	peerSensitiveMax   = 200
	peerMaskedAppLabel = "其他应用"
)

var (
	peerShareKeys    = []string{"location", "track", "events", "usage"}
	peerPolicyLevels = map[string]map[string]bool{
		"location_level": {"exact": true, "street": true, "off": true},
		"usage_level":    {"full": true, "screen_only": true, "off": true},
		"app_level":      {"stream": true, "top5": true, "off": true},
		"network_level":  {"ssid": true, "type_only": true, "off": true},
	}
	defaultReportPresets = []map[string]any{
		{"scene": "depart", "label": "出门啦", "emoji": "🚶", "summary": "准备出门啦", "push": true},
		{"scene": "arrive_home", "label": "到家了", "emoji": "🏠", "summary": "平安到家啦", "push": true},
		{"scene": "meal", "label": "吃饭中", "emoji": "🍚", "summary": "正在干饭", "push": false},
		{"scene": "busy", "label": "忙碌中", "emoji": "💻", "summary": "在忙，晚点回你", "push": false},
		{"scene": "sleep", "label": "准备睡了", "emoji": "🌙", "summary": "准备睡觉啦，晚安", "push": true},
		{"scene": "miss", "label": "想你了", "emoji": "💗", "summary": "突然好想你", "push": true},
	}
)

func defaultPeerPolicy() map[string]any {
	return map[string]any{
		"global_off":     false,
		"paused_until":   nil,
		"location_level": "exact",
		"usage_level":    "full",
		"app_level":      "stream",
		"network_level":  "ssid",
		"battery":        true,
		"battery_alert":  true,
		"sensitive_pkgs": []string{},
		"fold_short":     true,
	}
}

func normalizePeerPolicy(raw any) map[string]any {
	p := defaultPeerPolicy()
	m, ok := raw.(map[string]any)
	if !ok || m == nil {
		return p
	}
	p["global_off"] = isTruthy(m["global_off"])
	if until, ok := m["paused_until"]; ok && until != nil {
		if _, isBool := until.(bool); !isBool {
			if f, err := toFiniteFloat(until); err == nil && f > 0 {
				p["paused_until"] = f
			}
		}
	}
	for key, allowed := range peerPolicyLevels {
		if sv, ok := m[key].(string); ok && allowed[sv] {
			p[key] = sv
		}
	}
	for _, key := range []string{"battery", "battery_alert", "fold_short"} {
		if bv, ok := m[key].(bool); ok {
			p[key] = bv
		}
	}
	if pkgs, ok := m["sensitive_pkgs"].([]any); ok {
		seen := make(map[string]bool)
		out := make([]string, 0)
		for _, item := range pkgs {
			name := ""
			if item != nil {
				name = strings.TrimSpace(fmt.Sprint(item))
			}
			r := []rune(name)
			if len(r) > 128 {
				name = string(r[:128])
			}
			if name != "" && !seen[name] {
				seen[name] = true
				out = append(out, name)
				if len(out) >= peerSensitiveMax {
					break
				}
			}
		}
		p["sensitive_pkgs"] = out
	}
	return p
}

func peerPolicyFromSwitches(sw map[string]bool) map[string]any {
	p := defaultPeerPolicy()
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

func (s *Service) rawPeerSettings(ctx context.Context, userID string) (map[string]any, error) {
	raw, ok, err := s.store.GetAppStateRaw(ctx, "peer_settings:"+userID)
	if err != nil || !ok || raw == "" {
		return map[string]any{}, err
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(raw), &m); err != nil || m == nil {
		return map[string]any{}, nil
	}
	return m, nil
}

func extractPeerSwitches(saved map[string]any) map[string]bool {
	out := make(map[string]bool, len(peerShareKeys))
	for _, k := range peerShareKeys {
		v, exists := saved[k]
		if !exists {
			out[k] = true
		} else {
			out[k] = isTruthy(v)
		}
	}
	return out
}

func extractPeerPolicy(saved map[string]any) map[string]any {
	if pol, ok := saved["policy"].(map[string]any); ok {
		return normalizePeerPolicy(pol)
	}
	return peerPolicyFromSwitches(extractPeerSwitches(saved))
}

func peerHaltState(policy map[string]any, nowSec float64) map[string]any {
	if isTruthy(policy["global_off"]) {
		return map[string]any{"halted": true, "reason": "off", "until": nil}
	}
	if until, ok := policy["paused_until"].(float64); ok && until > nowSec {
		return map[string]any{"halted": true, "reason": "paused", "until": model.JSONFloat(until)}
	}
	return map[string]any{"halted": false, "reason": "", "until": nil}
}

func durationZH(sec int) string {
	if sec < 60 {
		return "不足 1 分钟"
	}
	m := sec / 60
	if m < 60 {
		return fmt.Sprintf("%d 分钟", m)
	}
	if m%60 != 0 {
		return fmt.Sprintf("%d 小时 %d 分钟", m/60, m%60)
	}
	return fmt.Sprintf("%d 小时", m/60)
}

func peerStateSummary(kind string, payload map[string]any) string {
	switch kind {
	case "state.battery":
		lvl, hasLvl := payload["level"]
		if !hasLvl || lvl == nil {
			return "电量发生变化"
		}
		li, err := toInt(lvl)
		if err != nil {
			return "电量发生变化"
		}
		base := fmt.Sprintf("电量 %d%%", li)
		if isTruthy(payload["charging"]) {
			base += "，充电中"
		}
		if isTruthy(payload["low"]) {
			return base + "（电量偏低）"
		}
		return base
	case "state.net":
		net, _ := payload["net"].(string)
		ssid, _ := payload["ssid"].(string)
		switch net {
		case "wifi":
			if ssid != "" {
				return "连上 Wi-Fi（" + ssid + "）"
			}
			return "连上 Wi-Fi"
		case "cell":
			return "切到移动数据"
		case "none":
			return "断开网络"
		default:
			return "网络发生变化"
		}
	case "state.unlock":
		if n, has := payload["count"]; has && n != nil {
			if ni, err := toInt(n); err == nil {
				return fmt.Sprintf("解锁 %d 次", ni)
			}
		}
		return "有解锁"
	case "state.screen":
		if secV, has := payload["session_sec"]; has && secV != nil {
			if sec, err := toInt(secV); err == nil {
				if sec < 60 {
					return "亮屏不足 1 分钟"
				}
				m := sec / 60
				if m < 60 {
					return fmt.Sprintf("亮屏 %d 分钟", m)
				}
				if m%60 != 0 {
					return fmt.Sprintf("亮屏 %d 小时 %d 分钟", m/60, m%60)
				}
				return fmt.Sprintf("亮屏 %d 小时", m/60)
			}
		}
		return "亮屏"
	case "usage.session":
		app := strings.TrimSpace(stringOrEmpty(payload["app"]))
		if app == "" {
			if isTruthy(payload["masked"]) {
				app = peerMaskedAppLabel
			} else {
				app = "某个应用"
			}
		}
		if durV, has := payload["dur"]; has && durV != nil {
			if _, isBool := durV.(bool); !isBool {
				if df, err := toFiniteFloat(durV); err == nil {
					return app + " " + durationZH(int(df))
				}
			}
		}
		return "使用了" + app
	case "usage.now":
		app := strings.TrimSpace(stringOrEmpty(payload["app"]))
		if app == "" {
			if isTruthy(payload["masked"]) {
				app = peerMaskedAppLabel
			} else {
				app = "某个应用"
			}
		}
		return "正在使用" + app
	case peerPolicyEvent:
		return "调整了报备共享设置"
	}
	return ""
}

func peerEventVisible(etype string, policy map[string]any) bool {
	if etype == peerPolicyEvent {
		return true
	}
	if etype == "state.net" {
		lv, _ := policy["network_level"].(string)
		return lv != "off"
	}
	if etype == "state.battery" {
		b, ok := policy["battery"].(bool)
		return !ok || b
	}
	if etype == "state.screen" || etype == "state.unlock" {
		lv, _ := policy["usage_level"].(string)
		return lv != "off"
	}
	if strings.HasPrefix(etype, "usage.") {
		return false
	}
	return true
}

func serializePeerEvent(r store.PeerEventRow) map[string]any {
	payload := map[string]any{}
	if r.Payload.Valid && strings.TrimSpace(r.Payload.String) != "" {
		var m map[string]any
		if json.Unmarshal([]byte(r.Payload.String), &m) == nil && m != nil {
			payload = m
		}
	}
	summary := ""
	if r.Summary.Valid {
		summary = r.Summary.String
	}
	if summary == "" && strings.HasPrefix(r.Type, "state.") {
		summary = peerStateSummary(r.Type, payload)
	}
	created := r.TS
	if r.Created.Valid {
		created = r.Created.Float64
	}
	source := "auto"
	if r.Source.Valid && r.Source.String != "" {
		source = r.Source.String
	}
	var ack any
	if r.AckAt.Valid {
		ack = map[string]any{
			"by":    r.AckBy.String,
			"emoji": r.AckEmoji.String,
			"at":    model.JSONFloat(r.AckAt.Float64),
		}
	}
	return map[string]any{
		"id":         r.ID,
		"user":       r.User,
		"type":       r.Type,
		"ts":         model.JSONFloat(r.TS),
		"summary":    summary,
		"pushed":     r.Pushed,
		"created":    model.JSONFloat(created),
		"source":     source,
		"scene":      r.Scene.String,
		"note":       r.Note.String,
		"place_name": r.PlaceName.String,
		"client_id":  r.ClientID.String,
		"payload":    payload,
		"ack":        ack,
	}
}

func trimPeerEvent(item map[string]any, policy map[string]any) map[string]any {
	etype, _ := item["type"].(string)
	if !peerEventVisible(etype, policy) {
		return nil
	}
	out := make(map[string]any, len(item))
	for k, v := range item {
		out[k] = v
	}
	if etype == "state.net" {
		lv, _ := policy["network_level"].(string)
		if lv == "" {
			lv = "ssid"
		}
		origPayload, _ := out["payload"].(map[string]any)
		cpPayload := make(map[string]any, len(origPayload))
		for k, v := range origPayload {
			cpPayload[k] = v
		}
		if lv == "type_only" {
			cpPayload["ssid"] = ""
		}
		out["payload"] = cpPayload
		out["summary"] = peerStateSummary("state.net", cpPayload)
	}
	if etype == "state.battery" {
		if b, ok := policy["battery"].(bool); ok && !b {
			return nil
		}
	}
	return out
}

// GetPeerSettings implements GET /api/peer/settings.
func (s *Service) GetPeerSettings(ctx context.Context, user store.UserRow) (map[string]any, error) {
	saved, err := s.rawPeerSettings(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	sw := extractPeerSwitches(saved)
	return map[string]any{
		"location": sw["location"],
		"track":    sw["track"],
		"events":   sw["events"],
		"usage":    sw["usage"],
		"policy":   extractPeerPolicy(saved),
	}, nil
}

// GetPeerHome implements GET /api/peer/home.
func (s *Service) GetPeerHome(ctx context.Context, user store.UserRow) (map[string]any, error) {
	raw, ok, err := s.store.GetAppStateRaw(ctx, "peer_home:"+user.ID)
	if err != nil {
		return nil, err
	}
	if !ok || strings.TrimSpace(raw) == "" {
		return map[string]any{"enabled": false}, nil
	}
	var v any
	if err := json.Unmarshal([]byte(raw), &v); err != nil {
		return map[string]any{"enabled": false}, nil
	}
	return map[string]any{"enabled": v != nil}, nil
}

// GetPeerCollectorState implements GET /api/peer/collector-state.
func (s *Service) GetPeerCollectorState(ctx context.Context, user store.UserRow) (map[string]any, error) {
	raw, ok, err := s.store.GetAppStateRaw(ctx, "peer_collector_expected:"+user.ID)
	if err != nil {
		return nil, err
	}
	if !ok || strings.TrimSpace(raw) == "" {
		return map[string]any{"expected": nil, "updated_at": nil}, nil
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(raw), &m); err != nil || m == nil {
		return map[string]any{"expected": nil, "updated_at": nil}, nil
	}
	exp, isBool := m["expected"].(bool)
	if !isBool {
		return map[string]any{"expected": nil, "updated_at": nil}, nil
	}
	interval := 30
	if iv, err := toInt(m["sample_interval_min"]); err == nil && iv == 60 {
		interval = 60
	}
	mode := "point"
	if sm, _ := m["sampling_mode"].(string); sm == "continuous" {
		mode = "continuous"
	}
	updatedAt := 0.0
	if uv, has := m["updated_at"]; has && uv != nil {
		if _, isB := uv.(bool); !isB {
			if f, err := toFiniteFloat(uv); err == nil {
				updatedAt = f
			}
		}
	}
	return map[string]any{
		"expected":            exp,
		"sample_interval_min": interval,
		"sampling_mode":       mode,
		"updated_at":          model.JSONFloat(updatedAt),
	}, nil
}

// GetPeerPolicyAudit implements GET /api/peer/policy-audit.
func (s *Service) GetPeerPolicyAudit(ctx context.Context, user store.UserRow, limit int) (map[string]any, error) {
	if limit == 0 {
		limit = 100
	}
	if limit < 1 {
		limit = 1
	} else if limit > 200 {
		limit = 200
	}
	pid, err := s.store.FindPeerPartnerID(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	rows, err := s.store.ListPeerPolicyAudit(ctx, limit)
	if err != nil {
		return nil, err
	}
	items := make([]map[string]any, 0, len(rows))
	for _, r := range rows {
		items = append(items, map[string]any{
			"id":     r.ID,
			"user":   r.User,
			"ts":     model.JSONFloat(r.TS),
			"action": r.Action,
			"detail": r.Detail,
			"mine":   r.User == user.ID,
		})
	}
	return map[string]any{
		"items":   items,
		"peer_id": pid,
	}, nil
}

// GetPeerEvents implements GET /api/peer/events.
func (s *Service) GetPeerEvents(ctx context.Context, user store.UserRow, dateParam string, now time.Time) (map[string]any, error) {
	space, err := s.loadSpaceMap(ctx)
	if err != nil {
		return nil, err
	}
	loc := resolveSpaceLocation(space)
	day := dateParam
	if day == "" {
		day = now.In(loc).Format("2006-01-02")
	}
	dayParsed, perr := time.Parse("2006-01-02", day)
	if perr != nil || dayParsed.Format("2006-01-02") != day {
		return nil, errValidation("日期格式应为 YYYY-MM-DD")
	}
	start := float64(time.Date(dayParsed.Year(), dayParsed.Month(), dayParsed.Day(), 0, 0, 0, 0, loc).Unix())
	end := start + 86400

	mineSaved, err := s.rawPeerSettings(ctx, user.ID)
	if err != nil {
		return nil, err
	}
	mineOn := extractPeerSwitches(mineSaved)["events"]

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
	halt := peerHaltState(peerPolicy, float64(now.UnixNano())/1e9)
	halted := isTruthy(halt["halted"])

	mineOut := make([]map[string]any, 0)
	if mineOn {
		rows, err := s.store.ListPeerEventsRange(ctx, user.ID, start, end)
		if err != nil {
			return nil, err
		}
		for _, r := range rows {
			item := serializePeerEvent(r)
			item["mine"] = true
			mineOut = append(mineOut, item)
		}
	}

	peerOut := make([]map[string]any, 0)
	if theirsOn && !halted && pid != "" {
		rows, err := s.store.ListPeerEventsRange(ctx, pid, start, end)
		if err != nil {
			return nil, err
		}
		for _, r := range rows {
			trimmed := trimPeerEvent(serializePeerEvent(r), peerPolicy)
			if trimmed != nil {
				peerOut = append(peerOut, trimmed)
			}
		}
	}

	return map[string]any{
		"date": day,
		"mine": mineOut,
		"peer": map[string]any{
			"closed_off": (!theirsOn) || halted,
			"halted":     halt,
			"events":     peerOut,
		},
	}, nil
}

// GetPeerReportPresets implements GET /api/peer/report-presets.
func (s *Service) GetPeerReportPresets(ctx context.Context) (map[string]any, error) {
	raw, ok, err := s.store.GetAppStateRaw(ctx, "peer_report_presets")
	if err != nil {
		return nil, err
	}
	if !ok || strings.TrimSpace(raw) == "" {
		return map[string]any{"presets": defaultReportPresets}, nil
	}
	var items []any
	if err := json.Unmarshal([]byte(raw), &items); err != nil || len(items) == 0 {
		return map[string]any{"presets": defaultReportPresets}, nil
	}
	return map[string]any{"presets": items}, nil
}
