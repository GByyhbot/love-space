package httpapi

import (
	"fmt"
	"net/http"
	"os"
	"time"

	"github.com/go-chi/chi/v5"
)

func (s *Server) handleCalendar(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetCalendar(r.Context(), currentUser(r), lastQueryValue(r.URL.Query(), "month"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleExportICS(w http.ResponseWriter, r *http.Request) {
	content, asciiName, utf8Name, err := s.svc.ExportICS(r.Context(), currentUser(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	h := w.Header()
	h.Set("Content-Type", "text/calendar; charset=utf-8")
	h.Set("Content-Disposition", fmt.Sprintf("attachment; filename=%s; filename*=UTF-8''%s", asciiName, utf8Name))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(content))
}

func (s *Server) handleListBackups(w http.ResponseWriter, r *http.Request) {
	items, err := s.svc.ListBackups(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, items)
}

func (s *Server) handleDownloadBackup(w http.ResponseWriter, r *http.Request) {
	name := chi.URLParam(r, "name")
	path, err := s.svc.ResolveBackupFile(currentUser(r), name)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	f, err := os.Open(path)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(10 * time.Minute))
	w.Header().Set("Content-Type", "application/zip")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="%s"`, name))
	http.ServeContent(w, r, name, info.ModTime(), f)
}
