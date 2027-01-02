package service

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

// DomainError carries an HTTP-aligned status code and Chinese user-facing detail.
type DomainError struct {
	Status int
	Detail string
}

func (e *DomainError) Error() string { return e.Detail }

func errNotFound(msg string) error   { return &DomainError{Status: 404, Detail: msg} }
func errValidation(msg string) error { return &DomainError{Status: 422, Detail: msg} }
func errWriteRequired(msg string) error {
	return &DomainError{Status: 503, Detail: msg}
}

var (
	privateKinds = map[string]struct{}{
		"diary":    {},
		"draft":    {},
		"surprise": {},
	}
	encryptedKinds = map[string]struct{}{
		"diary":    {},
		"draft":    {},
		"surprise": {},
		"period":   {},
	}
)

// RecordsQuery mirrors GET /api/records query parameters.
type RecordsQuery struct {
	Kind             string
	Q                string
	Author           string
	Date             string
	MediaType        string
	Trash            bool
	Limit            int
	Before           float64
	BeforeID         string
	Exclude          string
	IncludeAlbumOnly bool
}

// PhotosQuery mirrors GET /api/photos query parameters.
type PhotosQuery struct {
	Album  string
	Sort   string
	Limit  int
	Cursor string
}

// Service implements business logic for core Love Space APIs.
type Service struct {
	worker       workerState
	cfg          *config.Config
	store        *store.Store
	keys         *crypto.KeyStore
	photoMu      sync.Mutex
	photoVersion store.PhotoVersion
	galleries    map[string][]sortablePhoto

	typingMu sync.Mutex
	typing   map[string]float64

	sseMu    sync.Mutex
	sseSlots map[string][]*SSESlot
}

// New constructs a Service backed by a SQLite Store and read-only KeyStore.
func New(cfg *config.Config, st *store.Store, keys *crypto.KeyStore) *Service {
	s := &Service{
		worker:   workerState{wake: make(chan struct{}, 1)},
		cfg:      cfg,
		store:    st,
		keys:     keys,
		typing:   make(map[string]float64),
		sseSlots: make(map[string][]*SSESlot),
	}
	if st != nil {
		st.SetOnWriteCommit(s.WakeSSE)
	}
	return s
}

func toPublicUser(u store.UserRow) model.PublicUser {
	var swap *bool
	if u.BubbleSwap.Valid {
		b := u.BubbleSwap.Int64 != 0
		swap = &b
	}
	return model.PublicUser{
		ID:         u.ID,
		Username:   u.Username,
		Name:       u.Name,
		Admin:      u.Admin,
		Avatar:     u.Avatar,
		BubbleSkin: u.BubbleSkin,
		BubbleFg:   u.BubbleFg,
		BubbleSwap: swap,
	}
}

// GetMe implements GET /api/me.
func (s *Service) GetMe(ctx context.Context, user store.UserRow) (*model.MeResponse, error) {
	users, err := s.store.ListUsers(ctx)
	if err != nil {
		return nil, err
	}
	pubUsers := make([]model.PublicUser, 0, len(users))
	for _, u := range users {
		pubUsers = append(pubUsers, toPublicUser(u))
	}

	spaceRaw := json.RawMessage("null")
	if raw, ok, err := s.store.GetSettingRaw(ctx, "space"); err != nil {
		return nil, err
	} else if ok {
		spaceRaw = json.RawMessage(raw)
	}

	unread, chatUnread, err := s.store.CountUnreadNotices(ctx, user.ID)
	if err != nil {
		return nil, err
	}

	// Finish all other reads before committing the only possible side effect.
	var ntfyTopic, ntfyServer *string
	if s.cfg.NtfyEnabled {
		if !json.Valid(spaceRaw) {
			return nil, errors.New("invalid space setting")
		}
		topic, err := s.store.EnsurePushTopic(ctx, user.ID)
		if err != nil {
			return nil, errWriteRequired("推送主题初始化失败")
		}
		ntfyTopic = &topic
		if topic != "" {
			srv := s.cfg.NtfyServer
			ntfyServer = &srv
		}
	}

	return &model.MeResponse{
		User:       toPublicUser(user),
		Users:      pubUsers,
		Space:      spaceRaw,
		Unread:     unread,
		ChatUnread: chatUnread,
		NtfyTopic:  ntfyTopic,
		NtfyServer: ntfyServer,
	}, nil
}

