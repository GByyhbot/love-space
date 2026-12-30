package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strconv"
	"strings"
)

const chatNoticeDelaySec = 15.0

// NewUUIDHex returns a 32-character lowercase hex UUIDv4 matching Python uuid.uuid4().hex.
func NewUUIDHex() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return hex.EncodeToString(b[:])
}

func (s *Store) ensureWriteDBLocked() (*sql.DB, error) {
	if s.writeDB != nil {
		return s.writeDB, nil
	}
	u := sqliteFileURL(s.mainPath)
	q := u.Query()
	q.Set("mode", "rw")
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "synchronous(NORMAL)")
	q.Add("_pragma", "busy_timeout(30000)")
	u.RawQuery = q.Encode()
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	s.writeDB = db
	return db, nil
}

// WithImmediateTx runs fn inside an explicit BEGIN IMMEDIATE write transaction on love.db.
// Writes are serialized within the process via writeMu and cross-process via SQLite busy_timeout.
func (s *Store) WithImmediateTx(ctx context.Context, fn func(ctx context.Context, conn *sql.Conn) error) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()

	db, err := s.ensureWriteDBLocked()
	if err != nil {
		return err
	}
	conn, err := db.Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}

	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()

	if err := fn(ctx, conn); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	s.notifyWriteCommit()
	return nil
}

// GetAlbumLockSetsConn computes album lock visibility sets on an open write connection.
func (s *Store) GetAlbumLockSetsConn(ctx context.Context, conn *sql.Conn, userID string) (map[string]struct{}, map[string]struct{}, error) {
	return albumLockSets(ctx, conn, userID)
}

