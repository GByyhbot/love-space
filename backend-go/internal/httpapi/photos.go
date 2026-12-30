package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"math"
	"mime"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func (s *Server) handlePhotoMap(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	params := map[string]float64{"zoom": 4}
	var errs []model.ValidationErrorItem
	invalid := false
	for _, key := range []string{"min_lat", "max_lat", "min_lng", "max_lng", "zoom"} {
		if !q.Has(key) {
			continue
		}
		value, ok := parseQueryFloat(q, key, 0)
		if !ok {
			errs = append(errs, model.ValidationErrorItem{Loc: []string{"query", key}, Type: "float_parsing", Msg: "该字段必须是数字"})
		}
		invalid = invalid || math.IsNaN(value) || math.IsInf(value, 0)
		params[key] = value
	}
	if len(errs) > 0 {
		writeValidationErrors(w, errs)
		return
	}
	if invalid {
		writeJSON(w, 422, model.ErrorResponse{Detail: "地图参数无效"})
		return
	}
	result, err := s.svc.PhotoMap(r.Context(), currentUser(r), lastQueryValue(q, "album"), params)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, 200, result)
}

func (s *Server) handlePhotoPost(w http.ResponseWriter, r *http.Request) {
	fail := func(kind, msg string, extra ...string) {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: append([]string{"body"}, extra...), Type: kind, Msg: msg}})
	}
	data, err := io.ReadAll(r.Body)
	if err != nil {
		writeJSON(w, 400, model.ErrorResponse{Detail: "There was an error parsing the body"})
		return
	}
	var value any
	typ, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if len(data) > 0 {
		if typ != "application/json" && !(strings.HasPrefix(typ, "application/") && strings.HasSuffix(typ, "+json")) {
			fail("dict_type", "输入有误，请检查后重试")
			return
		}
		if !json.Valid(data) {
			var syntax *json.SyntaxError
			if err := json.Unmarshal(data, &value); errors.As(err, &syntax) {
				pos := int(syntax.Offset) - 1
				if syntax.Error() == "unexpected end of JSON input" {
					pos = len(data)
				}
				fail("json_invalid", "提交的数据格式不正确", strconv.Itoa(utf8.RuneCount(data[:pos])))
				return
			}
		}
		dec := json.NewDecoder(bytes.NewReader(data))
		dec.UseNumber()
		if err := dec.Decode(&value); err != nil {
			fail("json_invalid", "提交的数据格式不正确", "0")
			return
		}
	}
	if value == nil {
		fail("missing", "请填写该字段")
		return
	}
	body, ok := value.(map[string]any)
	if !ok {
		fail("dict_type", "输入有误，请检查后重试")
		return
	}
	var result any
	if r.URL.Path == "/api/photos/by-ids" {
		result, err = s.svc.PhotosByIDs(r.Context(), currentUser(r), body["ids"])
	} else {
		result, err = s.svc.DuplicatePhotos(r.Context(), currentUser(r), body["files"])
	}
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, 200, result)
}
