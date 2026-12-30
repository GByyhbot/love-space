package httpapi

import (
	"net/http"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handlePeerPlaces(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	resp, err := s.svc.GetPeerPlaces(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerStatus(w http.ResponseWriter, r *http.Request) {
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetPeerStatus(r.Context(), currentUser(r), nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerStateDaily(w http.ResponseWriter, r *http.Request) {
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetPeerStateDaily(r.Context(), currentUser(r), lastQueryValue(r.URL.Query(), "date"), nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePeerUsageDaily(w http.ResponseWriter, r *http.Request) {
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetPeerUsageDaily(r.Context(), currentUser(r), lastQueryValue(r.URL.Query(), "date"), nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListImports(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.ListImports(r.Context())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleImportMessages(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	var verrs []model.ValidationErrorItem

	cursor, ok := parseQueryInt(qp, "cursor", 0)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "cursor"}, Type: "int_parsing", Msg: "该字段必须是数字"})
	}
	limit, ok := parseQueryInt(qp, "limit", 100)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "limit"}, Type: "int_parsing", Msg: "数量上限必须是数字"})
	}
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}

	direction := "before"
	if qp.Has("direction") {
		direction = lastQueryValue(qp, "direction")
	}

	resp, err := s.svc.ListImportMessages(
		r.Context(),
		chi.URLParam(r, "iid"),
		int64(cursor),
		direction,
		limit,
		lastQueryValue(qp, "q"),
		lastQueryValue(qp, "day"),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleWebPushStatus(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetWebPushStatus(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListChannels(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.ListChannels(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListDeliveries(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.ListDeliveries(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