// ListRecords implements GET /api/records including period.db merging.
func (s *Service) ListRecords(ctx context.Context, user store.UserRow, q RecordsQuery) ([]model.RecordResponse, error) {
	if math.IsNaN(q.Before) || math.IsInf(q.Before, 0) {
		return nil, errValidation("分页参数无效")
	}

	limit := q.Limit
	if limit < 0 {
		limit = 0
	} else if limit > 1000 {
		limit = 1000
	}

	kinds := splitNonEmpty(q.Kind)
	excluded := splitNonEmpty(q.Exclude)
	onlyPeriod := len(kinds) == 1 && kinds[0] == "period"
	mergePeriod := !onlyPeriod &&
		(len(kinds) == 0 || slices.Contains(kinds, "period")) &&
		!slices.Contains(excluded, "period") &&
		q.MediaType == ""

	if onlyPeriod {
		pending, err := s.store.CountPendingPeriodInMain(ctx)
		if err != nil {
			return nil, err
		}
		if pending == 0 {
			return s.listPeriodRows(ctx, user.ID, q, limit)
		}
	}

	excludeAlbumOnly := !q.Trash && !q.IncludeAlbumOnly && (len(kinds) == 0 || slices.Contains(kinds, "post"))
	dateInGo := q.Date != "" && (q.Trash || anyPrivateKind(kinds))
	dateInSQL := ""
	if q.Date != "" && !dateInGo {
		dateInSQL = q.Date
	}

	var otherPersonal map[string]struct{}
	if !q.Trash {
		var err error
		_, otherPersonal, err = s.store.GetAlbumLockSets(ctx, user.ID)
		if err != nil {
			return nil, err
		}
	}

	result := make([]model.RecordResponse, 0)
	cursorTime := q.Before
	cursorID := q.BeforeID
	queryLower := strings.ToLower(q.Q)

	for {
		batchSize := 500
		if limit > 0 {
			want := (limit + 1 - len(result)) * 4
			if want < 100 {
				want = 100
			}
			if want < batchSize {
				batchSize = want
			}
		}

		rows, err := s.store.QueryMainRecordsBatch(ctx, store.MainRecordQuery{
			Trash:            q.Trash,
			UserID:           user.ID,
			Kinds:            kinds,
			Excluded:         excluded,
			Author:           q.Author,
			ExcludeAlbumOnly: excludeAlbumOnly,
			DateInSQL:        dateInSQL,
			HasCursor:        cursorTime != 0,
			CursorTime:       cursorTime,
			CursorID:         cursorID,
			BatchSize:        batchSize,
		})
		if err != nil {
			return nil, err
		}
		if len(rows) == 0 {
			break
		}

		last := rows[len(rows)-1]
		cursorTime = last.Created
		cursorID = last.ID

		type candidate struct {
			row     store.RecordRow
			bodyRaw json.RawMessage
			bodyMap map[string]any
		}
		var candidates []candidate

		for _, row := range rows {
			if !q.Trash && !isVisibleRow(row, user.ID) {
				continue
			}
			decodedRaw, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
			if err != nil {
				return nil, err
			}
			if !q.Trash && len(otherPersonal) > 0 {
				if alb, _ := bodyMap["album"].(string); alb != "" {
					if _, hidden := otherPersonal[alb]; hidden {
						continue
					}
				}
			}
			if dateInGo {
				dateStr, _ := bodyMap["date"].(string)
				if dateStr != q.Date {
					continue
				}
			}
			if q.Q != "" {
				if !matchesRecordSearch(row.Kind, bodyMap, queryLower) {
					continue
				}
			}
			candidates = append(candidates, candidate{
				row:     row,
				bodyRaw: decodedRaw,
				bodyMap: bodyMap,
			})
		}

		if len(candidates) > 0 {
			recIDs := make([]string, len(candidates))
			mediaSeen := make(map[string]struct{})
			var mediaIDs []string
			for i, cand := range candidates {
				recIDs[i] = cand.row.ID
				for _, mid := range extractMediaIDs(cand.bodyMap) {
					if _, dup := mediaSeen[mid]; !dup {
						mediaSeen[mid] = struct{}{}
						mediaIDs = append(mediaIDs, mid)
					}
				}
			}
			rel, err := s.store.LoadRelated(ctx, recIDs, mediaIDs)
			if err != nil {
				return nil, err
			}
			for _, cand := range candidates {
				item, err := s.serializeMainRecord(cand.row, cand.bodyRaw, cand.bodyMap, user.ID, rel)
				if err != nil {
					return nil, err
				}
				if q.MediaType != "" {
					prefix := q.MediaType + "/"
					matched := false
					for _, m := range item.Media {
						if strings.HasPrefix(m.Mime, prefix) {
							matched = true
							break
						}
					}
					if !matched {
						continue
					}
				}
				result = append(result, item)
			}
		}

		if limit > 0 && len(result) > limit {
			break
		}
		if len(rows) < batchSize {
			break
		}
	}

	if limit > 0 && len(result) > limit {
		result = result[:limit]
	}

	if mergePeriod {
		periodItems, err := s.listPeriodRows(ctx, user.ID, q, limit)
		if err != nil {
			return nil, err
		}
		result = append(result, periodItems...)
		sort.SliceStable(result, func(i, j int) bool {
			if result[i].Created != result[j].Created {
				return result[i].Created > result[j].Created
			}
			return result[i].ID > result[j].ID
		})
		if limit > 0 && len(result) > limit {
			result = result[:limit]
		}
	}

	return result, nil
}

