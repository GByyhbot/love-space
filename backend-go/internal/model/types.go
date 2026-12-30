package model

import (
	"encoding/json"
	"fmt"
	"math"
	"strconv"
	"strings"
)

// JSONFloat always marshals with a decimal point or exponent so Python json.loads
// decodes SQLite REAL columns as float, matching Python json.dumps type-for-type.
type JSONFloat float64

func (f JSONFloat) MarshalJSON() ([]byte, error) {
	v := float64(f)
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil, fmt.Errorf("non-finite float %v", v)
	}
	// Python repr uses fixed notation for exponents -4 through 15.
	format := byte('f')
	if a := math.Abs(v); a >= 1e16 || (a != 0 && a < 1e-4) {
		format = 'e'
	}
	s := strconv.FormatFloat(v, format, -1, 64)
	if !strings.ContainsAny(s, ".eE") {
		s += ".0"
	}
	return []byte(s), nil
}

// PublicUser matches app/account_routes.py:public_user().
// Note: admin is serialized as integer (0/1), NOT boolean, matching SQLite/Python.
type PublicUser struct {
	ID         string `json:"id"`
	Username   string `json:"username"`
	Name       string `json:"name"`
	Admin      int    `json:"admin"`
	Avatar     string `json:"avatar"`
	BubbleSkin string `json:"bubble_skin"`
	BubbleFg   string `json:"bubble_fg"`
	BubbleSwap *bool  `json:"bubble_swap"`
}

// MeResponse matches GET /api/me.
type MeResponse struct {
	User       PublicUser      `json:"user"`
	Users      []PublicUser    `json:"users"`
	Space      json.RawMessage `json:"space"`
	Unread     int             `json:"unread"`
	ChatUnread int             `json:"chat_unread"`
	NtfyTopic  *string         `json:"ntfy_topic"`
	NtfyServer *string         `json:"ntfy_server"`
}

// Comment matches rows from the comments table.
type Comment struct {
	ID       string    `json:"id"`
	RecordID string    `json:"record_id"`
	Author   string    `json:"author"`
	Content  string    `json:"content"`
	Created  JSONFloat `json:"created"`
}

// Answer matches rows from the answers table.
type Answer struct {
	RecordID string `json:"record_id"`
	Author   string `json:"author"`
	Content  string `json:"content"`
}

// Check matches rows from the checks table.
type Check struct {
	RecordID string `json:"record_id"`
	Author   string `json:"author"`
	Day      string `json:"day"`
}

// MediaSummary matches the 6-field projection in app/serializers.py.
type MediaSummary struct {
	ID      string  `json:"id"`
	Name    string  `json:"name"`
	Mime    string  `json:"mime"`
	Size    int64   `json:"size"`
	Status  string  `json:"status"`
	Preview *string `json:"preview"`
}

// RecordResponse matches serialized records from both love.db and period.db.
// love.db rows always include "published" (even when null); period.db rows omit it.
type RecordResponse struct {
	ID           string          `json:"id"`
	Kind         string          `json:"kind"`
	Author       string          `json:"author"`
	Body         json.RawMessage `json:"body"`
	Created      JSONFloat       `json:"created"`
	Updated      JSONFloat       `json:"updated"`
	Deleted      *JSONFloat      `json:"deleted"`
	HasPublished bool            `json:"-"`
	Published    *JSONFloat      `json:"-"`
	ClientID     *string         `json:"client_id"`
	Likes        []string        `json:"likes"`
	Comments     []Comment       `json:"comments"`
	HasAnswers   bool            `json:"-"`
	Answers      []Answer        `json:"-"`
	AnswerCount  int             `json:"-"`
	HasChecks    bool            `json:"-"`
	Checks       []Check         `json:"-"`
	Media        []MediaSummary  `json:"media"`
}

func (r RecordResponse) MarshalJSON() ([]byte, error) {
	likes := r.Likes
	if likes == nil {
		likes = []string{}
	}
	comments := r.Comments
	if comments == nil {
		comments = []Comment{}
	}
	media := r.Media
	if media == nil {
		media = []MediaSummary{}
	}
	body := r.Body
	if len(body) == 0 {
		body = json.RawMessage(`{}`)
	}

	m := map[string]any{
		"id":        r.ID,
		"kind":      r.Kind,
		"author":    r.Author,
		"body":      body,
		"created":   r.Created,
		"updated":   r.Updated,
		"deleted":   r.Deleted,
		"client_id": r.ClientID,
		"likes":     likes,
		"comments":  comments,
		"media":     media,
	}
	if r.HasPublished {
		m["published"] = r.Published
	}
	if r.HasAnswers {
		answers := r.Answers
		if answers == nil {
			answers = []Answer{}
		}
		m["answers"] = answers
		m["answer_count"] = r.AnswerCount
	}
	if r.HasChecks {
		checks := r.Checks
		if checks == nil {
			checks = []Check{}
		}
		m["checks"] = checks
	}
	return json.Marshal(m)
}

