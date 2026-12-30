package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"

	_ "modernc.org/sqlite"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

var (
	// ErrDBUnavailable indicates love.db is missing, unreadable, or missing required tables.
	ErrDBUnavailable = errors.New("数据库不可用")

	requiredMainTables = []string{
		"users", "sessions", "settings", "records", "media",
		"likes", "comments", "answers", "checks", "notices",
	}
)

// UserRow represents a row from the users table.
type UserRow struct {
	ID         string
	Username   string
	Name       string
	Admin      int
	Avatar     string
	BubbleSkin string
	BubbleFg   string
	BubbleSwap sql.NullInt64
}

// RecordRow represents a row from the records table in love.db.
type RecordRow struct {
	ID        string
	Kind      string
	Author    string
	Body      string
	Created   float64
	Updated   float64
	Deleted   sql.NullFloat64
	Published sql.NullFloat64
	ClientID  sql.NullString
}

// PeriodRow represents a row from the period table in period.db.
type PeriodRow struct {
	ID       string
	Kind     string
	Author   string
	Body     string
	Created  float64
	Updated  float64
	Deleted  sql.NullFloat64
	ClientID sql.NullString
}

// MainRecordQuery defines parameterized filters for querying records in love.db.
type MainRecordQuery struct {
	Trash            bool
	UserID           string
	Kinds            []string
	Excluded         []string
	Author           string
	ExcludeAlbumOnly bool
	DateInSQL        string
	HasCursor        bool
	CursorTime       float64
	CursorID         string
	BatchSize        int
}

// PeriodRecordQuery defines parameterized filters for querying period.db.
type PeriodRecordQuery struct {
	Trash      bool
	UserID     string
	Author     string
	HasCursor  bool
	CursorTime float64
	CursorID   string
	Limit      int
}

// RelatedData holds batch-loaded likes, comments, answers, checks, and media.
type RelatedData struct {
	Likes    map[string][]string
	Comments map[string][]model.Comment
	Answers  map[string][]model.Answer
	Checks   map[string][]model.Check
	Media    map[string]model.MediaSummary
}

// PhotoRef represents a deduplicated post->media reference.
type PhotoRef struct {
	MediaID  string
	RecordID string
	Date     any
	Caption  any
}

// PhotoMediaRow holds media columns needed for GET /api/photos.
type PhotoMediaRow struct {
	ID      string
	Name    string
	Mime    string
	Owner   string
	Status  string
	Preview sql.NullString
	Created float64
	TakenAt sql.NullFloat64
	GPSLat  sql.NullFloat64
	GPSLng  sql.NullFloat64
}

// Store keeps both database pools read-only. EnsurePushTopic is the only writer.
type Store struct {
	dataDir    string
	mainPath   string
	periodPath string
	mainDB     *sql.DB

	periodMu    sync.RWMutex
	periodDB    *sql.DB
	periodTable bool

	writeMu       sync.Mutex
	writeDB       *sql.DB
	periodWriteMu sync.Mutex
	periodWriteDB *sql.DB

	onCommitMu sync.RWMutex
	onCommitFn func()
}

// SetOnWriteCommit registers a callback invoked after any successful SQLite write commit.
func (s *Store) SetOnWriteCommit(fn func()) {
	s.onCommitMu.Lock()
	s.onCommitFn = fn
	s.onCommitMu.Unlock()
}

func (s *Store) notifyWriteCommit() {
	s.onCommitMu.RLock()
	fn := s.onCommitFn
	s.onCommitMu.RUnlock()
	if fn != nil {
		fn()
	}
}

func sqliteFileURL(absPath string) url.URL {
	slash := filepath.ToSlash(absPath)
	if !strings.HasPrefix(slash, "/") {
		// Windows drive letter path (e.g. D:/foo/love.db) -> file:///D:/foo/love.db
		slash = "/" + slash
	}
	return url.URL{
		Scheme: "file",
		Path:   slash,
	}
}

func buildReadOnlyDSN(absPath string) string {
	u := sqliteFileURL(absPath)
	q := u.Query()
	q.Set("mode", "ro")
	q.Add("_pragma", "query_only(ON)")
	q.Add("_pragma", "busy_timeout(5000)")
	u.RawQuery = q.Encode()
	return u.String()
}

