package store

import (
	"context"
	"database/sql"
	"errors"
	"strconv"
	"strings"
)

const tsMSThreshold = 1e11

// TSToSec normalizes millisecond unix timestamps to seconds matching app/db.py:ts_to_sec.
func TSToSec(v float64) float64 {
	if v > tsMSThreshold {
		return v / 1000.0
	}
	return v
}

// PeerLocationLatestRow mirrors peer_location_latest.
type PeerLocationLatestRow struct {
	User         string
	Lat          float64
	Lng          float64
	Acc          sql.NullFloat64
	Speed        sql.NullFloat64
	Battery      sql.NullInt64
	Charging     sql.NullInt64
	Net          sql.NullString
	Wifi         sql.NullString
	Updated      float64
	StateUpdated sql.NullFloat64
	PlaceName    string
}

// PeerUsageSnapshotRow mirrors peer_usage_snapshots.
type PeerUsageSnapshotRow struct {
	User              string
	Day               string
	SnapshotEnd       float64
	ScreenSec         int64
	Unlocks           int64
	HourlyJSON        string
	TopAppsJSON       string
	SessionsJSON      string
	ScreenWindowsJSON string
	FoldedCount       int64
	Updated           float64
}

// PeerUsageDailyRow mirrors peer_usage_daily.
type PeerUsageDailyRow struct {
	ScreenSec int64
	Unlocks   int64
	TopApps   string
}

// PeerEventTypeRow holds normalized ts and raw payload for aggregation.
type PeerEventTypeRow struct {
	TS      float64
	Payload string
}

// ImportRow mirrors imports + correlated last message content.
type ImportRow struct {
	ID           string
	Platform     string
	Title        string
	Author       string
	Participants string
	Me           string
	MessageCount int64
	StartAt      sql.NullFloat64
	EndAt        sql.NullFloat64
	Created      float64
	Last         string
}

// ImportMessageRow mirrors import_messages.
type ImportMessageRow struct {
	ID       int64
	ImportID string
	Sender   string
	Content  string
	Kind     string
	SentAt   sql.NullFloat64
	Day      string
	Mine     int64
	MediaID  string
}

// ChannelRow mirrors channels without secret config.
type ChannelRow struct {
	ID         string
	Owner      string
	Kind       string
	Name       string
	Events     string
	Enabled    int64
	QuietStart int64
	QuietEnd   int64
	Interval   int64
}

// DeliveryRow mirrors joined deliveries query in GET /api/deliveries.
type DeliveryRow struct {
	ID       string
	Status   string
	Attempts int64
	Error    sql.NullString
	SentAt   sql.NullFloat64
	Title    string
	Name     string
}

func (s *Store) hasColumn(ctx context.Context, table, col string) bool {
	rows, err := s.mainDB.QueryContext(ctx, "PRAGMA table_info("+table+")")
	if err != nil {
		return false
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			return false
		}
		if name == col {
			return true
		}
	}
	return false
}

// GetPeerLocationLatest reads a single user's latest location row if present.
func (s *Store) GetPeerLocationLatest(ctx context.Context, userID string) (*PeerLocationLatestRow, error) {
	if !s.hasTable(ctx, "peer_location_latest") || userID == "" {
		return nil, nil
	}
	rows, err := s.ListPeerLocationLatest(ctx, []string{userID})
	if err != nil || len(rows) == 0 {
		return nil, err
	}
	r := rows[userID]
	return &r, nil
}

// ListPeerLocationLatest reads latest location rows for the given user IDs.
func (s *Store) ListPeerLocationLatest(ctx context.Context, userIDs []string) (map[string]PeerLocationLatestRow, error) {
	out := make(map[string]PeerLocationLatestRow)
	if !s.hasTable(ctx, "peer_location_latest") || len(userIDs) == 0 {
		return out, nil
	}
	stateUpdSel := "NULL AS state_updated"
	if s.hasColumn(ctx, "peer_location_latest", "state_updated") {
		stateUpdSel = "state_updated"
	}
	placeNameSel := "'' AS place_name"
	if s.hasColumn(ctx, "peer_location_latest", "place_name") {
		placeNameSel = "COALESCE(place_name, '') AS place_name"
	}
	placeholders := make([]string, len(userIDs))
	args := make([]any, len(userIDs))
	for i, id := range userIDs {
		placeholders[i] = "?"
		args[i] = id
	}
	q := `SELECT user, lat, lng, acc, speed, battery, charging, net, wifi, updated, ` +
		stateUpdSel + `, ` + placeNameSel +
		` FROM peer_location_latest WHERE user IN (` + strings.Join(placeholders, ",") + `)`
	rows, err := s.mainDB.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var r PeerLocationLatestRow
		if err := rows.Scan(
			&r.User, &r.Lat, &r.Lng, &r.Acc, &r.Speed,
			&r.Battery, &r.Charging, &r.Net, &r.Wifi, &r.Updated,
			&r.StateUpdated, &r.PlaceName,
		); err != nil {
			return nil, err
		}
		out[r.User] = r
	}
	return out, rows.Err()
}