// PhotoItem matches items returned by GET /api/photos.
// Date and Caption use any so absent keys default to "" while explicit JSON null is preserved.
type PhotoItem struct {
	ID       string     `json:"id"`
	Name     string     `json:"name"`
	Mime     string     `json:"mime"`
	Owner    string     `json:"owner"`
	Status   string     `json:"status"`
	Preview  *string    `json:"preview"`
	RecordID string     `json:"record_id"`
	Date     any        `json:"date"`
	Caption  any        `json:"caption"`
	Created  JSONFloat  `json:"created"`
	TakenAt  *JSONFloat `json:"taken_at"`
	HasGPS   bool       `json:"has_gps"`
}

// PhotosPagedResponse matches GET /api/photos when limit > 0.
type PhotosPagedResponse struct {
	Items      []PhotoItem `json:"items"`
	NextCursor *string     `json:"next_cursor"`
	HasMore    bool        `json:"has_more"`
	Total      int         `json:"total"`
}

// Notice matches rows returned by GET /api/notices.
// Note: seen is integer (0/1), NOT boolean, matching SQLite/Python.
type Notice struct {
	ID       string    `json:"id"`
	UserID   string    `json:"user_id"`
	Event    string    `json:"event"`
	Title    string    `json:"title"`
	RecordID *string   `json:"record_id"`
	Created  JSONFloat `json:"created"`
	Seen     int       `json:"seen"`
	Dedupe   *string   `json:"dedupe"`
}

// ErrorResponse matches FastAPI's {"detail": "..."} error shape.
type ErrorResponse struct {
	Detail string `json:"detail"`
}

// ValidationErrorItem matches app/validation.py:sanitized_errors().
type ValidationErrorItem struct {
	Loc  []string `json:"loc"`
	Type string   `json:"type"`
	Msg  string   `json:"msg"`
}

// ValidationErrorResponse matches app/validation.py:validation_exception_handler().
type ValidationErrorResponse struct {
	Detail string                `json:"detail"`
	Errors []ValidationErrorItem `json:"errors"`
}

// DashboardMonth matches monthly buckets returned by GET /api/dashboard.
type DashboardMonth struct {
	Month string `json:"month"`
	Count int    `json:"count"`
}

// DashboardResponse matches GET /api/dashboard.
type DashboardResponse struct {
	Total        int              `json:"total"`
	ByKind       map[string]int   `json:"by_kind"`
	Months       []DashboardMonth `json:"months"`
	Moods        map[string]int   `json:"moods"`
	Likes        int              `json:"likes"`
	Comments     int              `json:"comments"`
	Photos       int              `json:"photos"`
	DaysTogether *int             `json:"days_together"`
	WishesTotal  int              `json:"wishes_total"`
	WishesDone   int              `json:"wishes_done"`
}

// AlbumLockStatusResponse matches GET /api/album-lock/status.
type AlbumLockStatusResponse struct {
	SharedConfigured   bool `json:"shared_configured"`
	PersonalConfigured bool `json:"personal_configured"`
}

// MediaImageItem matches GET /api/media/images.
type MediaImageItem struct {
	ID      string    `json:"id"`
	Name    string    `json:"name"`
	Created JSONFloat `json:"created"`
}

// MediaVideoItem matches GET /api/media/videos.
type MediaVideoItem struct {
	ID      string    `json:"id"`
	Name    string    `json:"name"`
	Created JSONFloat `json:"created"`
	Status  string    `json:"status"`
}

// BubbleGroup matches each group in GET /api/bubbles.
type BubbleGroup struct {
	ID    string   `json:"id"`
	Count int      `json:"count"`
	Items []string `json:"items"`
}

// BubbleListResponse matches GET /api/bubbles.
type BubbleListResponse struct {
	Groups []BubbleGroup `json:"groups"`
}