// GetRecordTx reads a single record row inside a write transaction.
func GetRecordTx(ctx context.Context, conn *sql.Conn, rid string) (*RecordRow, error) {
	var r RecordRow
	err := conn.QueryRowContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id
		 FROM records WHERE id=?`,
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

func hasTableTx(ctx context.Context, conn *sql.Conn, name string) bool {
	var found string
	err := conn.QueryRowContext(ctx, "SELECT name FROM sqlite_master WHERE type='table' AND name=?", name).Scan(&found)
	return err == nil && found == name
}

// BumpSharedTx mirrors app/db.py:bump_shared.
func BumpSharedTx(ctx context.Context, conn *sql.Conn, chatOnly bool) error {
	if !hasTableTx(ctx, conn, "app_state") {
		return nil
	}
	if _, err := conn.ExecContext(ctx, "UPDATE app_state SET value=value+1 WHERE key='content_revision'"); err != nil {
		return err
	}
	if !chatOnly {
		if _, err := conn.ExecContext(ctx, "UPDATE app_state SET value=value+1 WHERE key='overview_revision'"); err != nil {
			return err
		}
	}
	return nil
}

// BumpPeerRevisionTx mirrors app/peer.py:bump_peer_revision.
func BumpPeerRevisionTx(ctx context.Context, conn *sql.Conn) (int64, error) {
	if !hasTableTx(ctx, conn, "app_state") {
		return 0, nil
	}
	if _, err := conn.ExecContext(ctx, "UPDATE app_state SET value = CAST(value AS INTEGER) + 1 WHERE key='peer_revision'"); err != nil {
		return 0, err
	}
	var raw string
	err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key='peer_revision'").Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	sVal := strings.TrimSpace(raw)
	if n, err := strconv.ParseInt(sVal, 10, 64); err == nil {
		return n, nil
	}
	if f, err := strconv.ParseFloat(sVal, 64); err == nil {
		return int64(f), nil
	}
	return 0, nil
}

// GetPeerEventTx reads a single peer_events row inside a write transaction.
func GetPeerEventTx(ctx context.Context, conn *sql.Conn, eventID string) (*PeerEventRow, error) {
	if !hasTableTx(ctx, conn, "peer_events") {
		return nil, nil
	}
	var r PeerEventRow
	err := conn.QueryRowContext(
		ctx,
		`SELECT id, user, type, ts, summary, pushed, created, source, scene,
		        note, place_name, client_id, ack_by, ack_emoji, ack_at, payload
		 FROM peer_events WHERE id=?`,
		eventID,
	).Scan(
		&r.ID, &r.User, &r.Type, &r.TS, &r.Summary, &r.Pushed, &r.Created,
		&r.Source, &r.Scene, &r.Note, &r.PlaceName, &r.ClientID,
		&r.AckBy, &r.AckEmoji, &r.AckAt, &r.Payload,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// InsertNoticeTx mirrors app/db.py:notice(), including webpush_outbox and channel deliveries fan-out.
func InsertNoticeTx(
	ctx context.Context,
	conn *sql.Conn,
	event, title, recordID, actor, dedupe, recipient string,
	nowSec float64,
) error {
	rows, err := conn.QueryContext(ctx, "SELECT id FROM users")
	if err != nil {
		return err
	}
	var userIDs []string
	for rows.Next() {
		var uid string
		if err := rows.Scan(&uid); err != nil {
			_ = rows.Close()
			return err
		}
		userIDs = append(userIDs, uid)
	}
	if err := rows.Close(); err != nil {
		return err
	}

	hasWebPush := hasTableTx(ctx, conn, "webpush_subscriptions") && hasTableTx(ctx, conn, "webpush_outbox")
	hasChannels := hasTableTx(ctx, conn, "channels") && hasTableTx(ctx, conn, "deliveries")

	var recArg any
	if recordID != "" {
		recArg = recordID
	}
	delay := 0.0
	if event == "chat" {
		delay = chatNoticeDelaySec
	}

	for _, uid := range userIDs {
		if uid == actor || (recipient != "" && uid != recipient) {
			continue
		}
		nid := NewUUIDHex()
		var keyArg any
		if dedupe != "" {
			keyArg = dedupe + ":" + uid
		}
		res, err := conn.ExecContext(
			ctx,
			"INSERT OR IGNORE INTO notices VALUES (?,?,?,?,?,?,0,?)",
			nid, uid, event, title, recArg, nowSec, keyArg,
		)
		if err != nil {
			return err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if affected == 0 {
			continue
		}

		if hasWebPush {
			subRows, err := conn.QueryContext(ctx, "SELECT id FROM webpush_subscriptions WHERE user_id=?", uid)
			if err != nil {
				return err
			}
			var subIDs []string
			for subRows.Next() {
				var sid string
				if err := subRows.Scan(&sid); err != nil {
					_ = subRows.Close()
					return err
				}
				subIDs = append(subIDs, sid)
			}
			if err := subRows.Close(); err != nil {
				return err
			}
			for _, sid := range subIDs {
				if _, err := conn.ExecContext(
					ctx,
					"INSERT OR IGNORE INTO webpush_outbox(id,notice_id,subscription_id,user_id,next_at) VALUES (?,?,?,?,?)",
					NewUUIDHex(), nid, sid, uid, nowSec+delay,
				); err != nil {
					return err
				}
			}
		}

		if hasChannels {
			chRows, err := conn.QueryContext(ctx, "SELECT id, events FROM channels WHERE owner=? AND enabled=1", uid)
			if err != nil {
				return err
			}
			type chItem struct {
				id     string
				events string
			}
			var chs []chItem
			for chRows.Next() {
				var ch chItem
				if err := chRows.Scan(&ch.id, &ch.events); err != nil {
					_ = chRows.Close()
					return err
				}
				chs = append(chs, ch)
			}
			if err := chRows.Close(); err != nil {
				return err
			}
			for _, ch := range chs {
				var evList []string
				if json.Unmarshal([]byte(ch.events), &evList) != nil {
					continue
				}
				if slices.Contains(evList, event) {
					if _, err := conn.ExecContext(
						ctx,
						"INSERT INTO deliveries(id,notice_id,channel_id,next_at) VALUES (?,?,?,?)",
						NewUUIDHex(), nid, ch.id, nowSec+delay,
					); err != nil {
						return err
					}
				}
			}
		}
	}
	return nil
}

func (s *Store) ensurePeriodWriteDBLocked() (*sql.DB, bool, error) {
	if s.periodWriteDB != nil {
		return s.periodWriteDB, true, nil
	}
	info, err := os.Stat(s.periodPath)
	if err != nil || !info.Mode().IsRegular() {
		return nil, false, nil
	}
	u := sqliteFileURL(s.periodPath)
	q := u.Query()
	q.Set("mode", "rw")
	q.Add("_pragma", "synchronous(NORMAL)")
	q.Add("_pragma", "busy_timeout(30000)")
	u.RawQuery = q.Encode()
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, false, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	var name string
	if err := db.QueryRow("SELECT name FROM sqlite_master WHERE type='table' AND name='period'").Scan(&name); err != nil {
		_ = db.Close()
		return nil, false, nil
	}
	s.periodWriteDB = db
	return db, true, nil
}

// WithPeriodImmediateTx runs fn inside BEGIN IMMEDIATE on period.db if it already exists.
// Returns (false, nil) without creating any file if period.db is absent.
func (s *Store) WithPeriodImmediateTx(ctx context.Context, fn func(ctx context.Context, conn *sql.Conn) error) (bool, error) {
	s.periodWriteMu.Lock()
	defer s.periodWriteMu.Unlock()

	db, ok, err := s.ensurePeriodWriteDBLocked()
	if err != nil {
		return false, err
	}
	if !ok {
		return false, nil
	}
	conn, err := db.Conn(ctx)
	if err != nil {
		return true, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return true, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()
	if err := fn(ctx, conn); err != nil {
		return true, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return true, err
	}
	committed = true
	s.notifyWriteCommit()
	return true, nil
}

// SoftDeletePeriodRecord soft-deletes an active record in period.db.
// Returns found=false if period.db does not exist or the row is absent/already deleted.
func (s *Store) SoftDeletePeriodRecord(ctx context.Context, rid string, nowSec float64) (bool, error) {
	var found bool
	_, err := s.WithPeriodImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(
			ctx,
			"UPDATE period SET deleted=?, updated=? WHERE id=? AND deleted IS NULL",
			nowSec, nowSec, rid,
		)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		found = n > 0
		return nil
	})
	return found, err
}

// RestorePeriodRecord restores a record in period.db (author-only).
func (s *Store) RestorePeriodRecord(ctx context.Context, rid, userID string, nowSec float64) (found, forbidden bool, err error) {
	_, err = s.WithPeriodImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var author string
		qerr := conn.QueryRowContext(ctx, "SELECT author FROM period WHERE id=?", rid).Scan(&author)
		if errors.Is(qerr, sql.ErrNoRows) {
			return nil
		}
		if qerr != nil {
			return qerr
		}
		found = true
		if author != userID {
			forbidden = true
			return nil
		}
		_, err := conn.ExecContext(ctx, "UPDATE period SET deleted=NULL, updated=? WHERE id=?", nowSec, rid)
		return err
	})
	return found, forbidden, err
}

// PurgePeriodRecord hard-deletes a soft-deleted period.db record owned by userID.
func (s *Store) PurgePeriodRecord(ctx context.Context, rid, userID string) (found, allowed bool, err error) {
	_, err = s.WithPeriodImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var author string
		var deleted sql.NullFloat64
		qerr := conn.QueryRowContext(ctx, "SELECT author, deleted FROM period WHERE id=?", rid).Scan(&author, &deleted)
		if errors.Is(qerr, sql.ErrNoRows) {
			return nil
		}
		if qerr != nil {
			return qerr
		}
		found = true
		if author != userID || !deleted.Valid {
			return nil
		}
		allowed = true
		_, err := conn.ExecContext(ctx, "DELETE FROM period WHERE id=?", rid)
		return err
	})
	return found, allowed, err
}

// CheckRateLimit mirrors app/security.py:rate_limit using auth_attempts(key, count, start).
// Returns blocked=true when attempts within windowSec have reached limit.
func (s *Store) CheckRateLimit(ctx context.Context, action, clientIP string, limit int, windowSec, nowSec float64) (bool, error) {
	key := action + ":" + clientIP
	blocked := false
	err := s.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var count int
		var start float64
		qerr := conn.QueryRowContext(ctx, "SELECT count, start FROM auth_attempts WHERE key=?", key).Scan(&count, &start)
		if errors.Is(qerr, sql.ErrNoRows) || (qerr == nil && nowSec-start > windowSec) {
			_, err := conn.ExecContext(ctx, "INSERT OR REPLACE INTO auth_attempts(key, count, start) VALUES (?, 1, ?)", key, nowSec)
			return err
		}
		if qerr != nil {
			return qerr
		}
		if count >= limit {
			blocked = true
			return nil
		}
		_, err := conn.ExecContext(ctx, "UPDATE auth_attempts SET count=count+1 WHERE key=?", key)
		return err
	})
	return blocked, err
}

const periodSchemaSQL = `
CREATE TABLE IF NOT EXISTS period(
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL DEFAULT 'period',
  author TEXT NOT NULL,
  body TEXT NOT NULL,
  created REAL NOT NULL,
  updated REAL NOT NULL,
  deleted REAL,
  client_id TEXT,
  UNIQUE(author, client_id));
CREATE INDEX IF NOT EXISTS period_created ON period(created DESC, id DESC);
CREATE INDEX IF NOT EXISTS period_author ON period(author, created DESC);
CREATE INDEX IF NOT EXISTS period_deleted ON period(deleted, created DESC);
`

func (s *Store) ensureOrCreatePeriodWriteDBLocked() (*sql.DB, error) {
	if s.periodWriteDB != nil {
		return s.periodWriteDB, nil
	}
	u := sqliteFileURL(s.periodPath)
	q := u.Query()
	q.Set("mode", "rwc")
	q.Add("_pragma", "synchronous(NORMAL)")
	q.Add("_pragma", "busy_timeout(30000)")
	u.RawQuery = q.Encode()
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if _, err := db.Exec("PRAGMA journal_mode=WAL"); err != nil {
		_ = db.Close()
		return nil, err
	}
	if _, err := db.Exec(periodSchemaSQL); err != nil {
		_ = db.Close()
		return nil, err
	}
	s.periodWriteDB = db
	return db, nil
}

// FindPeriodByClientID returns an existing period.db row matching (author, client_id).
func (s *Store) FindPeriodByClientID(ctx context.Context, author, clientID string) (*PeriodRow, error) {
	if clientID == "" {
		return nil, nil
	}
	pdb := s.getPeriodDB(ctx)
	if pdb == nil {
		return nil, nil
	}
	var r PeriodRow
	err := pdb.QueryRowContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, client_id
		 FROM period WHERE author=? AND client_id=?`,
		author, clientID,
	).Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.ClientID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// InsertPeriodRecord creates period.db if needed and inserts a period row inside BEGIN IMMEDIATE.
