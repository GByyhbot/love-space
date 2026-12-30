package httpapi

import (
	"net/http"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handlePeerSettings(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPeerSettings(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerHome(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPeerHome(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerCollectorState(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPeerCollectorState(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerPolicyAudit(w http.ResponseWriter, r *http.Request) {
	limit, ok := parseQueryInt(r.URL.Query(), "limit", 100)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "limit"}, Type: "int_parsing", Msg: "数量上限必须是数字"},
		})
		return
	}
	resp, err := s.svc.GetPeerPolicyAudit(r.Context(), currentUser(r), limit)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerEvents(w http.ResponseWriter, r *http.Request) {
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetPeerEvents(r.Context(), currentUser(r), lastQueryValue(r.URL.Query(), "date"), nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerReportPresets(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPeerReportPresets(r.Context())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
