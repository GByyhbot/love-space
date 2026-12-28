package httpapi

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

type ctxKey string

const userCtxKey ctxKey = "auth_user"

// Server holds dependencies for the HTTP API router.
type Server struct {
	cfg   *config.Config
	store *store.Store
	svc   *service.Service
	nowFn func() float64
}

// NewRouter constructs the chi HTTP handler for the Go service.
func NewRouter(cfg *config.Config, st *store.Store, svc *service.Service) http.Handler {
	s := &Server{
		cfg:   cfg,
		store: st,
		svc:   svc,
		nowFn: func() float64 { return float64(time.Now().UnixNano()) / 1e9 },
	}
	return s.buildRouter()
}

func (s *Server) buildRouter() http.Handler {
	r := chi.NewRouter()
	r.Use(recoverMiddleware)
	r.Use(timeoutMiddleware(s.cfg.RequestTimeout))
	r.Use(protectionMiddleware(s.cfg))

	r.NotFound(func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusNotFound, model.ErrorResponse{Detail: "Not Found"})
	})
	r.MethodNotAllowed(func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusMethodNotAllowed, model.ErrorResponse{Detail: "Method Not Allowed"})
	})

	r.Get("/healthz", s.handleHealthz)

	r.Group(func(pr chi.Router) {
		pr.Use(s.requireAuth)
		pr.Get("/api/me", s.handleMe)
		pr.Get("/api/records", s.handleListRecords)
		pr.Get("/api/records/{rid}", s.handleGetRecord)
		pr.Get("/api/photos", s.handleListPhotos)
		pr.Get("/api/photos/map", s.handlePhotoMap)
		pr.Post("/api/photos/by-ids", s.handlePhotoPost)
		pr.Post("/api/photos/duplicates", s.handlePhotoPost)
		pr.Get("/api/notices", s.handleListNotices)
	})

	return r
}

// Starlette selects the last same-name cookie. Parse that value in
// isolation so an invalid trailing cookie cannot revive an earlier session.
func sessionToken(r *http.Request) string {
	var last string
	for _, header := range r.Header.Values("Cookie") {
		for pair := range strings.SplitSeq(header, ";") {
			key, value, ok := strings.Cut(pair, "=")
			if ok && strings.TrimSpace(key) == "love_session" {
				last = strings.TrimSpace(value)
			}
		}
	}
	if last == "" {
		return ""
	}
	cookies, err := http.ParseCookie("love_session=" + last)
	if err != nil || len(cookies) != 1 {
		return ""
	}
	return cookies[0].Value
}

func (s *Server) requireAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rawToken := sessionToken(r)
		if rawToken == "" {
			writeJSON(w, http.StatusUnauthorized, model.ErrorResponse{Detail: "请先登录"})
			return
		}
		user, err := s.store.AuthenticateSession(r.Context(), crypto.DigestToken(rawToken), s.nowFn())
		if err != nil {
			s.writeServiceError(w, err)
			return
		}
		if user == nil {
			writeJSON(w, http.StatusUnauthorized, model.ErrorResponse{Detail: "请先登录"})
			return
		}
		ctx := context.WithValue(r.Context(), userCtxKey, *user)
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func currentUser(r *http.Request) store.UserRow {
	u, _ := r.Context().Value(userCtxKey).(store.UserRow)
	return u
}

func (s *Server) handleHealthz(w http.ResponseWriter, r *http.Request) {
	if err := s.store.HealthCheck(r.Context()); err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"ok":     false,
			"detail": "数据库不可用",
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleMe(w http.ResponseWriter, r *http.Request) {
	resp, err := s.svc.GetMe(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListRecords(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	var verrs []model.ValidationErrorItem

	trash, ok := parseQueryBool(qp, "trash", false)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "trash"}, Type: "bool_parsing", Msg: "该字段取值不正确"})
	}
	limit, ok := parseQueryInt(qp, "limit", 0)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "limit"}, Type: "int_parsing", Msg: "数量上限必须是数字"})
	}
	before, ok := parseQueryFloat(qp, "before", 0)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "before"}, Type: "float_parsing", Msg: "该字段必须是数字"})
	}
	// FastAPI reports errors in declaration order and uses the first for detail.
	includeAlbumOnly, ok := parseQueryBool(qp, "include_album_only", false)
	if !ok {
		verrs = append(verrs, model.ValidationErrorItem{Loc: []string{"query", "include_album_only"}, Type: "bool_parsing", Msg: "该字段取值不正确"})
	}
	if len(verrs) > 0 {
		writeValidationErrors(w, verrs)
		return
	}

	items, err := s.svc.ListRecords(r.Context(), currentUser(r), service.RecordsQuery{
		Kind:             lastQueryValue(qp, "kind"),
		Q:                lastQueryValue(qp, "q"),
		Author:           lastQueryValue(qp, "author"),
		Date:             lastQueryValue(qp, "date"),
		MediaType:        lastQueryValue(qp, "media_type"),
		Trash:            trash,
		Limit:            limit,
		Before:           before,
		BeforeID:         lastQueryValue(qp, "before_id"),
		Exclude:          lastQueryValue(qp, "exclude"),
		IncludeAlbumOnly: includeAlbumOnly,
	})
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, items)
}