// GetRecord implements GET /api/records/{rid}.
func (s *Service) GetRecord(ctx context.Context, user store.UserRow, rid string) (*model.RecordResponse, error) {
	row, err := s.store.GetMainRecordByID(ctx, rid)
	if err != nil {
		return nil, err
	}
	if row != nil {
		if !isVisibleRow(*row, user.ID) {
			return nil, errNotFound("记录不存在")
		}
		decodedRaw, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
		if err != nil {
			return nil, err
		}
		if row.Kind == "post" {
			_, otherPersonal, err := s.store.GetAlbumLockSets(ctx, user.ID)
			if err != nil {
				return nil, err
			}
			if alb, _ := bodyMap["album"].(string); alb != "" {
				if _, hidden := otherPersonal[alb]; hidden {
					return nil, errNotFound("记录不存在")
				}
			}
		}
		rel, err := s.store.LoadRelated(ctx, []string{row.ID}, extractMediaIDs(bodyMap))
		if err != nil {
			return nil, err
		}
		item, err := s.serializeMainRecord(*row, decodedRaw, bodyMap, user.ID, rel)
		if err != nil {
			return nil, err
		}
		return &item, nil
	}

	prow, err := s.store.GetPeriodRecordByID(ctx, rid)
	if err != nil {
		return nil, err
	}
	if prow == nil {
		return nil, errNotFound("记录不存在")
	}
	decodedRaw, _, err := s.decodeBody(prow.ID, prow.Kind, prow.Body)
	if err != nil {
		return nil, err
	}
	item := serializePeriodRecord(*prow, decodedRaw)
	return &item, nil
}

func (s *Service) listPeriodRows(ctx context.Context, userID string, q RecordsQuery, limit int) ([]model.RecordResponse, error) {
	rows, err := s.store.QueryPeriodRecords(ctx, store.PeriodRecordQuery{
		Trash:      q.Trash,
		UserID:     userID,
		Author:     q.Author,
		HasCursor:  q.Before != 0,
		CursorTime: q.Before,
		CursorID:   q.BeforeID,
		Limit:      limit,
	})
	if err != nil {
		return nil, err
	}
	out := make([]model.RecordResponse, 0, len(rows))
	qLower := strings.ToLower(q.Q)
	for _, row := range rows {
		if !q.Trash && row.Deleted.Valid {
			continue
		}
		decodedRaw, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
		if err != nil {
			return nil, err
		}
		if q.Date != "" {
			day := stringOrEmpty(bodyMap["start"])
			if day == "" {
				day = stringOrEmpty(bodyMap["date"])
			}
			if len(day) > 10 {
				day = day[:10]
			}
			if day != q.Date {
				continue
			}
		}
		if q.Q != "" {
			content := strings.ToLower(stringOrEmpty(bodyMap["content"]))
			if !strings.Contains(content, qLower) {
				continue
			}
		}
		out = append(out, serializePeriodRecord(row, decodedRaw))
	}
	return out, nil
}

