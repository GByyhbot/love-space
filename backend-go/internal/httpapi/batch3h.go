package httpapi

import (
	"net/http"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

type recordInput struct {
	kind     string
	body     map[string]any
	baseBody map[string]any
	clientID *string
}

func parseRecordInput(r *http.Request) (recordInput, []model.ValidationErrorItem) {
	m, err := readJSONMap(r)
	if err != nil {
		return recordInput{}, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}}
	}
	kRaw, hasK := m["kind"]
	kind, ok := kRaw.(string)
	if !hasK || !ok {
		return recordInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "kind"}, Type: "missing", Msg: "该字段为必填项"}}
	}
	bRaw, hasB := m["body"]
	body, ok := bRaw.(map[string]any)
	if !hasB || !ok || body == nil {
		return recordInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "body"}, Type: "dict_type", Msg: "body 必须是对象"}}
	}
	in := recordInput{kind: kind, body: body}
	if bb, has := m["base_body"]; has && bb != nil {
		bbm, ok := bb.(map[string]any)
		if !ok {
			return recordInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "base_body"}, Type: "dict_type", Msg: "base_body 必须是对象"}}
		}
		in.baseBody = bbm
	}
	if cid, has := m["client_id"]; has && cid != nil {
		cs, ok := cid.(string)
		if !ok || len([]rune(cs)) > 100 {
			return recordInput{}, []model.ValidationErrorItem{{Loc: []string{"body", "client_id"}, Type: "string_too_long", Msg: "字段过长"}}
		}
		in.clientID = &cs
	}
	return in, nil
}

func (s *Server) handleCreateRecord(w http.ResponseWriter, r *http.Request) {
	in, verrs := parseRecordInput(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	item, err := s.svc.CreateRecord(r.Context(), currentUser(r), in.kind, in.body, in.clientID, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, item)
}

func (s *Server) handleUpdateRecord(w http.ResponseWriter, r *http.Request) {
	in, verrs := parseRecordInput(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	item, err := s.svc.UpdateRecord(r.Context(), currentUser(r), chi.URLParam(r, "rid"), in.kind, in.body, in.baseBody, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, item)
}
