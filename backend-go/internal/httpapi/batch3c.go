package httpapi

import (
	"net/http"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handlePutPoseAIConfig(w http.ResponseWriter, r *http.Request) {
	m, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	cfgMap, ok := m["config"].(map[string]any)
	if !ok || cfgMap == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "config"}, Type: "dict_type", Msg: "config 必须是对象"}})
		return
	}
	saved, unchanged, err := s.svc.SavePoseAIConfig(r.Context(), cfgMap, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	resp := map[string]any{"ok": true, "saved": saved}
	if unchanged {
		resp["unchanged"] = true
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePutWebPushSubscription(w http.ResponseWriter, r *http.Request) {
	m, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	ep, ok := m["endpoint"].(string)
	if !ok || len([]rune(ep)) < 1 || len([]rune(ep)) > 4096 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "endpoint"}, Type: "string_length", Msg: "推送地址长度不正确"}})
		return
	}
	keysAny, ok := m["keys"].(map[string]any)
	if !ok || keysAny == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "keys"}, Type: "dict_type", Msg: "keys 必须是对象"}})
		return
	}
	keys := make(map[string]string, len(keysAny))
	for k, v := range keysAny {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "keys", k}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		keys[k] = sv
	}
	devices, err := s.svc.SaveWebPushSubscription(r.Context(), currentUser(r), ep, keys, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "devices": devices})
}

func (s *Server) handlePutPeerPlaces(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	state, err := s.svc.ChangePeerPlaces(r.Context(), currentUser(r), body, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, state)
}

func (s *Server) handlePutPeerHome(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "请确认到家提醒设置"})
		return
	}
	enabled, isBool := body["enabled"].(bool)
	if !isBool {
		writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "请确认到家提醒设置"})
		return
	}
	if err := s.svc.SetPeerHome(r.Context(), currentUser(r), enabled, s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"enabled": enabled})
}

func (s *Server) handlePostPeerEvents(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	var events []any
	if evRaw, has := body["events"]; has && evRaw != nil {
		arr, ok := evRaw.([]any)
		if !ok {
			writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "事件一次最多 100 条"})
			return
		}
		events = arr
	}
	accepted, err := s.svc.PostPeerEvents(r.Context(), currentUser(r), events, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "accepted": accepted})
}

func (s *Server) handlePostPeerLocation(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	var points []any
	if ptRaw, has := body["points"]; has && ptRaw != nil {
		arr, ok := ptRaw.([]any)
		if !ok {
			writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "轨迹点一次最多 50 条"})
			return
		}
		points = arr
	}
	var latest map[string]any
	if lm, ok := body["latest"].(map[string]any); ok {
		latest = lm
	}
	accepted, err := s.svc.PostPeerLocation(r.Context(), currentUser(r), points, latest, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "accepted": accepted})
}
