package httpapi

import (
	"net/http"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handleWeekly(w http.ResponseWriter, r *http.Request) {
	offset, ok := parseQueryInt(r.URL.Query(), "offset", 0)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "offset"}, Type: "int_parsing", Msg: "该字段必须是数字"},
		})
		return
	}
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetWeekly(r.Context(), currentUser(r), offset, nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleYearbook(w http.ResponseWriter, r *http.Request) {
	year, ok := parseQueryInt(r.URL.Query(), "year", 0)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "year"}, Type: "int_parsing", Msg: "该字段必须是数字"},
		})
		return
	}
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetYearbook(r.Context(), currentUser(r), year, nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleOnThisDay(w http.ResponseWriter, r *http.Request) {
	dateParam := lastQueryValue(r.URL.Query(), "date")
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetOnThisDay(r.Context(), currentUser(r), dateParam, nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMemories(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	qp := r.URL.Query()
	offset, ok := parseQueryInt(qp, "offset", 0)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "offset"}, Type: "int_parsing", Msg: "该字段必须是数字"},
		})
		return
	}
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetMemories(
		r.Context(),
		currentUser(r),
		lastQueryValue(qp, "month"),
		lastQueryValue(qp, "day"),
		lastQueryValue(qp, "before"),
		offset,
		lastQueryValue(qp, "place"),
		nowTime,
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMemoryStories(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	qp := r.URL.Query()
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetMemoryStories(
		r.Context(),
		currentUser(r),
		lastQueryValue(qp, "month"),
		lastQueryValue(qp, "place"),
		nowTime,
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMemoryAnnual(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	year, ok := parseQueryInt(r.URL.Query(), "year", 0)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "year"}, Type: "int_parsing", Msg: "该字段必须是数字"},
		})
		return
	}
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetMemoryAnnual(r.Context(), currentUser(r), year, nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleStorage(w http.ResponseWriter, r *http.Request) {
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetStorage(r.Context(), currentUser(r), nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
