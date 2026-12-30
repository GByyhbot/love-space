package httpapi

import (
	"crypto/md5"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if err := s.store.HealthCheck(r.Context()); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, model.ErrorResponse{Detail: "数据库不可用"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func formatContentDisposition(dispType, filename string) string {
	if dispType != "attachment" {
		return "inline"
	}
	clean := strings.ReplaceAll(strings.ReplaceAll(filename, "\r", ""), "\n", "")
	asciiSafe := true
	for i := 0; i < len(clean); i++ {
		if clean[i] < 0x20 || clean[i] > 0x7e {
			asciiSafe = false
			break
		}
	}
	if asciiSafe {
		escaped := strings.ReplaceAll(strings.ReplaceAll(clean, `\`, `\\`), `"`, `\"`)
		return `attachment; filename="` + escaped + `"`
	}
	return `attachment; filename*=utf-8''` + url.PathEscape(clean)
}

func (s *Server) handleMedia(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	var verrs []model.ValidationErrorItem

	preview, ok := parseQueryBool(qp, "preview", false)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "preview"}, Type: "bool_parsing", Msg: "该字段取值不正确"})
	}
	poster, ok := parseQueryBool(qp, "poster", false)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "poster"}, Type: "bool_parsing", Msg: "该字段取值不正确"})
	}
	download, ok := parseQueryBool(qp, "download", false)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "download"}, Type: "bool_parsing", Msg: "该字段取值不正确"})
	}
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}

	mid := chi.URLParam(r, "mid")
	res, err := s.svc.ResolveMediaFile(r.Context(), currentUser(r), mid, preview, poster, download)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}

	f, err := os.Open(res.Path)
	if err != nil {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "附件文件不存在，请检查存储"})
		return
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "附件文件不存在，请检查存储"})
		return
	}

	sum := md5.Sum([]byte(fmt.Sprintf("%d-%d", info.ModTime().UnixNano(), info.Size())))
	etag := `"` + hex.EncodeToString(sum[:]) + `"`

	h := w.Header()
	h.Set("Content-Type", res.MimeType)
	h.Set("ETag", etag)
	if res.Download {
		h.Set("Content-Disposition", formatContentDisposition("attachment", res.Filename))
	} else {
		h.Set("Content-Disposition", "inline")
	}

	_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(10 * time.Minute))
	http.ServeContent(w, r, res.Filename, info.ModTime(), f)
}

func (s *Server) handlePoseAIConfig(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPoseAIConfig(r.Context())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePoseAIHistory(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPoseAIHistory(r.Context())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
