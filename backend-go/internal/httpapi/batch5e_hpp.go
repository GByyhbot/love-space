package httpapi

import (
	"io"
	"net/http"
	"strings"
	"unicode/utf8"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handleWatchHPPCatalog(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.HPPServerCatalog(r.Context()))
}

func (s *Server) handleWatchSources(w http.ResponseWriter, r *http.Request) {
	refresh, ok := parseQueryBool(r.URL.Query(), "refresh", false)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.GetWatchSources(r.Context(), refresh)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleAddHPPSub(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	subURL, ok := m["url"].(string)
	if !ok || subURL == "" || utf8.RuneCountInString(subURL) > 512 {
		writeBodyValidationErr(w)
		return
	}
	name := ""
	if v, has := m["name"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || utf8.RuneCountInString(sv) > 60 {
			writeBodyValidationErr(w)
			return
		}
		name = sv
	}
	sub, err := s.svc.AddHPPSubscription(r.Context(), subURL, name)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	subID, _ := sub["id"].(string)
	syncRes, err := s.svc.SyncHPPSubscription(r.Context(), subID)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"subscription": sub, "sync": syncRes})
}

func (s *Server) handleDeleteHPPSub(w http.ResponseWriter, r *http.Request) {
	if err := s.svc.RemoveHPPSubscription(r.Context(), chi.URLParam(r, "sub_id")); err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleSyncHPPSubs(w http.ResponseWriter, r *http.Request) {
	subID := strings.TrimSpace(lastQueryValue(r.URL.Query(), "sub_id"))
	resp, err := s.svc.SyncHPPSubscription(r.Context(), subID)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePatchHPPPlugin(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	var enabled *bool
	if v, has := m["enabled"]; has && v != nil {
		bv, ok := v.(bool)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		enabled = &bv
	}
	var proxyMode *string
	if v, has := m["proxy_mode"]; has && v != nil {
		sv, ok := v.(string)
		if !ok || utf8.RuneCountInString(sv) > 16 {
			writeBodyValidationErr(w)
			return
		}
		proxyMode = &sv
	}
	plugin, err := s.svc.UpdateHPPPluginConfig(r.Context(), chi.URLParam(r, "plugin_id"), enabled, proxyMode)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "plugin": plugin})
}

func (s *Server) handleHPPHome(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetHPPHome(r.Context(), chi.URLParam(r, "plugin_id"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleHPPCategories(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetHPPCategories(r.Context(), chi.URLParam(r, "plugin_id"))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleHPPList(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	resp, err := s.svc.ListHPPItems(
		r.Context(),
		chi.URLParam(r, "plugin_id"),
		lastQueryValue(qp, "category"),
		lastQueryValue(qp, "section"),
		lastQueryValue(qp, "cursor"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleHPPSearch(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	resp, err := s.svc.SearchHPPItems(
		r.Context(),
		chi.URLParam(r, "plugin_id"),
		lastQueryValue(qp, "q"),
		lastQueryValue(qp, "cursor"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleHPPDetail(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetHPPDetail(r.Context(), chi.URLParam(r, "plugin_id"), lastQueryValue(r.URL.Query(), "id"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleHPPPlayback(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	resp, err := s.svc.ResolveHPPPlayback(
		r.Context(),
		chi.URLParam(r, "plugin_id"),
		lastQueryValue(qp, "media_id"),
		lastQueryValue(qp, "playlist_id"),
		lastQueryValue(qp, "episode_id"),
		lastQueryValue(qp, "server_id"),
		lastQueryValue(qp, "reason"),
		s.nowFn(),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleWatchAggregateSearch(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	resp, err := s.svc.WatchAggregateSearch(r.Context(), lastQueryValue(qp, "q"), lastQueryValue(qp, "source"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func writeWatchProxyResult(w http.ResponseWriter, res *service.WatchProxyResult) {
	for k, v := range res.Headers {
		w.Header().Set(k, v)
	}
	if res.Kind == "hls" || res.Kind == "bytes" {
		w.WriteHeader(res.Status)
		_, _ = w.Write(res.Body)
		return
	}
	defer res.Upstream.Body.Close()
	w.WriteHeader(res.Status)
	_, _ = io.Copy(w, res.Upstream.Body)
}

func (s *Server) handleWatchStream(w http.ResponseWriter, r *http.Request) {
	res, err := s.svc.ServeWatchStream(r.Context(), lastQueryValue(r.URL.Query(), "t"), r.Header.Get("Range"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeWatchProxyResult(w, res)
}

func (s *Server) handleWatchPart(w http.ResponseWriter, r *http.Request) {
	res, err := s.svc.ServeWatchPart(r.Context(), lastQueryValue(r.URL.Query(), "t"), r.Header.Get("Range"), s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeWatchProxyResult(w, res)
}
