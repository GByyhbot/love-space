package httpapi

import (
	"math"
	"net/http"
	"regexp"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

var credUsernameRe = regexp.MustCompile(`^[a-zA-Z0-9_.@-]+$`)

type credentialsInput struct {
	username string
	password string
	name     string
	token    string
}

func parseCredentials(r *http.Request) (credentialsInput, []model.ValidationErrorItem) {
	body, err := readJSONMap(r)
	if err != nil {
		return credentialsInput{}, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}}
	}
	uRaw, hasU := body["username"]
	uStr, ok := uRaw.(string)
	if !hasU || !ok || len([]rune(uStr)) < 3 || len([]rune(uStr)) > 40 || !credUsernameRe.MatchString(uStr) {
		return credentialsInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "username"}, Type: "value_error", Msg: "账号格式不正确"}}
	}
	pRaw, hasP := body["password"]
	pStr, ok := pRaw.(string)
	if !hasP || !ok || len([]rune(pStr)) < 10 || len([]rune(pStr)) > 128 {
		return credentialsInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "password"}, Type: "string_length", Msg: "密码需要 10–128 个字符"}}
	}
	name := "亲爱的"
	if v, has := body["name"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) < 1 || len([]rune(sv)) > 30 {
			return credentialsInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "name"}, Type: "string_length", Msg: "昵称长度不正确"}}
		}
		name = sv
	}
	tok := ""
	if v, has := body["token"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > 200 {
			return credentialsInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "token"}, Type: "string_too_long", Msg: "口令过长"}}
		}
		tok = sv
	}
	return credentialsInput{username: uStr, password: pStr, name: name, token: tok}, nil
}

func setSessionCookie(w http.ResponseWriter, r *http.Request, token string) {
	ai := requestAccess(r)
	http.SetCookie(w, &http.Cookie{
		Name:     "love_session",
		Value:    token,
		Path:     "/",
		MaxAge:   30 * 86400,
		HttpOnly: true,
		SameSite: http.SameSiteStrictMode,
		Secure:   !ai.lanHTTP,
	})
}

func (s *Server) handleSetup(w http.ResponseWriter, r *http.Request) {
	in, verrs := parseCredentials(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	ai := requestAccess(r)
	tok, err := s.svc.SetupAccount(r.Context(), in.username, in.password, in.name, in.token, ai.client, ai.peer, ai.proxied, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	setSessionCookie(w, r, tok)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	in, verrs := parseCredentials(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	tok, err := s.svc.LoginAccount(r.Context(), in.username, in.password, clientIP(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	setSessionCookie(w, r, tok)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleJoin(w http.ResponseWriter, r *http.Request) {
	in, verrs := parseCredentials(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	tok, err := s.svc.JoinAccount(r.Context(), in.username, in.password, in.name, in.token, clientIP(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	setSessionCookie(w, r, tok)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleParseAutoLedger(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	tRaw, hasT := body["text"]
	text, ok := tRaw.(string)
	if !hasT || !ok || len([]rune(text)) < 1 || len([]rune(text)) > 20000 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "text"}, Type: "string_length", Msg: "文本长度不正确"}})
		return
	}
	srcApp := ""
	if v, has := body["source_app"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > 64 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "source_app"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		srcApp = sv
	}
	resp, err := s.svc.ParseAutoLedger(r.Context(), text, srcApp, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCreateAutoLedger(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	aRaw, hasA := body["amount"]
	amt, ok := aRaw.(float64)
	if !hasA || !ok || math.IsNaN(amt) || math.IsInf(amt, 0) || amt < 0 || amt > 100000000 {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "amount"}, Type: "value_error", Msg: "金额格式不正确"}})
		return
	}
	optStr := func(key string, maxLen int, def string) (string, bool) {
		v, has := body[key]
		if !has || v == nil {
			return def, true
		}
		sv, ok := v.(string)
		if !ok || len([]rune(sv)) > maxLen {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", key}, Type: "string_too_long", Msg: "字段过长"}})
			return "", false
		}
		return sv, true
	}
	in := service.AutoLedgerInput{Amount: amt}
	var okF bool
	if in.Category, okF = optStr("category", 32, ""); !okF {
		return
	}
	if in.Date, okF = optStr("date", 16, ""); !okF {
		return
	}
	if in.Content, okF = optStr("content", 20000, ""); !okF {
		return
	}
	if in.OrderNo, okF = optStr("order_no", 100, ""); !okF {
		return
	}
	if in.Merchant, okF = optStr("merchant", 120, ""); !okF {
		return
	}
	if in.ItemName, okF = optStr("item_name", 200, ""); !okF {
		return
	}
	if in.SourceApp, okF = optStr("source_app", 64, ""); !okF {
		return
	}
	if in.PayMode, okF = optStr("pay_mode", 32, "normal"); !okF {
		return
	}
	if in.DaifuRole, okF = optStr("daifu_role", 32, ""); !okF {
		return
	}
	if in.Scope, okF = optStr("scope", 16, "personal"); !okF {
		return
	}
	if in.ClientID, okF = optStr("client_id", 100, ""); !okF {
		return
	}
	if v, has := body["occurred_at"]; has && v != nil {
		f, ok := v.(float64)
		if !ok || math.IsNaN(f) || math.IsInf(f, 0) {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "occurred_at"}, Type: "float_parsing", Msg: "该字段必须是数字"}})
			return
		}
		in.OccurredAt = &f
	}
	resp, err := s.svc.CreateAutoLedger(r.Context(), currentUser(r), in, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
