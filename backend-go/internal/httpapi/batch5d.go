package httpapi

import (
	"io"
	"net/http"
	"strconv"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handleMusicConfig(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.GetMusicConfig(r.Context()))
}

func (s *Server) handleUpdateMusicConfig(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	var in service.MusicConfigUpdateInput
	if v, has := m["lx_script"]; has && v != nil {
		if sv, ok := v.(string); ok {
			in.LXScript = &sv
		} else {
			writeBodyValidationErr(w)
			return
		}
	}
	if v, has := m["provider"]; has && v != nil {
		if sv, ok := v.(string); ok {
			in.Provider = &sv
		} else {
			writeBodyValidationErr(w)
			return
		}
	}
	if v, has := m["api_base"]; has && v != nil {
		if sv, ok := v.(string); ok {
			in.APIBase = &sv
		} else {
			writeBodyValidationErr(w)
			return
		}
	}
	if v, has := m["netease_cookie"]; has && v != nil {
		if sv, ok := v.(string); ok {
			in.NeteaseCookie = &sv
		} else {
			writeBodyValidationErr(w)
			return
		}
	}
	if v, has := m["clear_cookie"]; has {
		if bv, ok := v.(bool); ok {
			in.ClearCookie = bv
		}
	}
	if v, has := m["quality"]; has && v != nil {
		if sv, ok := v.(string); ok {
			in.Quality = &sv
		} else {
			writeBodyValidationErr(w)
			return
		}
	}
	if v, has := m["auto_download"]; has && v != nil {
		if bv, ok := v.(bool); ok {
			in.AutoDownload = &bv
		} else {
			writeBodyValidationErr(w)
			return
		}
	}
	resp, err := s.svc.UpdateMusicConfig(r.Context(), in)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicLibraryInfo(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetMusicLibraryInfo(r.Context(), currentUser(r), chi.URLParam(r, "rid"))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicLibraryReplace(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	mid, ok1 := m["mid"].(string)
	upd, ok2 := m["updated"].(float64)
	if !ok1 || !ok2 || mid == "" {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.ReplaceMusicLibrary(r.Context(), currentUser(r), chi.URLParam(r, "rid"), service.MusicReplaceInput{
		MID:      mid,
		Updated:  upd,
		Provider: jsonStrField(m, "provider"),
		SongID:   jsonStrField(m, "song_id"),
		Src:      jsonStrField(m, "src"),
		Art:      jsonStrField(m, "art"),
	}, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicLoginStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.GetMusicLoginStatus(r.Context()))
}

func (s *Server) handleMusicTest(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.MusicTestConfig(r.Context()))
}

func (s *Server) handleMusicSearch(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	limit := 20
	if raw := lastQueryValue(qp, "limit"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil {
			limit = n
		}
	}
	writeJSON(w, http.StatusOK, s.svc.MusicSearch(r.Context(), lastQueryValue(qp, "q"), limit, lastQueryValue(qp, "source")))
}

func (s *Server) handleMusicLyrics(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	prov := lastQueryValue(qp, "provider")
	if prov == "" {
		prov = "netease"
	}
	resp, err := s.svc.MusicLyrics(r.Context(), prov, lastQueryValue(qp, "id"), lastQueryValue(qp, "title"), lastQueryValue(qp, "artist"))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicCheck(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	prov := lastQueryValue(qp, "provider")
	if prov == "" {
		prov = "netease"
	}
	writeJSON(w, http.StatusOK, s.svc.MusicCheck(r.Context(), prov, lastQueryValue(qp, "id"), lastQueryValue(qp, "u")))
}

func (s *Server) handleMusicStream(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	res, err := s.svc.OpenMusicStream(
		r.Context(),
		lastQueryValue(qp, "u"),
		lastQueryValue(qp, "provider"),
		lastQueryValue(qp, "id"),
		lastQueryValue(qp, "title"),
		lastQueryValue(qp, "artist"),
		r.Header.Get("Range"),
	)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	defer res.Body.Close()
	for k, v := range res.Headers {
		w.Header().Set(k, v)
	}
	if res.Mime != "" {
		w.Header().Set("Content-Type", res.Mime)
	}
	w.WriteHeader(res.Status)
	if len(res.First) > 0 {
		_, _ = w.Write(res.First)
	}
	_, _ = io.Copy(w, res.Body)
}

func decodeMusicImportInput(r *http.Request) (service.MusicImportInput, bool) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		return service.MusicImportInput{}, false
	}
	title, ok := m["title"].(string)
	if !ok || len([]rune(title)) < 1 || len([]rune(title)) > 120 {
		return service.MusicImportInput{}, false
	}
	prov := jsonStrField(m, "provider")
	if prov == "" {
		prov = "netease"
	}
	dur := 0
	if fv, ok := m["dur"].(float64); ok {
		dur = int(fv)
	}
	addToPL := true
	if bv, ok := m["add_to_playlist"].(bool); ok {
		addToPL = bv
	}
	return service.MusicImportInput{
		Title:         title,
		Artist:        jsonStrField(m, "artist"),
		Album:         jsonStrField(m, "album"),
		Provider:      prov,
		SongID:        jsonStrField(m, "song_id"),
		Src:           jsonStrField(m, "src"),
		Art:           jsonStrField(m, "art"),
		Dur:           dur,
		AddToPlaylist: addToPL,
	}, true
}

func (s *Server) handleMusicAudition(w http.ResponseWriter, r *http.Request) {
	in, ok := decodeMusicImportInput(r)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	in.AddToPlaylist = false
	resp, err := s.svc.MusicImportOrAudition(r.Context(), currentUser(r), clientIP(r), in, true, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicImport(w http.ResponseWriter, r *http.Request) {
	in, ok := decodeMusicImportInput(r)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.MusicImportOrAudition(r.Context(), currentUser(r), clientIP(r), in, false, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMusicLogin(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	plat, ok1 := m["platform"].(string)
	act, ok2 := m["action"].(string)
	if !ok1 || !ok2 {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.MusicLogin(r.Context(), currentUser(r), clientIP(r), service.MusicLoginInput{
		Platform: plat,
		Action:   act,
		Ticket:   jsonStrField(m, "ticket"),
		Phone:    jsonStrField(m, "phone"),
		Code:     jsonStrField(m, "code"),
		UserID:   jsonStrField(m, "userid"),
	}, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