func (s *Store) InsertPeriodRecord(ctx context.Context, rid, author, body string, clientID *string, nowSec float64) (*PeriodRow, error) {
	s.periodWriteMu.Lock()
	defer s.periodWriteMu.Unlock()

	db, err := s.ensureOrCreatePeriodWriteDBLocked()
	if err != nil {
		return nil, err
	}
	conn, err := db.Conn(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return nil, err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = conn.ExecContext(context.Background(), "ROLLBACK")
		}
	}()
	var cidArg any
	if clientID != nil {
		cidArg = *clientID
	}
	if _, err := conn.ExecContext(
		ctx,
		`INSERT INTO period(id,kind,author,body,created,updated,deleted,client_id)
		 VALUES (?,'period',?,?,?,?,NULL,?)`,
		rid, author, body, nowSec, nowSec, cidArg,
	); err != nil {
		return nil, err
	}
	var r PeriodRow
	if err := conn.QueryRowContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, client_id FROM period WHERE id=?`,
		rid,
	).Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.ClientID); err != nil {
		return nil, err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return nil, err
	}
	committed = true
	s.notifyWriteCommit()
	return &r, nil
}

// UpdatePeriodRecord updates an existing period.db row inside BEGIN IMMEDIATE.
func (s *Store) UpdatePeriodRecord(ctx context.Context, rid, body string, nowSec float64) (*PeriodRow, error) {
	var out *PeriodRow
	found, err := s.WithPeriodImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx, "UPDATE period SET body=?, updated=? WHERE id=?", body, nowSec, rid); err != nil {
			return err
		}
		var r PeriodRow
		if err := conn.QueryRowContext(
			ctx,
			`SELECT id, kind, author, body, created, updated, deleted, client_id FROM period WHERE id=?`,
			rid,
		).Scan(&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated, &r.Deleted, &r.ClientID); err != nil {
			return err
		}
		out = &r
		return nil
	})
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, nil
	}
	return out, nil
}

// SSEProbeState holds O(1) revision counters fetched for each SSE round.
type SSEProbeState struct {
	Revision        int64
	PrivateRevision int64
	Unread          int64
	ChatRevision    int64
	OtherRevision   int64
	PeerRevision    int64
	WatchRevision   int64
}

// ProbeSSE matches app/event_routes.py:_sse_probe.
// Returns (nil, false, nil) when checkSession is true and the session has expired/been removed.
func (s *Store) ProbeSSE(ctx context.Context, tokenHash, userID string, checkSession bool, nowSec float64) (*SSEProbeState, bool, error) {
	if checkSession {
		var one int
		err := s.mainDB.QueryRowContext(
			ctx,
			"SELECT 1 FROM sessions WHERE token=? AND expires>?",
			tokenHash, nowSec,
		).Scan(&one)
		if errors.Is(err, sql.ErrNoRows) {
			return nil, false, nil
		}
		if err != nil {
			return nil, false, err
		}
	}
	var st SSEProbeState
	err := s.mainDB.QueryRowContext(
		ctx,
		`SELECT
		   COALESCE((SELECT value FROM app_state WHERE key='content_revision'), 0),
		   COALESCE((SELECT value FROM user_revisions WHERE user_id=?), 0),
		   (SELECT count(*) FROM notices WHERE user_id=? AND seen=0),
		   COALESCE((SELECT value FROM app_state WHERE key='chat_revision'), 0),
		   COALESCE((SELECT value FROM app_state WHERE key='other_revision'), 0),
		   COALESCE((SELECT value FROM app_state WHERE key='peer_revision'), 0),
		   COALESCE((SELECT value FROM app_state WHERE key='watch_revision'), 0)`,
		userID, userID,
	).Scan(
		&st.Revision, &st.PrivateRevision, &st.Unread,
		&st.ChatRevision, &st.OtherRevision, &st.PeerRevision, &st.WatchRevision,
	)
	if err != nil {
		return nil, false, err
	}
	return &st, true, nil
}
