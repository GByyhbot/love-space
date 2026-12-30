package httpapi

import (
	"encoding/json"
	"io"
	"math"
	"net/http"
	"strconv"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handlePutSpace(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	nameRaw, hasName := body["name"]
	name, ok := nameRaw.(string)
	if !hasName || nameRaw == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "missing", Msg: "该字段为必填项"}})
		return
	}
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_type", Msg: "该字段必须是文本"}})
		return
	}
	nameLen := len([]rune(name))
	if nameLen < 1 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_too_short", Msg: "名称不能为空"}})
		return
	}
	if nameLen > 60 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_too_long", Msg: "名称过长"}})
		return
	}

	in := service.SpaceUpdateInput{
		Name:     name,
		Theme:    "rose",
		Motion:   true,
		Timezone: "Asia/Shanghai",
	}
	if v, has := body["since"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "since"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.Since = sv
	}
	if v, has := body["cover"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "cover"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.Cover = sv
	}
	if v, has := body["cover_pos"]; has && v != nil {
		dm, ok := v.(map[string]any)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "cover_pos"}, Type: "dict_type", Msg: "该字段必须是对象"}})
			return
		}
		in.CoverPos = dm
		in.HasCoverPos = true
	}
	if v, has := body["theme"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "theme"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.Theme = sv
	}
	if v, has := body["custom_color"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > 7 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "custom_color"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.CustomColor = sv
	}
	if v, has := body["motion"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "motion"}, Type: "bool_parsing", Msg: "该字段取值不正确"}})
			return
		}
		in.Motion = bv
	}
	if v, has := body["timezone"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "timezone"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.Timezone = sv
	}

	optStr := func(key string, maxLen int) (*string, bool) {
		v, has := body[key]
		if !has || v == nil {
			return nil, true
		}
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > maxLen {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", key}, Type: "string_too_long", Msg: "字段过长"}})
			return nil, false
		}
		return &sv, true
	}
	var okField bool
	if in.ChatBG, okField = optStr("chat_bg", 20); !okField {
		return
	}
	if in.ChatBGMedia, okField = optStr("chat_bg_media", 64); !okField {
		return
	}
	if in.ChatBGTarget, okField = optStr("chat_bg_target", 64); !okField {
		return
	}
	if in.ChatBubble, okField = optStr("chat_bubble", 80); !okField {
		return
	}
	if in.ChatBubbleFg, okField = optStr("chat_bubble_fg", 8); !okField {
		return
	}
	if v, has := body["chat_bg_dim"]; has && v != nil {
		f, ok := v.(float64)
		if !ok || math.Trunc(f) != f {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "chat_bg_dim"}, Type: "int_parsing", Msg: "该字段必须是数字"}})
			return
		}
		iv := int(f)
		in.ChatBGDim = &iv
	}
	if v, has := body["chat_bg_users"]; has && v != nil {
		dm, ok := v.(map[string]any)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "chat_bg_users"}, Type: "dict_type", Msg: "该字段必须是对象"}})
			return
		}
		for k, entry := range dm {
			if _, isMap := entry.(map[string]any); !isMap {
				writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "chat_bg_users", k}, Type: "dict_type", Msg: "该字段必须是对象"}})
				return
			}
		}
		in.ChatBGUsers = dm
		in.HasChatBGUsers = true
	}
	if v, has := body["chat_bubble_swap"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "chat_bubble_swap"}, Type: "bool_parsing", Msg: "该字段取值不正确"}})
			return
		}
		in.ChatBubbleSwap = &bv
	}

	if err := s.svc.PutSpace(r.Context(), currentUser(r), in); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handlePutPoseAIHistory(w http.ResponseWriter, r *http.Request) {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 4<<20))
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	itemsRaw, has := m["items"]
	if !has || itemsRaw == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "items"}, Type: "missing", Msg: "该字段为必填项"}})
		return
	}
	items, ok := itemsRaw.([]any)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "items"}, Type: "list_type", Msg: "该字段必须是列表"}})
		return
	}
	resp, err := s.svc.PutPoseAIHistory(r.Context(), currentUser(r), items, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDeleteRecord(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.DeleteRecord(r.Context(), currentUser(r), chi.URLParam(r, "rid"), nil, s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDeleteTripRevision(w http.ResponseWriter, r *http.Request) {
	revStr := chi.URLParam(r, "revision")
	rev, err := strconv.Atoi(revStr)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"path", "revision"}, Type: "int_parsing", Msg: "该字段必须是数字"}})
		return
	}
	if err := s.svc.DeleteRecord(r.Context(), currentUser(r), chi.URLParam(r, "rid"), &rev, s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleRestoreRecord(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RestoreRecord(r.Context(), currentUser(r), chi.URLParam(r, "rid"), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handlePurgeRecord(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.PurgeRecord(r.Context(), currentUser(r), chi.URLParam(r, "rid")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
