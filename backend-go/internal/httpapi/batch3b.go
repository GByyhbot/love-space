package httpapi

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func readJSONMap(r *http.Request) (map[string]any, error) {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		return nil, errJSONInvalid
	}
	return m, nil
}

var errJSONInvalid = errors.New("invalid json")

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.Logout(r.Context(), sessionToken(r)); err != nil {
		s.writeServiceError(w, err)
		return
	}
	http.SetCookie(w, &http.Cookie{
		Name:   "love_session",
		Value:  "",
		Path:   "/",
		MaxAge: -1,
	})
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleCreateInvite(w http.ResponseWriter, r *http.Request) {
	token, expiresIn, err := s.svc.CreateInvite(r.Context(), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"token": token, "expires_in": expiresIn})
}

func (s *Server) handleDeleteImport(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.DeleteImport(r.Context(), chi.URLParam(r, "iid")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDeleteChannel(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.DeleteChannel(r.Context(), currentUser(r), chi.URLParam(r, "cid")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleRetryDelivery(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RetryDelivery(r.Context(), currentUser(r), chi.URLParam(r, "did"), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleWebPushUnsubscribe(w http.ResponseWriter, r *http.Request) {
	m, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	epRaw, exists := m["endpoint"]
	if !exists || epRaw == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "endpoint"}, Type: "missing", Msg: "该字段为必填项"}})
		return
	}
	ep, ok := epRaw.(string)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "endpoint"}, Type: "string_type", Msg: "该字段必须是文本"}})
		return
	}
	epLen := len([]rune(ep))
	if epLen < 1 || epLen > 4096 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "endpoint"}, Type: "string_length", Msg: "推送地址长度不正确"}})
		return
	}
	devices, err := s.svc.UnsubscribeWebPush(r.Context(), currentUser(r), ep)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "devices": devices})
}

func (s *Server) handlePutPeerCollectorState(w http.ResponseWriter, r *http.Request) {
	m, err := readJSONMap(r)
	if err != nil {
		writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "expected 必须为布尔值"})
		return
	}
	exp, isBool := m["expected"].(bool)
	if !isBool {
		writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "expected 必须为布尔值"})
		return
	}
	var modePtr *string
	if mv, has := m["sampling_mode"]; has && mv != nil {
		ms, ok := mv.(string)
		if !ok || (ms != "point" && ms != "continuous") {
			writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "sampling_mode 必须为 point 或 continuous"})
			return
		}
		modePtr = &ms
	}
	var ivPtr *int
	if ivRaw, has := m["sample_interval_min"]; has && ivRaw != nil {
		ivf, ok := ivRaw.(float64)
		if !ok || (ivf != 30 && ivf != 60) {
			writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "sample_interval_min 仅支持 30 或 60"})
			return
		}
		iv := int(ivf)
		ivPtr = &iv
	}
	resp, err := s.svc.SavePeerCollectorState(r.Context(), currentUser(r), exp, ivPtr, modePtr, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePutPeerReportPresets(w http.ResponseWriter, r *http.Request) {
	m, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	rawList, ok := m["presets"].([]any)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "presets"}, Type: "list_type", Msg: "presets 必须是列表"}})
		return
	}
	presets := make([]map[string]any, 0, len(rawList))
	for _, it := range rawList {
		obj, ok := it.(map[string]any)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "presets"}, Type: "dict_type", Msg: "presets 元素必须是对象"}})
			return
		}
		presets = append(presets, obj)
	}
	saved, rev, err := s.svc.SavePeerReportPresets(r.Context(), presets)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "presets": saved, "peer_revision": rev})
}

func (s *Server) handlePeerSOS(w http.ResponseWriter, r *http.Request) {
	eid, err := s.svc.TriggerPeerSOS(r.Context(), currentUser(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": eid})
}

func (s *Server) handleAckPeerEvent(w http.ResponseWriter, r *http.Request) {
	m, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	emoji := "❤️"
	if ev, has := m["emoji"]; has && ev != nil {
		es, ok := ev.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "emoji"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		if len([]rune(es)) > 8 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "emoji"}, Type: "string_too_long", Msg: "表情最多 8 个字符"}})
			return
		}
		emoji = es
	}
	eventMap, rev, err := s.svc.AckPeerEvent(r.Context(), currentUser(r), chi.URLParam(r, "event_id"), emoji, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "event": eventMap, "peer_revision": rev})
}
