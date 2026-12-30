package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

func (s *Server) handleAdminProxyStatus(w http.ResponseWriter, r *http.Request) {
	user := currentUser(r)
	ai := requestAccess(r)
	if user.Admin != 1 || !ai.https {
		writeJSON(w, http.StatusForbidden, model.ErrorResponse{Detail: "仅允许管理员通过 HTTPS 查看"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"mode":          ai.mode,
		"scheme":        "https",
		"host":          ai.authority.Host,
		"port":          ai.authority.Port,
		"peer":          ai.peer,
		"client_source": ai.clientSource,
	})
}

func (s *Server) handleAIProxy(w http.ResponseWriter, r *http.Request) {
	rawTarget := r.Header.Get("x-target-url")
	if _, err := service.ValidateAIProxyTarget(r.Context(), rawTarget); err != nil {
		if r.ContentLength > 0 && r.ContentLength <= 4096 {
			_, _ = io.Copy(io.Discard, io.LimitReader(r.Body, 4096))
		}
		s.writeServiceError(w, err)
		return
	}
	const maxBody = 24 * 1024 * 1024
	body, err := io.ReadAll(io.LimitReader(r.Body, maxBody+1))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, model.ErrorResponse{Detail: "读取请求体失败"})
		return
	}
	passHeaders := make(map[string]string, 4)
	for _, k := range []string{"content-type", "authorization", "x-goog-api-key", "accept"} {
		if v := r.Header.Get(k); v != "" {
			passHeaders[k] = v
		}
	}
	status, contentType, respBody, err := s.svc.ProxyAI(r.Context(), rawTarget, body, passHeaders)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	w.Header().Set("Content-Type", contentType)
	w.WriteHeader(status)
	_, _ = w.Write(respBody)
}

var errBadJSON = errors.New("bad json")

func decodeStrictJSONMap(r *http.Request) (map[string]any, error) {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 256*1024))
	if err != nil || len(bytes.TrimSpace(raw)) == 0 {
		return nil, errBadJSON
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var m map[string]any
	if err := dec.Decode(&m); err != nil || m == nil {
		return nil, errBadJSON
	}
	return m, nil
}

func parseStrictPoint(v any) (service.TripPoint, bool) {
	m, ok := v.(map[string]any)
	if !ok || len(m) != 2 {
		return service.TripPoint{}, false
	}
	lng, ok1 := m["lng"].(float64)
	lat, ok2 := m["lat"].(float64)
	if !ok1 || !ok2 {
		return service.TripPoint{}, false
	}
	return service.TripPoint{Lng: lng, Lat: lat}, true
}

func writeBodyValidationErr(w http.ResponseWriter) {
	writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "value_error", Msg: "输入有误，请检查后重试"}})
}

func (s *Server) handleTripRoad(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil || len(m) != 3 {
		writeBodyValidationErr(w)
		return
	}
	origin, ok1 := parseStrictPoint(m["origin"])
	dest, ok2 := parseStrictPoint(m["destination"])
	mode, ok3 := m["mode"].(string)
	if !ok1 || !ok2 || !ok3 {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.TripRoad(r.Context(), clientIP(r), s.nowFn(), origin, dest, strings.TrimSpace(mode))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleTripWeather(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil || len(m) != 1 {
		writeBodyValidationErr(w)
		return
	}
	city, ok := m["city"].(string)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.TripWeather(r.Context(), clientIP(r), s.nowFn(), strings.TrimSpace(city))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleTripPlaces(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil || len(m) != 1 {
		writeBodyValidationErr(w)
		return
	}
	kw, ok := m["keyword"].(string)
	if !ok {
		writeBodyValidationErr(w)
		return
	}
	resp, err := s.svc.TripPlaces(r.Context(), clientIP(r), s.nowFn(), strings.TrimSpace(kw))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleTripPlan(w http.ResponseWriter, r *http.Request) {
	m, err := decodeStrictJSONMap(r)
	if err != nil {
		writeBodyValidationErr(w)
		return
	}
	allowed := map[string]bool{
		"destination": true, "days": true, "preference": true, "stage": true,
		"total_days": true, "offset": true, "route": true, "previous_stop": true,
		"visited": true, "departure": true,
	}
	for k := range m {
		if !allowed[k] {
			writeBodyValidationErr(w)
			return
		}
	}
	dest, ok1 := m["destination"].(string)
	daysF, ok2 := m["days"].(float64)
	if !ok1 || !ok2 || daysF != float64(int(daysF)) {
		writeBodyValidationErr(w)
		return
	}
	in := service.TravelPromptInput{
		Destination: strings.TrimSpace(dest),
		Days:        int(daysF),
		TotalDays:   1,
		Visited:     []string{},
	}
	if v, has := m["preference"]; has {
		sv, ok := v.(string)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		in.Preference = strings.TrimSpace(sv)
	}
	if v, has := m["stage"]; has && v != nil {
		sv, ok := v.(string)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		sv = strings.TrimSpace(sv)
		in.Stage = &sv
	}
	if v, has := m["total_days"]; has {
		fv, ok := v.(float64)
		if !ok || fv != float64(int(fv)) {
			writeBodyValidationErr(w)
			return
		}
		in.TotalDays = int(fv)
	}
	if v, has := m["offset"]; has {
		fv, ok := v.(float64)
		if !ok || fv != float64(int(fv)) {
			writeBodyValidationErr(w)
			return
		}
		in.Offset = int(fv)
	}
	if v, has := m["route"]; has {
		sv, ok := v.(string)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		in.Route = strings.TrimSpace(sv)
	}
	if v, has := m["previous_stop"]; has {
		sv, ok := v.(string)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		in.PreviousStop = strings.TrimSpace(sv)
	}
	if v, has := m["departure"]; has {
		sv, ok := v.(string)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		in.Departure = strings.TrimSpace(sv)
	}
	if v, has := m["visited"]; has {
		arr, ok := v.([]any)
		if !ok {
			writeBodyValidationErr(w)
			return
		}
		vis := make([]string, 0, len(arr))
		for _, item := range arr {
			sv, ok := item.(string)
			if !ok {
				writeBodyValidationErr(w)
				return
			}
			vis = append(vis, strings.TrimSpace(sv))
		}
		in.Visited = vis
	}
	resp, err := s.svc.TripPlan(r.Context(), clientIP(r), s.nowFn(), in)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}