func (s *Service) decodeBody(rid, kind, raw string) (json.RawMessage, map[string]any, error) {
	var bodyMap map[string]any
	if err := json.Unmarshal([]byte(raw), &bodyMap); err != nil {
		return nil, nil, fmt.Errorf("decode record body JSON: %w", err)
	}
	if bodyMap == nil {
		bodyMap = map[string]any{}
	}
	if _, isEnc := encryptedKinds[kind]; isEnc {
		if sealedAny, hasSealed := bodyMap["_private_record"]; hasSealed {
			envBytes, err := json.Marshal(sealedAny)
			if err != nil {
				return nil, nil, err
			}
			var env crypto.PrivateRecordEnvelope
			if err := json.Unmarshal(envBytes, &env); err != nil {
				return nil, nil, fmt.Errorf("invalid private record envelope: %w", err)
			}
			plaintext, err := s.keys.DecryptPrivateRecord(rid, kind, env)
			if err != nil {
				return nil, nil, err
			}
			var decodedMap map[string]any
			if err := json.Unmarshal(plaintext, &decodedMap); err != nil {
				return nil, nil, fmt.Errorf("decode decrypted body JSON: %w", err)
			}
			if decodedMap == nil {
				decodedMap = map[string]any{}
			}
			return json.RawMessage(plaintext), decodedMap, nil
		}
	}
	return json.RawMessage(raw), bodyMap, nil
}

func (s *Service) serializeMainRecord(row store.RecordRow, bodyRaw json.RawMessage, bodyMap map[string]any, userID string, rel *store.RelatedData) (model.RecordResponse, error) {
	if _, isPriv := privateKinds[row.Kind]; isPriv && row.Author != userID {
		return model.RecordResponse{}, errNotFound("记录不存在")
	}
	// Legacy period rows remaining in love.db respect body.shared.
	if row.Kind == "period" && row.Author != userID && !isTruthy(bodyMap["shared"]) {
		return model.RecordResponse{}, errNotFound("记录不存在")
	}

	outBody := bodyRaw
	if row.Kind == "personal_wish" {
		outBody = s.serializePersonalWishBody(row.Author, userID, bodyMap)
	}

	var deleted *model.JSONFloat
	if row.Deleted.Valid {
		v := model.JSONFloat(row.Deleted.Float64)
		deleted = &v
	}
	var published *model.JSONFloat
	if row.Published.Valid {
		v := model.JSONFloat(row.Published.Float64)
		published = &v
	}
	var clientID *string
	if row.ClientID.Valid {
		v := row.ClientID.String
		clientID = &v
	}

	likes := rel.Likes[row.ID]
	if likes == nil {
		likes = []string{}
	}
	comments := rel.Comments[row.ID]
	if comments == nil {
		comments = []model.Comment{}
	}

	resp := model.RecordResponse{
		ID:           row.ID,
		Kind:         row.Kind,
		Author:       row.Author,
		Body:         outBody,
		Created:      model.JSONFloat(row.Created),
		Updated:      model.JSONFloat(row.Updated),
		Deleted:      deleted,
		HasPublished: true,
		Published:    published,
		ClientID:     clientID,
		Likes:        likes,
		Comments:     comments,
		Media:        make([]model.MediaSummary, 0),
	}

	if row.Kind == "question" {
		allAnswers := rel.Answers[row.ID]
		visibleAnswers := make([]model.Answer, 0, len(allAnswers))
		if len(allAnswers) == 2 {
			visibleAnswers = append(visibleAnswers, allAnswers...)
		} else {
			for _, a := range allAnswers {
				if a.Author == userID {
					visibleAnswers = append(visibleAnswers, a)
				}
			}
		}
		resp.HasAnswers = true
		resp.Answers = visibleAnswers
		resp.AnswerCount = len(allAnswers)
	}

	if row.Kind == "habit" {
		checks := rel.Checks[row.ID]
		if checks == nil {
			checks = []model.Check{}
		}
		resp.HasChecks = true
		resp.Checks = checks
	}

	for _, mid := range extractMediaIDs(bodyMap) {
		if m, ok := rel.Media[mid]; ok {
			resp.Media = append(resp.Media, m)
		}
	}

	return resp, nil
}

func (s *Service) serializePersonalWishBody(authorID, userID string, stored map[string]any) json.RawMessage {
	title := stringOrEmpty(stored["title"])
	isAuthor := authorID == userID
	result := map[string]any{
		"title":  title,
		"locked": true,
	}

	var sealedForMe string
	if isAuthor {
		sealedForMe = stringOrEmpty(stored["owner_sealed"])
	} else if readers, ok := stored["readers_sealed"].(map[string]any); ok {
		sealedForMe = stringOrEmpty(readers[userID])
	}

	if sealedForMe != "" {
		if content, err := s.keys.OpenOwnerSealed(sealedForMe); err == nil {
			result["locked"] = false
			result["content"] = content
		}
	}
	if isAuthor {
		if sealed, ok := stored["sealed"]; ok && sealed != nil {
			result["sealed"] = sealed
		} else {
			result["sealed"] = map[string]any{}
		}
	}
	raw, _ := json.Marshal(result)
	return raw
}

