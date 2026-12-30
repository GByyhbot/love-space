package httpapi

import (
	"fmt"
	"net/http"
	"net/url"
	"os"
	"time"
)

func (s *Server) serveTempZip(w http.ResponseWriter, r *http.Request, zipPath, asciiFallback, utf8Filename string) {
	defer func() { _ = os.Remove(zipPath) }()
	f, err := os.Open(zipPath)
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
	w.Header().Set(
		"Content-Disposition",
		fmt.Sprintf(`attachment; filename="%s"; filename*=UTF-8''%s`, asciiFallback, url.PathEscape(utf8Filename)),
	)
	http.ServeContent(w, r, asciiFallback, info.ModTime(), f)
}

func (s *Server) handleExportUser(w http.ResponseWriter, r *http.Request) {
	zipPath, err := s.svc.ExportUserArchive(r.Context(), currentUser(r), clientIP(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	s.serveTempZip(w, r, zipPath, "memories.zip", "我们的回忆.zip")
}

func (s *Server) handleExportMarkdown(w http.ResponseWriter, r *http.Request) {
	zipPath, filename, err := s.svc.ExportMarkdownArchive(r.Context(), currentUser(r), clientIP(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	s.serveTempZip(w, r, zipPath, "love-space-markdown.zip", filename)
}
