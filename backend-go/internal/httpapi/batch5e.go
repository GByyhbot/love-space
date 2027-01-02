package httpapi

import (
	"net/http"
	"unicode/utf8"

	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handleGetWatch(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.GetWatch(r.Context(), s.nowFn()))
}

func (s *Server) handlePutWatch(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	strLimits := map[string]int{
		"source_type":    16,
		"title":          200,
		"cover":          1024,
		"media":          64,
		"plugin_id":      80,
		"item_id":        256,
		"playlist_id":    128,
		"episode_id":     256,
		"episode_label":  64,
		"drama_src":      16,
		"drama_provider": 32,
		"drama_id":       160,
	}
	body := make(map[string]any, len(m))
	for k, maxLen := range strLimits {
		if v, has := m[k]; has && v != nil {
			sv, ok := v.(string)
			if !ok || utf8.RuneCountInString(sv) > maxLen {
				writeBodyValidationErr(w)
				return
			}
			body[k] = sv
		}
	}
	if v, has := m["local_plugin"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		body["local_plugin"] = bv
	}
	for _, k := range []string{"episode_index", "drama_ep"} {
		if v, has := m[k]; has && v != nil {
			fv, ok := v.(float64)
			if !ok {
				writeBodyValidationErr(w)
				return
			}
			body[k] = int(fv)
		}
	}
	for _, k := range []string{"position", "duration", "rate"} {
		if v, has := m[k]; has && v != nil {
			fv, ok := v.(float64)
			if !ok {
				writeBodyValidationErr(w)
				return
			}
			body[k] = fv
		}
	}
	if v, has := m["playing"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		body["playing"] = bv
	}
	resp, err := s.svc.PutWatch(r.Context(), currentUser(r), body, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleGetWatchProxy(w http.ResponseWriter, r *http.Request) {
	cfg := s.svc.LoadWatchProxyConfig(r.Context())
	writeJSON(w, http.StatusOK, service.PublicWatchProxyConfig(cfg))
}

func (s *Server) handlePutWatchProxy(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	patch := make(map[string]any, len(m))
	if v, has := m["proxy_url"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || utf8.RuneCountInString(sv) > 256 {
			writeBodyValidationErr(w)
			return
		}
		patch["proxy_url"] = sv
	}
	if v, has := m["default_mode"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || utf8.RuneCountInString(sv) > 16 {
			writeBodyValidationErr(w)
			return
		}
		patch["default_mode"] = sv
	}
	if v, has := m["manifest_use_proxy"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		patch["manifest_use_proxy"] = bv
	}
	if v, has := m["plugin_proxy"]; has && v != nil {
		pm, ok := v.(map[string]any)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		for _, mv := range pm {
			if _, ok := mv.(string); !ok {
				writeBodyValidationErr(w)
				return
			}
		}
		patch["plugin_proxy"] = pm
	}
	resp, err := s.svc.SaveWatchProxyConfig(r.Context(), patch)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleTestWatchProxy(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	proxyURL, ok := m["proxy_url"].(string)
	if !ok || proxyURL == "" || utf8.RuneCountInString(proxyURL) > 256 {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.TestWatchProxy(r.Context(), proxyURL, "")
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleWatchImage(w http.ResponseWriter, r *http.Request) {
	token := lastQueryValue(r.URL.Query(), "t")
	data, mime, err := s.svc.FetchWatchImage(service.WithMediaTrace(r.Context(), r.Header.Get("X-Media-Request-ID")), token, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("Cache-Control", "private, max-age=3600")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}