func serializePeriodRecord(row store.PeriodRow, bodyRaw json.RawMessage) model.RecordResponse {
	var deleted *model.JSONFloat
	if row.Deleted.Valid {
		v := model.JSONFloat(row.Deleted.Float64)
		deleted = &v
	}
	var clientID *string
	if row.ClientID.Valid {
		v := row.ClientID.String
		clientID = &v
	}
	return model.RecordResponse{
		ID:           row.ID,
		Kind:         row.Kind,
		Author:       row.Author,
		Body:         bodyRaw,
		Created:      model.JSONFloat(row.Created),
		Updated:      model.JSONFloat(row.Updated),
		Deleted:      deleted,
		HasPublished: false,
		ClientID:     clientID,
		Likes:        []string{},
		Comments:     []model.Comment{},
		Media:        []model.MediaSummary{},
	}
}

type sortablePhoto struct {
	item              model.PhotoItem
	created, lat, lng float64
	takenAt           sql.NullFloat64
}

// Apply album visibility before any filtering by ID, location or digest.
func (s *Service) photoCandidates(ctx context.Context, user store.UserRow, album string) ([]sortablePhoto, error) {
	// Only retain the two users' default galleries. Map filtering and pagination
	// mutate slices in place, so no caller receives the cached backing array.
	if album != "" || user.ID == "" {
		return s.loadPhotos(ctx, user, album)
	}
	s.photoMu.Lock()
	defer s.photoMu.Unlock()
	version, ok := s.store.PhotoVersion(ctx)
	if !ok {
		s.galleries = nil
		return s.loadPhotos(ctx, user, album)
	}
	if version != s.photoVersion {
		s.galleries = nil
		s.photoVersion = version
	}
	if items, ok := s.galleries[user.ID]; ok {
		return slices.Clone(items), nil
	}
	items, err := s.loadPhotos(ctx, user, album)
	if err != nil {
		return nil, err
	}
	// A relevant commit during the scan invalidates this pre-scan version on the next read.
	if len(items) <= 50000 {
		if s.galleries == nil || len(s.galleries) >= 2 {
			s.galleries = make(map[string][]sortablePhoto)
		}
		s.galleries[user.ID] = slices.Clone(items)
	}
	return items, nil
}

func (s *Service) loadPhotos(ctx context.Context, user store.UserRow, album string) ([]sortablePhoto, error) {
	refs, mediaMap, err := s.store.VisiblePhotos(ctx, user.ID, album)
	if err != nil {
		return nil, err
	}

	items := make([]sortablePhoto, 0, len(refs))
	for _, ref := range refs {
		m, ok := mediaMap[ref.MediaID]
		if !ok {
			continue
		}
		var preview *string
		if m.Preview.Valid {
			p := m.Preview.String
			preview = &p
		}
		var takenAt *model.JSONFloat
		if m.TakenAt.Valid {
			t := model.JSONFloat(m.TakenAt.Float64)
			takenAt = &t
		}
		items = append(items, sortablePhoto{
			item: model.PhotoItem{
				ID:       m.ID,
				Name:     m.Name,
				Mime:     m.Mime,
				Owner:    m.Owner,
				Status:   m.Status,
				Preview:  preview,
				RecordID: ref.RecordID,
				Date:     ref.Date,
				Caption:  ref.Caption,
				Created:  model.JSONFloat(m.Created),
				TakenAt:  takenAt,
				HasGPS:   m.GPSLat.Valid && m.GPSLng.Valid,
			},
			lat:     m.GPSLat.Float64,
			lng:     m.GPSLng.Float64,
			created: m.Created,
			takenAt: m.TakenAt,
		})
	}

	return items, nil
}

