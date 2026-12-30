package httpapi

import (
	"encoding/json"
	"io"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handlePeerTrack(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetPeerTrack(r.Context(), currentUser(r), lastQueryValue(r.URL.Query(), "date"), time.Unix(0, int64(s.nowFn()*1e9)))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetStatus(r.Context(), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAPKDownload(w http.ResponseWriter, r *http.Request) {
	direct := 0
	if raw := lastQueryValue(r.URL.Query(), "direct"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil {
			direct = n
		}
	}
	http.Redirect(w, r, service.APKDownloadURL(direct), http.StatusFound)
}

func (s *Server) handleIndex(w http.ResponseWriter, r *http.Request) {
	p := filepath.Join(service.StaticDir(), "index.html")
	http.ServeFile(w, r, p)
}

func (s *Server) handleManifest(w http.ResponseWriter, r *http.Request) {
	p := filepath.Join(service.StaticDir(), "manifest.webmanifest")
	w.Header().Set("Content-Type", "application/manifest+json")
	http.ServeFile(w, r, p)
}

func (s *Server) handleASR(w http.ResponseWriter, r *http.Request) {
	ctype := strings.ToLower(strings.TrimSpace(strings.SplitN(r.Header.Get("Content-Type"), ";", 2)[0]))
	var mediaID, upName, upMime string
	var upBytes []byte
	hasUpload := false

	if ctype == "multipart/form-data" {
		if err := r.ParseMultipartForm(4 << 20); err == nil {
			defer func() {
				if r.MultipartForm != nil {
					_ = r.MultipartForm.RemoveAll()
				}
			}()
			if f, fh, ferr := r.FormFile("file"); ferr == nil {
				hasUpload = true
				upName = fh.Filename
				if upName == "" {
					upName = "a.m4a"
				}
				upMime = strings.ToLower(strings.TrimSpace(strings.SplitN(fh.Header.Get("Content-Type"), ";", 2)[0]))
				upBytes, _ = io.ReadAll(io.LimitReader(f, service.ASRMaxBytes+1))
				_ = f.Close()
			}
			if rawMID := strings.TrimSpace(r.FormValue("media_id")); rawMID != "" {
				mediaID = rawMID
			}
		}
	} else {
		raw, _ := io.ReadAll(io.LimitReader(r.Body, 64*1024))
		var body map[string]any
		if json.Unmarshal(raw, &body) == nil && body != nil {
			if v, ok := body["media_id"]; ok && v != nil {
				sVal := strings.TrimSpace(jsonStrField(body, "media_id"))
				if sVal != "" {
					mediaID = sVal
				}
			}
		}
	}

	resp, err := s.svc.TranscribeASR(r.Context(), currentUser(r), mediaID, upName, upMime, upBytes, hasUpload)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

var _ = model.ErrorResponse{}
