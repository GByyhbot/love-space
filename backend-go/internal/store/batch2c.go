package store

import (
	"context"
	"database/sql"
	"errors"
)

// PeerPolicyAuditRow represents a row in peer_policy_audit.
type PeerPolicyAuditRow struct {
	ID     string
	User   string
	TS     float64
	Action string
	Detail string
}

// PeerEventRow represents a row in peer_events.
type PeerEventRow struct {
	ID        string
	User      string
	Type      string
	TS        float64
	Summary   sql.NullString
	Pushed    int
	Created   sql.NullFloat64
	Source    sql.NullString
	Scene     sql.NullString
	Note      sql.NullString
	PlaceName sql.NullString
	ClientID  sql.NullString
	AckBy     sql.NullString
	AckEmoji  sql.NullString
	AckAt     sql.NullFloat64
	Payload   sql.NullString
}

func (s *Store) hasTable(ctx context.Context, name string) bool {
	var found string
	err := s.mainDB.QueryRowContext(ctx, "SELECT name FROM sqlite_master WHERE type='table' AND name=?", name).Scan(&found)
	return err == nil && found == name
}

// GetAppStateRaw reads a raw value from app_state; returns found=false if missing or table absent.
func (s *Store) GetAppStateRaw(ctx context.Context, key string) (string, bool, error) {
	if !s.hasTable(ctx, "app_state") {
		return "", false, nil
	}
	var val string
	err := s.mainDB.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", key).Scan(&val)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return val, true, nil
}

// FindPeerPartnerID returns the partner user ID in a two-user space.
func (s *Store) FindPeerPartnerID(ctx context.Context, userID string) (string, error) {
	var pid string
	err := s.mainDB.QueryRowContext(ctx, "SELECT id FROM users WHERE id<>? LIMIT 1", userID).Scan(&pid)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return pid, err
}

// ListPeerPolicyAudit returns up to limit policy audit rows ordered newest-first.
func (s *Store) ListPeerPolicyAudit(ctx context.Context, limit int) ([]PeerPolicyAuditRow, error) {
	if !s.hasTable(ctx, "peer_policy_audit") || limit <= 0 {
		return []PeerPolicyAuditRow{}, nil
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, user, ts, action, detail
		 FROM peer_policy_audit
		 ORDER BY ts DESC, id DESC
		 LIMIT ?`,
		limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]PeerPolicyAuditRow, 0)
	for rows.Next() {
		var r PeerPolicyAuditRow
		if err := rows.Scan(&r.ID, &r.User, &r.TS, &r.Action, &r.Detail); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListPeerEventsRange loads peer_events for userID in [startSec, endSec) ordered by ts DESC.
func (s *Store) ListPeerEventsRange(ctx context.Context, userID string, startSec, endSec float64) ([]PeerEventRow, error) {
	if !s.hasTable(ctx, "peer_events") {
		return []PeerEventRow{}, nil
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, user, type, ts, summary, pushed, created, source, scene,
		        note, place_name, client_id, ack_by, ack_emoji, ack_at, payload
		 FROM peer_events
		 WHERE user=? AND ts>=? AND ts<?
		 ORDER BY ts DESC`,
		userID, startSec, endSec,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]PeerEventRow, 0)
	for rows.Next() {
		var r PeerEventRow
		if err := rows.Scan(
			&r.ID, &r.User, &r.Type, &r.TS, &r.Summary, &r.Pushed, &r.Created,
			&r.Source, &r.Scene, &r.Note, &r.PlaceName, &r.ClientID,
			&r.AckBy, &r.AckEmoji, &r.AckAt, &r.Payload,
		); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