func sortPhotos(items []sortablePhoto, sortMode string) {
	sort.Slice(items, func(i, j int) bool {
		a, b := items[i], items[j]
		if sortMode == "taken" {
			aHT, bHT := 0, 0
			aT, bT := -1.0, -1.0
			if a.takenAt.Valid {
				aHT = 1
				aT = a.takenAt.Float64
			}
			if b.takenAt.Valid {
				bHT = 1
				bT = b.takenAt.Float64
			}
			if aHT != bHT {
				return aHT > bHT
			}
			if aT != bT {
				return aT > bT
			}
		}
		if a.created != b.created {
			return a.created > b.created
		}
		return a.item.ID < b.item.ID
	})
}

// ListPhotos implements GET /api/photos.
// Returns []model.PhotoItem when limit==0, or *model.PhotosPagedResponse when limit>0.
func (s *Service) ListPhotos(ctx context.Context, user store.UserRow, q PhotosQuery) (any, error) {
	sortMode := q.Sort
	if sortMode != "upload" && sortMode != "taken" {
		return nil, errValidation("sort 只支持 upload / taken")
	}

	limit := q.Limit
	if limit < 0 {
		limit = 0
	} else if limit > 200 {
		limit = 200
	}

	items, err := s.photoCandidates(ctx, user, q.Album)
	if err != nil {
		return nil, err
	}
	if len(items) == 0 {
		if limit == 0 {
			return []model.PhotoItem{}, nil
		}
		return &model.PhotosPagedResponse{Items: []model.PhotoItem{}, NextCursor: nil, HasMore: false, Total: 0}, nil
	}

	sortPhotos(items, sortMode)

	if limit == 0 {
		out := make([]model.PhotoItem, len(items))
		for i, sp := range items {
			out[i] = sp.item
		}
		return out, nil
	}

	totalAll := len(items)
	if q.Cursor != "" {
		cur, err := decodePhotoCursor(q.Cursor)
		if err != nil {
			return nil, errValidation("游标格式无效")
		}
		if cur.S != "" && cur.S != sortMode {
			return nil, errValidation("cursor 与 sort 不匹配")
		}
		filtered := items[:0]
		for _, sp := range items {
			if isAfterPhotoCursor(sp.created, sp.takenAt, sp.item.ID, sortMode, cur) {
				filtered = append(filtered, sp)
			}
		}
		items = filtered
	}

	hasMore := len(items) > limit
	pageCount := len(items)
	if pageCount > limit {
		pageCount = limit
	}
	page := make([]model.PhotoItem, pageCount)
	for i := 0; i < pageCount; i++ {
		page[i] = items[i].item
	}
	var nextCursor *string
	if hasMore && pageCount > 0 {
		last := items[pageCount-1]
		encoded := encodePhotoCursor(sortMode, last.created, last.takenAt, last.item.ID)
		nextCursor = &encoded
	}

	return &model.PhotosPagedResponse{
		Items:      page,
		NextCursor: nextCursor,
		HasMore:    hasMore,
		Total:      totalAll,
	}, nil
}

type photoCursor struct {
	S  string           `json:"s"`
	HT int              `json:"ht"`
	T  *model.JSONFloat `json:"t"`
	C  model.JSONFloat  `json:"c"`
	ID string           `json:"id"`
}

func encodePhotoCursor(sortMode string, created float64, takenAt sql.NullFloat64, id string) string {
	cur := photoCursor{
		S:  sortMode,
		HT: 0,
		C:  model.JSONFloat(created),
		ID: id,
	}
	if takenAt.Valid {
		cur.HT = 1
		v := model.JSONFloat(takenAt.Float64)
		cur.T = &v
	}
	raw, _ := json.Marshal(cur)
	return base64.RawURLEncoding.EncodeToString(raw)
}

func decodePhotoCursor(encoded string) (*photoCursor, error) {
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(encoded, "="))
	if err != nil {
		return nil, err
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil || obj == nil {
		return nil, errors.New("invalid cursor json")
	}
	cur := &photoCursor{}
	if s, ok := obj["s"].(string); ok {
		cur.S = s
	}
	if id, ok := obj["id"].(string); ok {
		cur.ID = id
	} else if obj["id"] != nil {
		cur.ID = fmt.Sprint(obj["id"])
	}
	if cRaw, exists := obj["c"]; exists && cRaw != nil {
		cVal, err := toFiniteFloat(cRaw)
		if err != nil {
			return nil, err
		}
		cur.C = model.JSONFloat(cVal)
	}
	if htRaw, exists := obj["ht"]; exists && htRaw != nil {
		htVal, err := toInt(htRaw)
		if err != nil {
			return nil, err
		}
		cur.HT = htVal
	}
	if tRaw, exists := obj["t"]; exists && tRaw != nil {
		tVal, err := toFiniteFloat(tRaw)
		if err != nil {
			return nil, err
		}
		cur.T = (*model.JSONFloat)(&tVal)
	}
	return cur, nil
}