func openReadOnlySQLite(absPath string) (*sql.DB, error) {
	info, err := os.Stat(absPath)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrDBUnavailable, err)
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%w: not a regular file", ErrDBUnavailable)
	}
	db, err := sql.Open("sqlite", buildReadOnlyDSN(absPath))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrDBUnavailable, err)
	}
	db.SetMaxOpenConns(8)
	db.SetMaxIdleConns(8)
	return db, nil
}

// Open opens love.db (required) and period.db (optional, if already present) in strictly read-only mode.
// It never creates any database file or directory.
func Open(ctx context.Context, dataDir string) (*Store, error) {
	mainPath := filepath.Join(dataDir, "love.db")
	mainDB, err := openReadOnlySQLite(mainPath)
	if err != nil {
		return nil, err
	}
	s := &Store{
		dataDir:    dataDir,
		mainPath:   mainPath,
		periodPath: filepath.Join(dataDir, "period.db"),
		mainDB:     mainDB,
	}
	if err := s.HealthCheck(ctx); err != nil {
		_ = mainDB.Close()
		return nil, err
	}
	// Optional period.db: open only if it already exists; never create.
	_ = s.tryOpenPeriodDB(ctx)
	return s, nil
}

func (s *Store) tryOpenPeriodDB(ctx context.Context) error {
	s.periodMu.RLock()
	if s.periodDB != nil {
		s.periodMu.RUnlock()
		return nil
	}
	s.periodMu.RUnlock()

	info, err := os.Stat(s.periodPath)
	if err != nil || !info.Mode().IsRegular() {
		return err
	}

	s.periodMu.Lock()
	defer s.periodMu.Unlock()
	if s.periodDB != nil {
		return nil
	}
	pdb, err := openReadOnlySQLite(s.periodPath)
	if err != nil {
		return err
	}
	var name string
	err = pdb.QueryRowContext(ctx, "SELECT name FROM sqlite_master WHERE type='table' AND name='period'").Scan(&name)
	if err != nil {
		_ = pdb.Close()
		return err
	}
	s.periodDB = pdb
	s.periodTable = true
	return nil
}

