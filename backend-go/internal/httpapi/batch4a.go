package httpapi

import (
	"io"
	"math"
	"mime/multipart"
	"net/http"
	"strconv"
	"strings"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

func optFormStrPtr(m map[string][]string, key string) *string {
	vals := m[key]
	if len(vals) == 0 {
		return nil
	}
	v := vals[len(vals)-1]
	return &v
}

func (s *Server) handleMediaChunkStatus(w http.ResponseWriter, r *http.Request) {
	body, err := readJSONMap(r)
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "json_invalid", Msg: "输入有误，请检查后重试"}})
		return
	}
	digest, ok1 := body["digest"].(string)
	totalF, ok2 := body["total"].(float64)
	mime, ok3 := body["mime"].(string)
	name, ok4 := body["filename"].(string)
	if !ok1 || !ok2 || math.Trunc(totalF) != totalF || !ok3 || !ok4 {
		writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "续传参数错误"})
		return
	}
	var gpsLat, gpsLng *string
	if v, ok := body["gps_lat"].(string); ok {
		gpsLat = &v
	}
	if v, ok := body["gps_lng"].(string); ok {
		gpsLng = &v
	}
	resp, err := s.svc.ChunkStatus(r.Context(), currentUser(r), digest, int64(totalF), mime, name, gpsLat, gpsLng)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

// Authenticated uploads already have a bounded request context. Use the
// same deadline for the body and response instead of the shorter server
// defaults. Keep the header and unauthenticated request deadlines unchanged.
func applyUploadDeadline(w http.ResponseWriter, r *http.Request) {
	if deadline, ok := r.Context().Deadline(); ok {
		rc := http.NewResponseController(w)
		_ = rc.SetReadDeadline(deadline)
		_ = rc.SetWriteDeadline(deadline)
	}
}

func (s *Server) handleMediaChunk(w http.ResponseWriter, r *http.Request) {
	applyUploadDeadline(w, r)
	if err := r.ParseMultipartForm(4 << 20); err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "multipart_invalid", Msg: "表单格式不正确"}})
		return
	}
	defer func() {
		if r.MultipartForm != nil {
			_ = r.MultipartForm.RemoveAll()
		}
	}()

	digest := r.FormValue("digest")
	total, err1 := strconv.ParseInt(strings.TrimSpace(r.FormValue("total")), 10, 64)
	offset, err2 := strconv.ParseInt(strings.TrimSpace(r.FormValue("offset")), 10, 64)
	if digest == "" || err1 != nil || err2 != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "value_error", Msg: "分片参数错误"}})
		return
	}
	file, fh, err := r.FormFile("file")
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "file"}, Type: "missing", Msg: "缺少上传文件"}})
		return
	}
	defer file.Close()

	chunk, err := io.ReadAll(io.LimitReader(file, 2*1024*1024+1))
	if err != nil {
		writeJSON(w, http.StatusUnprocessableEntity, model.ErrorResponse{Detail: "分片长度错误"})
		return
	}
	mime := fh.Header.Get("Content-Type")
	gpsLat := optFormStrPtr(r.MultipartForm.Value, "gps_lat")
	gpsLng := optFormStrPtr(r.MultipartForm.Value, "gps_lng")

	resp, err := s.svc.UploadChunk(r.Context(), currentUser(r), clientIP(r), digest, total, offset, mime, fh.Filename, chunk, gpsLat, gpsLng, s.nowFn())
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleMediaUpload(w http.ResponseWriter, r *http.Request) {
	applyUploadDeadline(w, r)
	mr, err := r.MultipartReader()
	if err != nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "multipart_invalid", Msg: "表单格式不正确"}})
		return
	}
	var gpsLat, gpsLng *string
	var resp map[string]any
	gotFile := false

	for {
		part, err := mr.NextPart()
		if err == io.EOF {
			break
		}
		if err != nil {
			writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body"}, Type: "multipart_invalid", Msg: "表单读取失败"}})
			return
		}
		name := part.FormName()
		if name == "gps_lat" || name == "gps_lng" {
			b, _ := io.ReadAll(io.LimitReader(part, 128))
			_ = part.Close()
			sv := string(b)
			if name == "gps_lat" {
				gpsLat = &sv
			} else {
				gpsLng = &sv
			}
			continue
		}
		if name == "file" && !gotFile {
			gotFile = true
			mime := part.Header.Get("Content-Type")
			fname := part.FileName()
			res, serr := s.svc.SaveUpload(r.Context(), currentUser(r), clientIP(r), mime, fname, part, gpsLat, gpsLng, "", s.nowFn())
			_ = part.Close()
			if serr != nil {
				s.writeServiceError(w, serr)
				return
			}
			resp = res
			continue
		}
		_ = part.Close()
	}

	if !gotFile || resp == nil {
		writeValidationErrors(w, []model.ValidationErrorItem{{Loc: []string{"body", "file"}, Type: "missing", Msg: "缺少上传文件"}})
		return
	}
	// If gps_lat/gps_lng arrived after the file part, backfill without overwriting EXIF GPS.
	if (gpsLat != nil || gpsLng != nil) && resp["id"] != nil {
		if mid, ok := resp["id"].(string); ok {
			_ = s.svc.ApplyFallbackClientGPS(r.Context(), mid, gpsLat, gpsLng)
		}
	}
	writeJSON(w, http.StatusOK, resp)
}

// Keep unused multipart import safety check quiet if needed.
var _ = (*multipart.Reader)(nil)
