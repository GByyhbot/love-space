package httpapi

import (
	"math"
	"net/http"
	"strings"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handlePutProfile(w http.ResponseWriter, r *http.Request) {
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
	nLen := len([]rune(name))
	if nLen < 1 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_too_short", Msg: "昵称不能为空"}})
		return
	}
	if nLen > 30 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_too_long", Msg: "昵称过长"}})
		return
	}
	in := service.ProfileUpdateInput{Name: name}
	if v, has := body["avatar"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "avatar"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.Avatar = sv
	}
	if v, has := body["old_password"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "old_password"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.OldPassword = sv
	}
	if v, has := body["new_password"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "new_password"}, Type: "string_type", Msg: "该字段必须是文本"}})
			return
		}
		in.NewPassword = sv
	}
	if v, has := body["bubble_skin"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > 80 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "bubble_skin"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.BubbleSkin = &sv
	}
	if v, has := body["bubble_fg"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > 8 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "bubble_fg"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.BubbleFg = &sv
	}
	if v, has := body["bubble_swap"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "bubble_swap"}, Type: "bool_parsing", Msg: "该字段取值不正确"}})
			return
		}
		in.BubbleSwap = &bv
	}

	loginReq, err := s.svc.PutProfile(r.Context(), currentUser(r), in)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true, "login_required": loginReq})
}

func jsonStrField(m map[string]any, key string) string {
	v, ok := m[key]
	if !ok || v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return ""
}

func (s *Server) handleSetAlbumLockPassword(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	resp, err := s.svc.SetAlbumLockPassword(
		r.Context(), currentUser(r), clientIP(r),
		strings.ToLower(strings.TrimSpace(jsonStrField(body, "scope"))),
		jsonStrField(body, "password"),
		jsonStrField(body, "old_password"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleVerifyAlbumLockPassword(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	resp, err := s.svc.VerifyAlbumLockPassword(
		r.Context(), currentUser(r), clientIP(r),
		strings.ToLower(strings.TrimSpace(jsonStrField(body, "scope"))),
		jsonStrField(body, "password"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCreatePersonalWish(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	reqStr := func(key string, minLen, maxLen int) (string, bool) {
		v, has := body[key]
		if !has || v == nil {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", key}, Type: "missing", Msg: "该字段为必填项"}})
			return "", false
		}
		sv, ok := v.(string)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", key}, Type: "string_type", Msg: "该字段必须是文本"}})
			return "", false
		}
		n := len([]rune(sv))
		if n < minLen || n > maxLen {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", key}, Type: "string_length", Msg: "字段长度不正确"}})
			return "", false
		}
		return sv, true
	}
	title, ok := reqStr("title", 1, 100)
	if !ok {
		return
	}
	content, ok := reqStr("content", 1, 20000)
	if !ok {
		return
	}
	password, ok := reqStr("password", 6, 128)
	if !ok {
		return
	}
	clientID := ""
	if v, has := body["client_id"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > 100 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "client_id"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		clientID = sv
	}
	item, err := s.svc.CreatePersonalWish(r.Context(), currentUser(r), title, content, password, clientID, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, item)
}

func (s *Server) handleUnlockPersonalWish(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	v, has := body["password"]
	if !has || v == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "password"}, Type: "missing", Msg: "该字段为必填项"}})
		return
	}
	password, ok := v.(string)
	if !ok || len([]rune(password)) < 1 || len([]rune(password)) > 128 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "password"}, Type: "string_length", Msg: "密码长度不正确"}})
		return
	}
	content, err := s.svc.UnlockPersonalWish(r.Context(), currentUser(r), chi.URLParam(r, "rid"), password, clientIP(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"content": content})
}

func (s *Server) handleClearStoragePartials(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.ClearStoragePartials(r.Context(), currentUser(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCreateChannel(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	kind, ok := body["kind"].(string)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "kind"}, Type: "missing", Msg: "该字段为必填项"}})
		return
	}
	name, ok := body["name"].(string)
	if !ok || len([]rune(name)) < 1 || len([]rune(name)) > 60 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_length", Msg: "名称长度不正确"}})
		return
	}
	in := service.ChannelCreateInput{
		Kind:       kind,
		Name:       name,
		Config:     map[string]any{},
		Events:     []string{"chat", "comment", "anniversary", "surprise"},
		Enabled:    true,
		QuietStart: 22,
		QuietEnd:   8,
		Interval:   300,
	}
	if v, has := body["config"]; has && v != nil {
		cm, ok := v.(map[string]any)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "config"}, Type: "dict_type", Msg: "config 必须是对象"}})
			return
		}
		in.Config = cm
	}
	if v, has := body["events"]; has && v != nil {
		arr, ok := v.([]any)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "events"}, Type: "list_type", Msg: "该字段必须是列表"}})
			return
		}
		evs := make([]string, 0, len(arr))
		for _, it := range arr {
			sv, ok := it.(string)
			if !ok {
				writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "events"}, Type: "string_type", Msg: "该字段必须是文本"}})
				return
			}
			evs = append(evs, sv)
		}
		in.Events = evs
	}
	if v, has := body["enabled"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "enabled"}, Type: "bool_parsing", Msg: "该字段取值不正确"}})
			return
		}
		in.Enabled = bv
	}
	optIntRange := func(key string, lo, hi, def int) (int, bool) {
		v, has := body[key]
		if !has || v == nil {
			return def, true
		}
		f, ok := v.(float64)
		if !ok || math.Trunc(f) != f || int(f) < lo || int(f) > hi {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", key}, Type: "int_range", Msg: "数值超出范围"}})
			return 0, false
		}
		return int(f), true
	}
	if in.QuietStart, ok = optIntRange("quiet_start", 0, 23, 22); !ok {
		return
	}
	if in.QuietEnd, ok = optIntRange("quiet_end", 0, 23, 8); !ok {
		return
	}
	if in.Interval, ok = optIntRange("interval", 0, 86400, 300); !ok {
		return
	}

	cid, err := s.svc.CreateChannel(r.Context(), currentUser(r), in)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"id": cid})
}

func (s *Server) handleTestChannel(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.TestChannel(r.Context(), currentUser(r), chi.URLParam(r, "cid"), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleTestWebPush(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.TestWebPush(r.Context(), currentUser(r), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleTestNativePush(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.TestNativePush(r.Context(), currentUser(r), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