// Close closes open database pools.
func (s *Store) Close() error {
	var firstErr error
	if s.mainDB != nil {
		if err := s.mainDB.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	s.periodMu.Lock()
	pdb := s.periodDB
	s.periodDB = nil
	s.periodTable = false
	s.periodMu.Unlock()
	if pdb != nil {
		if err := pdb.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	s.writeMu.Lock()
	wdb := s.writeDB
	s.writeDB = nil
	s.writeMu.Unlock()
	if wdb != nil {
		if err := wdb.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	s.periodWriteMu.Lock()
	pwdb := s.periodWriteDB
	s.periodWriteDB = nil
	s.periodWriteMu.Unlock()
	if pwdb != nil {
		if err := pwdb.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// HealthCheck verifies love.db exists, answers SELECT 1, and contains all required tables.
func (s *Store) HealthCheck(ctx context.Context) error {
	if s == nil || s.mainDB == nil {
		return ErrDBUnavailable
	}
	info, err := os.Stat(s.mainPath)
	if err != nil || !info.Mode().IsRegular() {
		return ErrDBUnavailable
	}
	var one int
	if err := s.mainDB.QueryRowContext(ctx, "SELECT 1").Scan(&one); err != nil {
		return fmt.Errorf("%w: %v", ErrDBUnavailable, err)
	}
	rows, err := s.mainDB.QueryContext(ctx, "SELECT name FROM sqlite_master WHERE type='table'")
	if err != nil {
		return fmt.Errorf("%w: %v", ErrDBUnavailable, err)
	}
	defer rows.Close()

	present := make(map[string]struct{}, 32)
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return fmt.Errorf("%w: %v", ErrDBUnavailable, err)
		}
		present[name] = struct{}{}
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("%w: %v", ErrDBUnavailable, err)
	}
	for _, tbl := range requiredMainTables {
		if _, ok := present[tbl]; !ok {
			return fmt.Errorf("%w: missing table %s", ErrDBUnavailable, tbl)
		}
	}
	return nil
}

// MainDB exposes the read-only *sql.DB solely for internal store verification tests.
func (s *Store) MainDB() *sql.DB {
	return s.mainDB
}

// AuthenticateSession validates a hashed session token against sessions + users.
func (s *Store) AuthenticateSession(ctx context.Context, tokenHash string, nowSec float64) (*UserRow, error) {
	var u UserRow
	err := s.mainDB.QueryRowContext(ctx,
		`SELECT u.id, u.username, u.name, u.admin, u.avatar, u.bubble_skin, u.bubble_fg, u.bubble_swap
		 FROM users u
		 JOIN sessions s ON s.user_id = u.id
		 WHERE s.token = ? AND s.expires > ?`,
		tokenHash, nowSec,
	).Scan(&u.ID, &u.Username, &u.Name, &u.Admin, &u.Avatar, &u.BubbleSkin, &u.BubbleFg, &u.BubbleSwap)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &u, nil
}

// ListUsers returns all users in table scan order matching Python `SELECT * FROM users`.
func (s *Store) ListUsers(ctx context.Context) ([]UserRow, error) {
	rows, err := s.mainDB.QueryContext(ctx,
		`SELECT id, username, name, admin, avatar, bubble_skin, bubble_fg, bubble_swap FROM users`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]UserRow, 0, 2)
	for rows.Next() {
		var u UserRow
		if err := rows.Scan(&u.ID, &u.Username, &u.Name, &u.Admin, &u.Avatar, &u.BubbleSkin, &u.BubbleFg, &u.BubbleSwap); err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

// GetSettingRaw returns the raw JSON value stored under key in settings.
func (s *Store) GetSettingRaw(ctx context.Context, key string) ([]byte, bool, error) {
	var raw string
	err := s.mainDB.QueryRowContext(ctx, `SELECT value FROM settings WHERE key = ?`, key).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	return []byte(raw), true, nil
}

// CountUnreadNotices returns total unread notices and chat unread notices for userID.
func (s *Store) CountUnreadNotices(ctx context.Context, userID string) (unread int, chatUnread int, err error) {
	err = s.mainDB.QueryRowContext(ctx,
		`SELECT count(*) FROM notices WHERE user_id = ? AND seen = 0`, userID,
	).Scan(&unread)
	if err != nil {
		return 0, 0, err
	}
	err = s.mainDB.QueryRowContext(ctx,
		`SELECT count(*) FROM notices WHERE user_id = ? AND seen = 0 AND event = 'chat'`, userID,
	).Scan(&chatUnread)
	if err != nil {
		return 0, 0, err
	}
	return unread, chatUnread, nil
}

// GetPushTopic returns the existing push topic for userID without creating one.
func (s *Store) GetPushTopic(ctx context.Context, userID string) (string, bool, error) {
	var topic string
	err := s.mainDB.QueryRowContext(ctx, `SELECT topic FROM push_topics WHERE user_id = ?`, userID).Scan(&topic)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return topic, true, nil
}

// GetAlbumLockSets matches app/album_routes.py:_album_lock_sets().
func (s *Store) GetAlbumLockSets(ctx context.Context, userID string) (locked map[string]struct{}, otherPersonal map[string]struct{}, err error) {
	return albumLockSets(ctx, s.mainDB, userID)
}

type albumReader interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
}

func albumLockSets(ctx context.Context, db albumReader, userID string) (locked, otherPersonal map[string]struct{}, err error) {
	locked = make(map[string]struct{})
	otherPersonal = make(map[string]struct{})

	rows, err := db.QueryContext(ctx,
		`SELECT id, author, body FROM records WHERE kind = 'album' AND deleted IS NULL`)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	for rows.Next() {
		var id, author, bodyStr string
		if err := rows.Scan(&id, &author, &bodyStr); err != nil {
			return nil, nil, err
		}
		var body map[string]any
		if err := json.Unmarshal([]byte(bodyStr), &body); err != nil || body == nil {
			continue
		}
		mode, _ := body["lock_mode"].(string)
		if mode == "shared" || mode == "personal" {
			locked[id] = struct{}{}
			if mode == "personal" && userID != "" && author != userID {
				otherPersonal[id] = struct{}{}
			}
		}
	}
	return locked, otherPersonal, rows.Err()
}

// CountPendingPeriodInMain mirrors app/period.py:pending_count().
func (s *Store) CountPendingPeriodInMain(ctx context.Context) (int, error) {
	var count int
	err := s.mainDB.QueryRowContext(ctx, `SELECT count(*) FROM records WHERE kind = 'period'`).Scan(&count)
	return count, err
}

// QueryMainRecordsBatch fetches one keyset-paginated batch from love.db records table.
func (s *Store) QueryMainRecordsBatch(ctx context.Context, q MainRecordQuery) ([]RecordRow, error) {
	var clauses []string
	var args []any

	if q.Trash {
		clauses = append(clauses, "author = ?", "deleted IS NOT NULL")
		args = append(args, q.UserID)
	} else {
		clauses = append(clauses, "deleted IS NULL")
		if len(q.Kinds) == 0 {
			clauses = append(clauses, "kind NOT IN ('diary','draft','surprise')")
		}
	}
	if len(q.Kinds) > 0 {
		clauses = append(clauses, "kind IN ("+placeholders(len(q.Kinds))+")")
		for _, k := range q.Kinds {
			args = append(args, k)
		}
	}
	if q.ExcludeAlbumOnly {
		clauses = append(clauses, "json_extract(body,'$.album_only') IS NOT 1")
	}
	if len(q.Excluded) > 0 {
		clauses = append(clauses, "kind NOT IN ("+placeholders(len(q.Excluded))+")")
		for _, k := range q.Excluded {
			args = append(args, k)
		}
	}
	if q.Author != "" {
		clauses = append(clauses, "author = ?")
		args = append(args, q.Author)
	}
	if q.DateInSQL != "" {
		clauses = append(clauses, "json_extract(body,'$.date') = ?")
		args = append(args, q.DateInSQL)
	}
	if q.HasCursor {
		clauses = append(clauses, "(created < ? OR (created = ? AND id < ?))")
		args = append(args, q.CursorTime, q.CursorTime, q.CursorID)
	}

	query := "SELECT id, kind, author, body, created, updated, deleted, published, client_id FROM records WHERE " +
		strings.Join(clauses, " AND ") + " ORDER BY created DESC, id DESC LIMIT ?"
	args = append(args, q.BatchSize)

	rows, err := s.mainDB.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []RecordRow
	for rows.Next() {
		var r RecordRow
		if err := rows.Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.Published, &r.ClientID); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// GetMainRecordByID fetches a single record from love.db by id.
func (s *Store) GetMainRecordByID(ctx context.Context, rid string) (*RecordRow, error) {
	var r RecordRow
	err := s.mainDB.QueryRowContext(ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id FROM records WHERE id = ?`,
		rid,
	).Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.Published, &r.ClientID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// LoadRelated batch-loads likes, comments, answers, checks, and media summaries in chunks of 300.
func (s *Store) LoadRelated(ctx context.Context, recordIDs []string, mediaIDs []string) (*RelatedData, error) {
	rel := &RelatedData{
		Likes:    make(map[string][]string),
		Comments: make(map[string][]model.Comment),
		Answers:  make(map[string][]model.Answer),
		Checks:   make(map[string][]model.Check),
		Media:    make(map[string]model.MediaSummary),
	}

	for start := 0; start < len(recordIDs); start += 300 {
		end := min(start+300, len(recordIDs))
		chunk := recordIDs[start:end]
		marks := placeholders(len(chunk))
		args := stringsToAny(chunk)

		if err := s.loadLikesChunk(ctx, marks, args, rel.Likes); err != nil {
			return nil, err
		}
		if err := s.loadCommentsChunk(ctx, marks, args, rel.Comments); err != nil {
			return nil, err
		}
		if err := s.loadAnswersChunk(ctx, marks, args, rel.Answers); err != nil {
			return nil, err
		}
		if err := s.loadChecksChunk(ctx, marks, args, rel.Checks); err != nil {
			return nil, err
		}
	}

	for start := 0; start < len(mediaIDs); start += 300 {
		end := min(start+300, len(mediaIDs))
		chunk := mediaIDs[start:end]
		marks := placeholders(len(chunk))
		args := stringsToAny(chunk)

		if err := s.loadMediaChunk(ctx, marks, args, rel.Media); err != nil {
			return nil, err
		}
	}

	return rel, nil
}

func (s *Store) loadLikesChunk(ctx context.Context, marks string, args []any, dst map[string][]string) error {
	rows, err := s.mainDB.QueryContext(ctx,
		"SELECT record_id, user_id FROM likes WHERE record_id IN ("+marks+")", args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var rid, uid string
		if err := rows.Scan(&rid, &uid); err != nil {
			return err
		}
		dst[rid] = append(dst[rid], uid)
	}
	return rows.Err()
}

func (s *Store) loadCommentsChunk(ctx context.Context, marks string, args []any, dst map[string][]model.Comment) error {
	rows, err := s.mainDB.QueryContext(ctx,
		"SELECT id, record_id, author, content, created FROM comments WHERE record_id IN ("+marks+") ORDER BY created", args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var c model.Comment
		var created float64
		if err := rows.Scan(&c.ID, &c.RecordID, &c.Author, &c.Content, &created); err != nil {
			return err
		}
		c.Created = model.JSONFloat(created)
		dst[c.RecordID] = append(dst[c.RecordID], c)
	}
	return rows.Err()
}

func (s *Store) loadAnswersChunk(ctx context.Context, marks string, args []any, dst map[string][]model.Answer) error {
	rows, err := s.mainDB.QueryContext(ctx,
		"SELECT record_id, author, content FROM answers WHERE record_id IN ("+marks+")", args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var a model.Answer
		if err := rows.Scan(&a.RecordID, &a.Author, &a.Content); err != nil {
			return err
		}
		dst[a.RecordID] = append(dst[a.RecordID], a)
	}
	return rows.Err()
}

func (s *Store) loadChecksChunk(ctx context.Context, marks string, args []any, dst map[string][]model.Check) error {
	rows, err := s.mainDB.QueryContext(ctx,
		"SELECT record_id, author, day FROM checks WHERE record_id IN ("+marks+") ORDER BY day DESC", args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var ch model.Check
		if err := rows.Scan(&ch.RecordID, &ch.Author, &ch.Day); err != nil {
			return err
		}
		dst[ch.RecordID] = append(dst[ch.RecordID], ch)
	}
	return rows.Err()
}

func (s *Store) loadMediaChunk(ctx context.Context, marks string, args []any, dst map[string]model.MediaSummary) error {
	rows, err := s.mainDB.QueryContext(ctx,
		"SELECT id, name, mime, size, status, preview FROM media WHERE id IN ("+marks+")", args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var m model.MediaSummary
		var preview sql.NullString
		if err := rows.Scan(&m.ID, &m.Name, &m.Mime, &m.Size, &m.Status, &preview); err != nil {
			return err
		}
		if preview.Valid {
			p := preview.String
			m.Preview = &p
		}
		dst[m.ID] = m
	}
	return rows.Err()
}

func (s *Store) getPeriodDB(ctx context.Context) *sql.DB {
	s.periodMu.RLock()
	pdb := s.periodDB
	ok := s.periodTable
	s.periodMu.RUnlock()
	if pdb != nil && ok {
		return pdb
	}
	if err := s.tryOpenPeriodDB(ctx); err != nil {
		return nil
	}
	s.periodMu.RLock()
	defer s.periodMu.RUnlock()
	if s.periodTable {
		return s.periodDB
	}
	return nil
}

// QueryPeriodRecords queries the optional period.db matching app/period.py:rows_for().
func (s *Store) QueryPeriodRecords(ctx context.Context, q PeriodRecordQuery) ([]PeriodRow, error) {
	pdb := s.getPeriodDB(ctx)
	if pdb == nil {
		return nil, nil
	}

	var clauses []string
	var args []any
	if q.Trash {
		clauses = append(clauses, "author = ?", "deleted IS NOT NULL")
		args = append(args, q.UserID)
	} else {
		clauses = append(clauses, "deleted IS NULL")
	}
	if q.Author != "" {
		clauses = append(clauses, "author = ?")
		args = append(args, q.Author)
	}
	if q.HasCursor {
		clauses = append(clauses, "(created < ? OR (created = ? AND id < ?))")
		args = append(args, q.CursorTime, q.CursorTime, q.CursorID)
	}

	query := "SELECT id, kind, author, body, created, updated, deleted, client_id FROM period"
	if len(clauses) > 0 {
		query += " WHERE " + strings.Join(clauses, " AND ")
	}
	query += " ORDER BY created DESC, id DESC"
	if q.Limit > 0 {
		query += " LIMIT ?"
		args = append(args, q.Limit)
	}

	rows, err := pdb.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []PeriodRow
	for rows.Next() {
		var r PeriodRow
		if err := rows.Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.ClientID); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// GetPeriodRecordByID fetches a single non-deleted record from period.db.
func (s *Store) GetPeriodRecordByID(ctx context.Context, rid string) (*PeriodRow, error) {
	pdb := s.getPeriodDB(ctx)
	if pdb == nil {
		return nil, nil
	}
	var r PeriodRow
	err := pdb.QueryRowContext(ctx,
		`SELECT id, kind, author, body, created, updated, deleted, client_id FROM period WHERE id = ?`,
		rid,
	).Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.ClientID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if r.Deleted.Valid {
		return nil, nil
	}
	return &r, nil
}

// PhotoVersion follows Python's overview and media revision counters. A missing
// migration or trigger disables caching rather than risking a stale permission.
type PhotoVersion struct{ overview, media int64 }

func (s *Store) PhotoVersion(ctx context.Context) (PhotoVersion, bool) {
	var v PhotoVersion
	err := s.mainDB.QueryRowContext(ctx, `SELECT value,
        (SELECT COALESCE(SUM(value),0) FROM user_revisions)
        FROM app_state WHERE key='overview_revision'
        AND (SELECT count(*) FROM sqlite_schema WHERE type='trigger' AND name IN (
        'revision_overview_records_insert','revision_overview_records_update','revision_overview_records_delete',
        'revision_media_insert_private','revision_media_update_private','revision_media_delete_private'))=6`).Scan(&v.overview, &v.media)
	return v, err == nil
}

// VisiblePhotos reads the lock policy and its protected data in one snapshot.
// A concurrent album edit cannot mix old permissions with new references.
func (s *Store) VisiblePhotos(ctx context.Context, userID, album string) ([]PhotoRef, map[string]PhotoMediaRow, error) {
	tx, err := s.mainDB.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, nil, err
	}
	defer tx.Rollback()
	locked, hidden, err := albumLockSets(ctx, tx, userID)
	if err != nil {
		return nil, nil, err
	}
	refs, err := listPostPhotoRefs(ctx, tx, album, locked, hidden)
	if err != nil {
		return nil, nil, err
	}
	mids := make([]string, len(refs))
	for i, ref := range refs {
		mids[i] = ref.MediaID
	}
	media, err := loadPhotoMedia(ctx, tx, mids)
	if err != nil {
		return nil, nil, err
	}
	return refs, media, tx.Commit()
}

// listPostPhotoRefs collects deduplicated media references from non-deleted posts,
// matching app/album_routes.py:_photo_candidates().
func listPostPhotoRefs(ctx context.Context, tx *sql.Tx, album string, lockedAlbums, otherPersonal map[string]struct{}) ([]PhotoRef, error) {
	if album != "" {
		if _, hidden := otherPersonal[album]; hidden {
			return nil, nil
		}
	}

	rows, err := tx.QueryContext(ctx,
		`SELECT id, body FROM records WHERE kind = 'post' AND deleted IS NULL ORDER BY created DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	seen := make(map[string]struct{})
	var refs []PhotoRef
	for rows.Next() {
		var rid, bodyStr string
		if err := rows.Scan(&rid, &bodyStr); err != nil {
			return nil, err
		}
		var body map[string]any
		if err := json.Unmarshal([]byte(bodyStr), &body); err != nil || body == nil {
			continue
		}
		postAlbum, _ := body["album"].(string)
		if album != "" {
			if postAlbum != album {
				continue
			}
		} else if postAlbum != "" {
			if _, isLocked := lockedAlbums[postAlbum]; isLocked {
				continue
			}
		}
		mediaRaw, _ := body["media"].([]any)
		var dateVal any = ""
		if v, exists := body["date"]; exists {
			dateVal = v
		}
		var captionVal any = ""
		if v, exists := body["content"]; exists {
			captionVal = v
		}
		for _, entry := range mediaRaw {
			mid, ok := entry.(string)
			if !ok {
				continue
			}
			if _, dup := seen[mid]; dup {
				continue
			}
			seen[mid] = struct{}{}
			refs = append(refs, PhotoRef{
				MediaID:  mid,
				RecordID: rid,
				Date:     dateVal,
				Caption:  captionVal,
			})
		}
	}
	return refs, rows.Err()
}

// loadPhotoMedia batch-loads image/* media rows in chunks of 500.
func loadPhotoMedia(ctx context.Context, tx *sql.Tx, mids []string) (map[string]PhotoMediaRow, error) {
	out := make(map[string]PhotoMediaRow, len(mids))
	for start := 0; start < len(mids); start += 500 {
		end := min(start+500, len(mids))
		chunk := mids[start:end]
		marks := placeholders(len(chunk))
		args := stringsToAny(chunk)

		rows, err := tx.QueryContext(ctx,
			"SELECT id, name, mime, owner, status, preview, created, taken_at, gps_lat, gps_lng "+
				"FROM media WHERE id IN ("+marks+") AND mime LIKE 'image/%'",
			args...,
		)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var m PhotoMediaRow
			if err := rows.Scan(&m.ID, &m.Name, &m.Mime, &m.Owner, &m.Status, &m.Preview, &m.Created, &m.TakenAt, &m.GPSLat, &m.GPSLng); err != nil {
				_ = rows.Close()
				return nil, err
			}
			out[m.ID] = m
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return nil, err
		}
		_ = rows.Close()
	}
	return out, nil
}

// ListNotices returns notices for userID ordered by created DESC with a hard limit.
func (s *Store) ListNotices(ctx context.Context, userID string, limit int) ([]model.Notice, error) {
	rows, err := s.mainDB.QueryContext(ctx,
		`SELECT id, user_id, event, title, record_id, created, seen, dedupe
		 FROM notices WHERE user_id = ? ORDER BY created DESC LIMIT ?`,
		userID, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]model.Notice, 0)
	for rows.Next() {
		var n model.Notice
		var recID, dedupe sql.NullString
		var created float64
		if err := rows.Scan(&n.ID, &n.UserID, &n.Event, &n.Title, &recID, &created, &n.Seen, &dedupe); err != nil {
			return nil, err
		}
		n.Created = model.JSONFloat(created)
		if recID.Valid {
			v := recID.String
			n.RecordID = &v
		}
		if dedupe.Valid {
			v := dedupe.String
			n.Dedupe = &v
		}
		out = append(out, n)
	}
	return out, rows.Err()
}

func placeholders(n int) string {
	if n <= 0 {
		return ""
	}
	return strings.Repeat("?,", n-1) + "?"
}

func stringsToAny(in []string) []any {
	out := make([]any, len(in))
	for i, s := range in {
		out[i] = s
	}
	return out
}

// PhotoFile contains only the fields required to locate and hash an original.
type PhotoFile struct {
	ID, Zone, Ext, Mime string
	Size                int64
	Created             float64
}

func (s *Store) PhotoFilesBySize(ctx context.Context, sizes []int64) ([]PhotoFile, error) {
	args := make([]any, len(sizes))
	for i, size := range sizes {
		args[i] = size
	}
	rows, err := s.mainDB.QueryContext(ctx, "SELECT id,zone,ext,mime,size,created FROM media WHERE size IN ("+placeholders(len(args))+")", args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var files []PhotoFile
	for rows.Next() {
		var f PhotoFile
		if err := rows.Scan(&f.ID, &f.Zone, &f.Ext, &f.Mime, &f.Size, &f.Created); err != nil {
			return nil, err
		}
		files = append(files, f)
	}
	return files, rows.Err()
}
