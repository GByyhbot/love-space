package httpapi

import (
	"encoding/json"
	"io"
	"net/http"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func parseTextContentBody(r *http.Request) (string, []model.ValidationErrorItem) {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil || len(raw) == 0 {
		return "", []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "missing", Msg: "该字段为必填项"}}
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil || m == nil {
		return "", []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}}
	}
	v, exists := m["content"]
	if !exists || v == nil {
		return "", []model.ValidationErrorItem{{Loc: []string{"body", "content"}, Type: "missing", Msg: "该字段为必填项"}}
	}
	s, ok := v.(string)
	if !ok {
		return "", []model.ValidationErrorItem{{Loc: []string{"body", "content"}, Type: "string_type", Msg: "该字段必须是文本"}}
	}
	n := len([]rune(s))
	if n < 1 {
		return "", []model.ValidationErrorItem{{Loc: []string{"body", "content"}, Type: "string_too_short", Msg: "内容不能为空"}}
	}
	if n > 5000 {
		return "", []model.ValidationErrorItem{{Loc: []string{"body", "content"}, Type: "string_too_long", Msg: "内容最多 5000 字"}}
	}
	return s, nil
}

func (s *Server) handleMarkOneNoticeRead(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.MarkOneNoticeRead(r.Context(), currentUser(r), chi.URLParam(r, "notice_id")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleMarkNoticesRead(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	if err := s.svc.MarkNoticesRead(r.Context(), currentUser(r), lastQueryValue(qp, "record_id"), lastQueryValue(qp, "event")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDeleteReadNotices(w http.ResponseWriter, r *http.Request) {
	deleted, err := s.svc.DeleteReadNotices(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deleted": deleted})
}

func (s *Server) handleToggleLike(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.ToggleLike(r.Context(), currentUser(r), chi.URLParam(r, "rid"), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleAddComment(w http.ResponseWriter, r *http.Request) {
	content, verrs := parseTextContentBody(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	cid, err := s.svc.AddComment(r.Context(), currentUser(r), chi.URLParam(r, "rid"), content, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"id": cid})
}

func (s *Server) handleDeleteComment(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.DeleteComment(r.Context(), currentUser(r), chi.URLParam(r, "cid")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleUpsertAnswer(w http.ResponseWriter, r *http.Request) {
	content, verrs := parseTextContentBody(r)
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}
	if err := s.svc.UpsertAnswer(r.Context(), currentUser(r), chi.URLParam(r, "rid"), content, s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleCheckHabit(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.CheckHabit(r.Context(), currentUser(r), chi.URLParam(r, "rid"), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleTogglePin(w http.ResponseWriter, r *http.Request) {
	pinned, err := s.svc.TogglePin(r.Context(), currentUser(r), chi.URLParam(r, "rid"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "pinned": pinned})
}

func (s *Server) handleRecallChat(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RecallChat(r.Context(), currentUser(r), chi.URLParam(r, "rid"), s.nowFn()); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