func isAfterPhotoCursor(created float64, takenAt sql.NullFloat64, id string, sortMode string, cur *photoCursor) bool {
	if sortMode != "taken" {
		if -created != -float64(cur.C) {
			return -created > -float64(cur.C)
		}
		return id > cur.ID
	}
	itemHT := 0
	if takenAt.Valid {
		itemHT = 1
	}
	if cur.HT == 1 {
		curT := -1.0
		if cur.T != nil {
			curT = float64(*cur.T)
		}
		if itemHT == 1 {
			itemT := takenAt.Float64
			if -itemT != -curT {
				return -itemT > -curT
			}
			if -created != -float64(cur.C) {
				return -created > -float64(cur.C)
			}
			return id > cur.ID
		}
		return true
	}
	if itemHT == 1 {
		return false
	}
	if -created != -float64(cur.C) {
		return -created > -float64(cur.C)
	}
	return id > cur.ID
}

// ListNotices implements GET /api/notices.
func (s *Service) ListNotices(ctx context.Context, user store.UserRow) ([]model.Notice, error) {
	return s.store.ListNotices(ctx, user.ID, 200)
}

func isVisibleRow(row store.RecordRow, userID string) bool {
	if row.Deleted.Valid {
		return false
	}
	if _, isPriv := privateKinds[row.Kind]; isPriv {
		return row.Author == userID
	}
	if row.Kind == "album" {
		var body map[string]any
		if err := json.Unmarshal([]byte(row.Body), &body); err == nil && body != nil {
			if body["lock_mode"] == "personal" {
				return row.Author == userID
			}
		}
	}
	if row.Kind == "ledger" {
		var body map[string]any
		if err := json.Unmarshal([]byte(row.Body), &body); err == nil && body != nil {
			if body["scope"] == "personal" {
				return row.Author == userID
			}
		}
	}
	return true
}

func matchesRecordSearch(kind string, body map[string]any, queryLower string) bool {
	searchable := stringOrEmpty(body["content"]) + stringOrEmpty(body["title"])
	if kind == "chat" {
		if isTruthy(body["recalled"]) {
			return false
		}
		if reply, ok := body["reply_to"].(map[string]any); ok {
			searchable += " " + stringOrEmpty(reply["text"])
		}
	}
	return strings.Contains(strings.ToLower(searchable), queryLower)
}

func extractMediaIDs(body map[string]any) []string {
	switch raw := body["media"].(type) {
	case []string:
		return raw
	case []any:
		if len(raw) == 0 {
			return nil
		}
		out := make([]string, 0, len(raw))
		for _, entry := range raw {
			if mid, ok := entry.(string); ok {
				out = append(out, mid)
			}
		}
		return out
	default:
		return nil
	}
}

func splitNonEmpty(raw string) []string {
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func anyPrivateKind(kinds []string) bool {
	for _, k := range kinds {
		if _, ok := privateKinds[k]; ok {
			return true
		}
	}
	return false
}

func stringOrEmpty(v any) string {
	if v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return fmt.Sprint(v)
}

func isTruthy(v any) bool {
	switch x := v.(type) {
	case nil:
		return false
	case bool:
		return x
	case float64:
		return x != 0
	case int:
		return x != 0
	case int64:
		return x != 0
	case string:
		return x != ""
	case []any:
		return len(x) > 0
	case map[string]any:
		return len(x) > 0
	default:
		return true
	}
}

func toFiniteFloat(v any) (float64, error) {
	var f float64
	switch x := v.(type) {
	case float64:
		f = x
	case int:
		f = float64(x)
	case string:
		var err error
		f, err = strconv.ParseFloat(x, 64)
		if err != nil {
			return 0, err
		}
	default:
		return 0, errors.New("not a float")
	}
	if math.IsNaN(f) || math.IsInf(f, 0) {
		return 0, errors.New("non-finite float")
	}
	return f, nil
}

func toInt(v any) (int, error) {
	switch x := v.(type) {
	case float64:
		return int(x), nil
	case int:
		return x, nil
	case string:
		return strconv.Atoi(x)
	default:
		return 0, errors.New("not an int")
	}
}