func (s *Server) handleGetRecord(w http.ResponseWriter, r *http.Request) {
	rid := chi.URLParam(r, "rid")
	item, err := s.svc.GetRecord(r.Context(), currentUser(r), rid)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, item)
}

func (s *Server) handleListPhotos(w http.ResponseWriter, r *http.Request) {
	qp := r.URL.Query()
	limit, ok := parseQueryInt(qp, "limit", 0)
	if !ok {
		writeValidationErrors(w, []model.ValidationErrorItem{
			{Loc: []string{"query", "limit"}, Type: "int_parsing", Msg: "数量上限必须是数字"},
		})
		return
	}

	sortMode := "upload"
	if qp.Has("sort") {
		sortMode = lastQueryValue(qp, "sort")
	}

	resp, err := s.svc.ListPhotos(r.Context(), currentUser(r), service.PhotosQuery{
		Album:  lastQueryValue(qp, "album"),
		Sort:   sortMode,
		Limit:  limit,
		Cursor: lastQueryValue(qp, "cursor"),
	})
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListNotices(w http.ResponseWriter, r *http.Request) {
	items, err := s.svc.ListNotices(r.Context(), currentUser(r))
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, items)
}

func (s *Server) writeServiceError(w http.ResponseWriter, err error) {
	var derr *service.DomainError
	if errors.As(err, &derr) {
		writeJSON(w, derr.Status, model.ErrorResponse{Detail: derr.Detail})
		return
	}
	if errors.Is(err, store.ErrDBUnavailable) {
		writeJSON(w, http.StatusServiceUnavailable, model.ErrorResponse{Detail: "数据库不可用"})
		return
	}
	if errors.Is(err, context.DeadlineExceeded) {
		writeJSON(w, http.StatusGatewayTimeout, model.ErrorResponse{Detail: "请求超时"})
		return
	}
	if errors.Is(err, context.Canceled) {
		return
	}
	writeJSON(w, http.StatusInternalServerError, model.ErrorResponse{Detail: "服务器内部错误"})
}

func writeValidationErrors(w http.ResponseWriter, errs []model.ValidationErrorItem) {
	detail := "输入有误，请检查后重试"
	if len(errs) == 1 {
		detail = errs[0].Msg
	} else if len(errs) > 1 {
		detail = errs[0].Msg + "（共 " + strconv.Itoa(len(errs)) + " 处需要修正）"
	}
	writeJSON(w, http.StatusUnprocessableEntity, model.ValidationErrorResponse{
		Detail: detail,
		Errors: errs,
	})
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(payload); err != nil {
		w.WriteHeader(500)
		_, _ = w.Write([]byte(`{"detail":"服务器内部错误"}`))
		return
	}
	body := bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
	if len(body) >= 1024 {
		w.Header().Add("Vary", "Accept-Encoding")
		if negotiated, ok := w.(jsonWriter); ok && negotiated.gzip {
			w.Header().Set("Content-Encoding", "gzip")
			w.WriteHeader(status)
			z, _ := gzip.NewWriterLevel(w, gzip.BestCompression)
			_, _ = z.Write(body)
			_ = z.Close()
			return
		}
	}
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

// FastAPI scalar parameters use the last supplied value, including an empty one.
func lastQueryValue(q map[string][]string, key string) string {
	values := q[key]
	if len(values) == 0 {
		return ""
	}
	return values[len(values)-1]
}

func parseQueryInt(qp map[string][]string, key string, def int) (int, bool) {
	vals, exists := qp[key]
	if !exists {
		return def, true
	}
	raw := strings.TrimSpace(vals[len(vals)-1])
	// Pydantic accepts integral decimal strings. Avoid rounding through float64.
	if whole, fraction, found := strings.Cut(raw, "."); found {
		if fraction == "" || strings.Trim(fraction, "0") != "" {
			return 0, false
		}
		raw = whole
	}
	// Only a single underscore between decimal digits is a separator.
	if strings.Contains(raw, "_") {
		for i := range raw {
			if raw[i] == '_' && (i == 0 || i+1 == len(raw) ||
				raw[i-1] < '0' || raw[i-1] > '9' || raw[i+1] < '0' || raw[i+1] > '9') {
				return 0, false
			}
		}
		raw = strings.ReplaceAll(raw, "_", "")
	}
	n, err := strconv.Atoi(raw)
	if err != nil {
		return 0, false
	}
	return n, true
}

func parseQueryFloat(qp map[string][]string, key string, def float64) (float64, bool) {
	vals, exists := qp[key]
	if !exists {
		return def, true
	}
	raw := strings.TrimSpace(vals[len(vals)-1])
	if raw == "" {
		return 0, false
	}
	f, err := strconv.ParseFloat(raw, 64)
	if err != nil {
		return 0, false
	}
	if math.IsNaN(f) || math.IsInf(f, 0) {
		// Let service handle non-finite before with {"detail":"分页参数无效"} (matching FastAPI route check).
		return f, true
	}
	return f, true
}

func parseQueryBool(qp map[string][]string, key string, def bool) (bool, bool) {
	vals, exists := qp[key]
	if !exists {
		return def, true
	}
	raw := strings.ToLower(strings.TrimSpace(vals[len(vals)-1]))
	switch raw {
	case "1", "true", "on", "yes", "t", "y":
		return true, true
	case "0", "false", "off", "no", "f", "n":
		return false, true
	default:
		return false, false
	}
}
