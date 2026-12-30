package httpapi

import (
	"net/http"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handlePutPeerSettings(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	resp, err := s.svc.PutPeerSettings(r.Context(), currentUser(r), body, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePostPeerReport(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	in := service.PeerReportInput{
		Scene: "custom",
	}
	if v, ok := body["scene"].(string); ok {
		if len([]rune(v)) > 32 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "scene"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.Scene = v
	}
	if v, ok := body["summary"].(string); ok {
		if len([]rune(v)) > 120 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "summary"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.Summary = v
	}
	if v, ok := body["note"].(string); ok {
		if len([]rune(v)) > 500 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "note"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.Note = v
	}
	if v, ok := body["place_name"].(string); ok {
		if len([]rune(v)) > 80 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "place_name"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.PlaceName = v
	}
	if v, ok := body["push"].(bool); ok {
		in.Push = &v
	}
	if v, ok := body["client_id"].(string); ok {
		if len([]rune(v)) > 64 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "client_id"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.ClientID = v
	}
	if v, has := body["ts"]; has && v != nil {
		f, ok := v.(float64)
		if !ok {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "ts"}, Type: "float_parsing", Msg: "该字段必须是数字"}})
			return
		}
		in.TS = &f
	}
	if v, ok := body["kind"].(string); ok {
		if len([]rune(v)) > 32 {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "kind"}, Type: "string_too_long", Msg: "字段过长"}})
			return
		}
		in.Kind = v
	}
	if pm, ok := body["payload"].(map[string]any); ok {
		in.Payload = pm
	}
	resp, err := s.svc.PostPeerReport(r.Context(), currentUser(r), in, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePostPeerUsageSnapshot(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	updated, rev, err := s.svc.PostPeerUsageSnapshot(r.Context(), currentUser(r), body, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":            true,
		"updated":       updated,
		"peer_revision": rev,
	})
}
