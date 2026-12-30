package httpapi

import (
	"fmt"
	"io"
	"net/http"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func readImportMultipart(r *http.Request) (filename string, raw []byte, platform, title, me string, errStatus int, errDetail string) {
	limit := service.ImportMaxBytes()
	if err := r.ParseMultipartForm(8 << 20); err != nil {
		return "", nil, "", "", "", http.StatusUnprocessableEntity, "文件为空"
	}
	defer func() {
		if r.MultipartForm != nil {
			_ = r.MultipartForm.RemoveAll()
		}
	}()
	f, fh, err := r.FormFile("file")
	if err != nil {
		return "", nil, "", "", "", http.StatusUnprocessableEntity, "文件为空"
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil || len(data) == 0 {
		return "", nil, "", "", "", http.StatusUnprocessableEntity, "文件为空"
	}
	if int64(len(data)) > limit {
		return "", nil, "", "", "", http.StatusRequestEntityTooLarge, fmt.Sprintf("文件超过 %dMB，请拆分后导入", limit/(1024*1024))
	}
	return fh.Filename, data, r.FormValue("platform"), r.FormValue("title"), r.FormValue("me"), 0, ""
}

func (s *Server) handleImportPreview(w http.ResponseWriter, r *http.Request) {
	fname, raw, _, _, _, st, detail := readImportMultipart(r)
	if st != 0 {
		writeJSON(w, st, model.ErrorResponse{Detail: detail})
		return
	}
	resp, err := s.svc.ImportPreview(r.Context(), clientIP(r), fname, raw, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleImportCreate(w http.ResponseWriter, r *http.Request) {
	fname, raw, platform, title, me, st, detail := readImportMultipart(r)
	if st != 0 {
		writeJSON(w, st, model.ErrorResponse{Detail: detail})
		return
	}
	resp, err := s.svc.ImportCreate(r.Context(), currentUser(r), clientIP(r), fname, raw, platform, title, me, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleCreateBackup(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.CreateManualBackup(r.Context(), currentUser(r), clientIP(r), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicDropScan(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.MusicDropScan(r.Context(), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
