package httpapi

import (
	"io"
	"net/http"
	"strconv"
	"unicode/utf8"

	"github.com/GByyhbot/love-space/backend-go/internal/service"
	"github.com/go-chi/chi/v5"
)

func (s *Server) handleDramaSources(w http.ResponseWriter, r *http.Request) {
	refresh, ok := parseQueryBool(r.URL.Query(), "refresh", false)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.GetDramaCatalog(r.Context(), refresh)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAddDramaSource(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	base, ok := m["base"].(string)
	if !ok || base == "" || utf8.RuneCountInString(base) > 200 {
		writeBodyValidationErr(w)
		return
	}
	name := ""
	if v, has := m["name"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || utf8.RuneCountInString(sv) > 24 {
			writeBodyValidationErr(w)
			return
		}
		name = sv
	}
	token := ""
	if v, has := m["token"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || utf8.RuneCountInString(sv) > 256 {
			writeBodyValidationErr(w)
			return
		}
		token = sv
	}
	if err := s.svc.AddDramaService(r.Context(), name, base, token); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleSetDramaEnabled(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	var keys []string
	if v, has := m["enabled"]; has && v != nil {
		list, ok := v.([]any)
		if !ok || len(list) > 200 {
			writeBodyValidationErr(w)
			return
		}
		keys = make([]string, 0, len(list))
		for _, item := range list {
			sv, ok := item.(string)
			if !ok {
				writeBodyValidationErr(w)
				return
			}
			keys = append(keys, sv)
		}
	}
	if err := s.svc.SetDramaEnabled(r.Context(), keys); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleSetDramaProxy(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	key, ok1 := m["key"].(string)
	mode, ok2 := m["proxy_mode"].(string)
	if !ok1 || !ok2 || key == "" || mode == "" || utf8.RuneCountInString(key) > 64 || utf8.RuneCountInString(mode) > 16 {
		writeBodyValidationErr(w)
		return
	}
	if err := s.svc.SetDramaProxy(r.Context(), key, mode); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDramaDiagnostics(w http.ResponseWriter, r *http.Request) {
	probe, ok := parseQueryBool(r.URL.Query(), "probe", false)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.GetDramaDiagnostics(r.Context(), probe, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDeleteDramaSource(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RemoveDramaService(r.Context(), chi.URLParam(r, "sid")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDramaList(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	page, ok := parseQueryInt(qp, "page", 1)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.ListDramas(
		r.Context(),
		chi.URLParam(r, "sid"),
		chi.URLParam(r, "provider"),
		lastQueryValue(qp, "category"),
		page,
		lastQueryValue(qp, "q"),
		lastQueryValue(qp, "rank"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDramaDetail(w http.ResponseWriter, r *http.Request) {
	fresh, ok := parseQueryBool(r.URL.Query(), "fresh", false)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.GetDramaDetail(
		r.Context(),
		chi.URLParam(r, "sid"),
		chi.URLParam(r, "provider"),
		chi.URLParam(r, "item_id"),
		fresh,
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDramaCover(w http.ResponseWriter, r *http.Request) {
	data, mime, err := s.svc.FetchDramaCover(r.Context(), lastQueryValue(r.URL.Query(), "t"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=3600")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (s *Server) handleDramaCheck(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.CheckDramaSource(r.Context(), chi.URLParam(r, "sid"), chi.URLParam(r, "provider"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDramaPlayback(w http.ResponseWriter, r *http.Request) {
	ep, err := strconv.Atoi(chi.URLParam(r, "episode"))
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	fresh, ok := parseQueryBool(r.URL.Query(), "fresh", false)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.GetDramaPlayback(
		r.Context(),
		chi.URLParam(r, "sid"),
		chi.URLParam(r, "provider"),
		chi.URLParam(r, "item_id"),
		ep,
		fresh,
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDramaStream(w http.ResponseWriter, r *http.Request) {
	ep, err := strconv.Atoi(chi.URLParam(r, "episode"))
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	hlsBody, upstream, err := s.svc.OpenDramaStream(
		r.Context(),
		chi.URLParam(r, "sid"),
		chi.URLParam(r, "provider"),
		chi.URLParam(r, "item_id"),
		ep,
		r.Header.Get("Range"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	if hlsBody != nil {
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		w.Header().Set("Cache-Control", "private, max-age=0, must-revalidate")
		w.Header().Set("X-Love-Stream", "hls")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(hlsBody)
		return
	}
	defer upstream.Body.Close()
	w.Header().Set("Cache-Control", "private, max-age=0, must-revalidate")
	for _, h := range []string{"Content-Range", "Accept-Ranges", "Content-Length"} {
		if v := upstream.Header.Get(h); v != "" {
			w.Header().Set(h, v)
		}
	}
	ct := upstream.Header.Get("Content-Type")
	if ct == "" {
		ct = "video/mp4"
	}
	w.Header().Set("Content-Type", ct)
	w.WriteHeader(upstream.StatusCode)
	_, _ = io.Copy(w, upstream.Body)
}

func (s *Server) handleDramaPart(w http.ResponseWriter, r *http.Request) {
	hlsBody, prefix, upstream, err := s.svc.OpenDramaPart(
		service.WithMediaTrace(r.Context(), r.Header.Get("X-Media-Request-ID")),
		lastQueryValue(r.URL.Query(), "t"),
		r.Header.Get("Range"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	if hlsBody != nil {
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		w.Header().Set("Cache-Control", "private, max-age=3600")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(hlsBody)
		return
	}
	defer upstream.Body.Close()
	w.Header().Set("Cache-Control", "private, max-age=3600")
	for _, h := range []string{"Content-Range", "Accept-Ranges", "Content-Length"} {
		if v := upstream.Header.Get(h); v != "" {
			w.Header().Set(h, v)
		}
	}
	ct := upstream.Header.Get("Content-Type")
	if ct == "" {
		ct = "application/octet-stream"
	}
	w.Header().Set("Content-Type", ct)
	w.WriteHeader(upstream.StatusCode)
	if len(prefix) > 0 {
		_, _ = w.Write(prefix)
	}
	_, _ = io.Copy(w, upstream.Body)
}
