package httpapi

import (
	"net/http"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handleDashboard(w http.ResponseWriter, r *http.Request) {
	nowTime := time.Unix(0, int64(s.nowFn()*1e9))
	resp, err := s.svc.GetDashboard(r.Context(), currentUser(r), nowTime)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAlbumLockStatus(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetAlbumLockStatus(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMediaImages(w http.ResponseWriter, r *http.Request) {
	limit, ok := parseQueryInt(r.URL.Query(), "limit", 200)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "limit"}, Type: "int_parsing", Msg: "数量上限必须是数字"},
		})
		return
	}
	resp, err := s.svc.ListMediaImages(r.Context(), currentUser(r), limit)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMediaVideos(w http.ResponseWriter, r *http.Request) {
	limit, ok := parseQueryInt(r.URL.Query(), "limit", 60)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "limit"}, Type: "int_parsing", Msg: "数量上限必须是数字"},
		})
		return
	}
	resp, err := s.svc.ListMediaVideos(r.Context(), currentUser(r), limit)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListBubbles(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.ListBubbles(r.Context())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleBubbleImage(w http.ResponseWriter, r *http.Request) {
	pack := chi.URLParam(r, "pack")
	name := chi.URLParam(r, "name")
	data, err := s.svc.ReadBubbleImage(r.Context(), pack, name)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	w.Header().Set("Content-Type", "image/png")
	w.Header().Set("Cache-Control", "private, max-age=31536000, immutable")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}