// GetPeerRevision returns app_state peer_revision as int64 (0 if absent).
func (s *Store) GetPeerRevision(ctx context.Context) (int64, error) {
	raw, ok, err := s.GetAppStateRaw(ctx, "peer_revision")
	if err != nil || !ok {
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

// GetPeerUsageSnapshot loads a day's snapshot from peer_usage_snapshots if present.
func (s *Store) GetPeerUsageSnapshot(ctx context.Context, userID, day string) (*PeerUsageSnapshotRow, error) {
	if !s.hasTable(ctx, "peer_usage_snapshots") {
		return nil, nil
	}
	var r PeerUsageSnapshotRow
	err := s.mainDB.QueryRowContext(
		ctx,
		`SELECT user, day, snapshot_end, screen_sec, unlocks,
		        hourly_json, top_apps_json, sessions_json, screen_windows_json,
		        folded_count, updated
		 FROM peer_usage_snapshots
		 WHERE user=? AND day=?`,
		userID, day,
	).Scan(
		&r.User, &r.Day, &r.SnapshotEnd, &r.ScreenSec, &r.Unlocks,
		&r.HourlyJSON, &r.TopAppsJSON, &r.SessionsJSON, &r.ScreenWindowsJSON,
		&r.FoldedCount, &r.Updated,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// GetPeerUsageDaily loads a day's summary row from peer_usage_daily if present.
func (s *Store) GetPeerUsageDaily(ctx context.Context, userID, day string) (*PeerUsageDailyRow, error) {
	if !s.hasTable(ctx, "peer_usage_daily") {
		return nil, nil
	}
	var r PeerUsageDailyRow
	err := s.mainDB.QueryRowContext(
		ctx,
		`SELECT screen_sec, unlocks, top_apps FROM peer_usage_daily WHERE user=? AND day=?`,
		userID, day,
	).Scan(&r.ScreenSec, &r.Unlocks, &r.TopApps)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// ListPeerEventsByTypeWindow mirrors app/peer_agg.py:_kind_rows.
func (s *Store) ListPeerEventsByTypeWindow(ctx context.Context, userID, evType string, loSec, hiSec float64) ([]PeerEventTypeRow, error) {
	if !s.hasTable(ctx, "peer_events") || userID == "" {
		return []PeerEventTypeRow{}, nil
	}
	hiBound := hiSec + 1.0
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT ts, COALESCE(payload, '') FROM peer_events
		 WHERE user=? AND type=? AND ((ts>=? AND ts<?) OR (ts>=? AND ts<?))
		 ORDER BY ts`,
		userID, evType, loSec, hiBound, loSec*1000.0, hiBound*1000.0,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]PeerEventTypeRow, 0)
	for rows.Next() {
		var ts float64
		var payload string
		if err := rows.Scan(&ts, &payload); err != nil {
			return nil, err
		}
		ts = TSToSec(ts)
		if ts >= loSec-1.0 && ts <= hiSec+1.0 {
			out = append(out, PeerEventTypeRow{TS: ts, Payload: payload})
		}
	}
	return out, rows.Err()
}

// ListImports mirrors GET /api/imports.
func (s *Store) ListImports(ctx context.Context) ([]ImportRow, error) {
	if !s.hasTable(ctx, "imports") {
		return []ImportRow{}, nil
	}
	lastSel := "'' AS last"
	if s.hasTable(ctx, "import_messages") {
		lastSel = "COALESCE((SELECT m.content FROM import_messages m WHERE m.import_id=i.id ORDER BY m.id DESC LIMIT 1), '') AS last"
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT i.id, i.platform, i.title, i.author, i.participants, i.me,
		        i.message_count, i.start_at, i.end_at, i.created, `+lastSel+`
		 FROM imports i ORDER BY i.created DESC`,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ImportRow, 0)
	for rows.Next() {
		var r ImportRow
		if err := rows.Scan(
			&r.ID, &r.Platform, &r.Title, &r.Author, &r.Participants, &r.Me,
			&r.MessageCount, &r.StartAt, &r.EndAt, &r.Created, &r.Last,
		); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ImportExists checks whether an import batch exists.
func (s *Store) ImportExists(ctx context.Context, iid string) (bool, error) {
	if !s.hasTable(ctx, "imports") {
		return false, nil
	}
	var one int
	err := s.mainDB.QueryRowContext(ctx, "SELECT 1 FROM imports WHERE id=?", iid).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}

// ListImportMessages queries paginated import messages matching app/import_routes.py:import_messages.
// Caller must pass already-clamped limit (1..500), truncated q (<=100 runes), and validated day (YYYY-MM-DD or "").
func (s *Store) ListImportMessages(ctx context.Context, iid string, cursor int64, direction string, limit int, q, day string) ([]ImportMessageRow, int64, error) {
	if !s.hasTable(ctx, "import_messages") {
		return []ImportMessageRow{}, 0, nil
	}
	hasMediaID := s.hasColumn(ctx, "import_messages", "media_id")
	mediaSel := "'' AS media_id"
	if hasMediaID {
		mediaSel = "COALESCE(media_id, '') AS media_id"
	}

	filters := []string{"import_id=?"}
	params := []any{iid}
	if q != "" {
		filters = append(filters, "content LIKE ?")
		params = append(params, "%"+q+"%")
	}
	if day != "" {
		filters = append(filters, "day=?")
		params = append(params, day)
	}
	where := strings.Join(filters, " AND ")

	var total int64
	if err := s.mainDB.QueryRowContext(ctx, "SELECT count(*) FROM import_messages WHERE "+where, params...).Scan(&total); err != nil {
		return nil, 0, err
	}

	selCols := "id, import_id, sender, content, kind, sent_at, day, mine, " + mediaSel
	var query string
	queryArgs := append([]any{}, params...)
	reverse := false
	switch {
	case direction == "after":
		query = "SELECT " + selCols + " FROM import_messages WHERE " + where + " AND id>? ORDER BY id LIMIT ?"
		queryArgs = append(queryArgs, cursor, limit+1)
	case cursor != 0:
		query = "SELECT " + selCols + " FROM import_messages WHERE " + where + " AND id<? ORDER BY id DESC LIMIT ?"
		queryArgs = append(queryArgs, cursor, limit+1)
		reverse = true
	default:
		query = "SELECT " + selCols + " FROM import_messages WHERE " + where + " ORDER BY id DESC LIMIT ?"
		queryArgs = append(queryArgs, limit+1)
		reverse = true
	}

	rows, err := s.mainDB.QueryContext(ctx, query, queryArgs...)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()

	out := make([]ImportMessageRow, 0)
	for rows.Next() {
		var r ImportMessageRow
		if err := rows.Scan(
			&r.ID, &r.ImportID, &r.Sender, &r.Content, &r.Kind,
			&r.SentAt, &r.Day, &r.Mine, &r.MediaID,
		); err != nil {
			return nil, 0, err
		}
		out = append(out, r)
	}
	if err := rows.Err(); err != nil {
		return nil, 0, err
	}
	if reverse {
		for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
			out[i], out[j] = out[j], out[i]
		}
	}
	return out, total, nil
}

// CountWebPushSubscriptions counts a user's active browser push subscriptions.
func (s *Store) CountWebPushSubscriptions(ctx context.Context, userID string) (int64, error) {
	if !s.hasTable(ctx, "webpush_subscriptions") {
		return 0, nil
	}
	var count int64
	err := s.mainDB.QueryRowContext(ctx, "SELECT count(*) FROM webpush_subscriptions WHERE user_id=?", userID).Scan(&count)
	return count, err
}

// ListChannels mirrors GET /api/channels (omitting encrypted config).
func (s *Store) ListChannels(ctx context.Context, userID string) ([]ChannelRow, error) {
	if !s.hasTable(ctx, "channels") {
		return []ChannelRow{}, nil
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, owner, kind, name, events, enabled, quiet_start, quiet_end, interval
		 FROM channels WHERE owner=?`,
		userID,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ChannelRow, 0)
	for rows.Next() {
		var r ChannelRow
		if err := rows.Scan(
			&r.ID, &r.Owner, &r.Kind, &r.Name, &r.Events,
			&r.Enabled, &r.QuietStart, &r.QuietEnd, &r.Interval,
		); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListDeliveries mirrors GET /api/deliveries.
func (s *Store) ListDeliveries(ctx context.Context, userID string) ([]DeliveryRow, error) {
	if !s.hasTable(ctx, "deliveries") || !s.hasTable(ctx, "channels") || !s.hasTable(ctx, "notices") {
		return []DeliveryRow{}, nil
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT d.id, d.status, d.attempts, d.error, d.sent_at, n.title, c.name
		 FROM deliveries d
		 JOIN channels c ON c.id=d.channel_id
		 JOIN notices n ON n.id=d.notice_id
		 WHERE c.owner=?
		 ORDER BY n.created DESC
		 LIMIT 100`,
		userID,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]DeliveryRow, 0)
	for rows.Next() {
		var r DeliveryRow
		if err := rows.Scan(
			&r.ID, &r.Status, &r.Attempts, &r.Error, &r.SentAt, &r.Title, &r.Name,
		); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
