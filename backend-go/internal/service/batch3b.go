package service

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

func errConflict(msg string) error { return &DomainError{Status: 409, Detail: msg} }

// Logout implements POST /api/logout.
func (s *Service) Logout(ctx context.Context, rawSessionToken string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, err := conn.ExecContext(ctx, "DELETE FROM sessions WHERE token=?", crypto.DigestToken(rawSessionToken))
		return err
	})
}

// CreateInvite implements POST /api/invite.
func (s *Service) CreateInvite(ctx context.Context, nowSec float64) (string, int, error) {
	var token string
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var count int
		if err := conn.QueryRowContext(ctx, "SELECT count(*) FROM users").Scan(&count); err != nil {
			return err
		}
		if count >= 2 {
			return errConflict("你们已经绑定了")
		}
		var raw [24]byte
		if _, err := rand.Read(raw[:]); err != nil {
			return err
		}
		token = base64.RawURLEncoding.EncodeToString(raw[:])
		if _, err := conn.ExecContext(ctx, "DELETE FROM invites"); err != nil {
			return err
		}
		_, err := conn.ExecContext(ctx, "INSERT INTO invites VALUES (?,?,0)", crypto.DigestToken(token), nowSec+86400)
		return err
	})
	return token, 86400, err
}

// DeleteImport implements DELETE /api/imports/{iid}.
func (s *Service) DeleteImport(ctx context.Context, iid string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var one int
		err := conn.QueryRowContext(ctx, "SELECT 1 FROM imports WHERE id=?", iid).Scan(&one)
		if errors.Is(err, sql.ErrNoRows) {
			return errNotFound("聊天记录不存在")
		}
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(ctx, "DELETE FROM imports WHERE id=?", iid)
		return err
	})
}

// DeleteChannel implements DELETE /api/channels/{cid}.
func (s *Service) DeleteChannel(ctx context.Context, user store.UserRow, cid string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, err := conn.ExecContext(ctx, "DELETE FROM channels WHERE id=? AND owner=?", cid, user.ID)
		return err
	})
}

// RetryDelivery implements POST /api/deliveries/{did}/retry.
func (s *Service) RetryDelivery(ctx context.Context, user store.UserRow, did string, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, err := conn.ExecContext(
			ctx,
			`UPDATE deliveries SET status='pending', attempts=0, next_at=?, error=NULL
			 WHERE id=? AND status='failed' AND channel_id IN (SELECT id FROM channels WHERE owner=?)`,
			nowSec, did, user.ID,
		)
		return err
	})
}

// UnsubscribeWebPush implements POST /api/webpush/unsubscribe.
func (s *Service) UnsubscribeWebPush(ctx context.Context, user store.UserRow, endpoint string) (int64, error) {
	var count int64
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		digest := crypto.DigestToken(endpoint)
		if _, err := conn.ExecContext(
			ctx,
			"DELETE FROM webpush_subscriptions WHERE user_id=? AND endpoint_hash=?",
			user.ID, digest,
		); err != nil {
			return err
		}
		return conn.QueryRowContext(
			ctx,
			"SELECT count(*) FROM webpush_subscriptions WHERE user_id=?",
			user.ID,
		).Scan(&count)
	})
	return count, err
}

// SavePeerCollectorState implements PUT /api/peer/collector-state.
func (s *Service) SavePeerCollectorState(
	ctx context.Context,
	user store.UserRow,
	expected bool,
	sampleIntervalMin *int,
	samplingMode *string,
	nowSec float64,
) (map[string]any, error) {
	var payload map[string]any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		key := "peer_collector_expected:" + user.ID
		var prevRaw string
		var prev map[string]any
		if err := conn.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", key).Scan(&prevRaw); err == nil && strings.TrimSpace(prevRaw) != "" {
			var m map[string]any
			if json.Unmarshal([]byte(prevRaw), &m) == nil && m != nil {
				if _, isBool := m["expected"].(bool); isBool {
					prev = m
				}
			}
		}

		iv := 30
		if sampleIntervalMin != nil && (*sampleIntervalMin == 30 || *sampleIntervalMin == 60) {
			iv = *sampleIntervalMin
		} else if prev != nil {
			if piv, err := toInt(prev["sample_interval_min"]); err == nil && piv == 60 {
				iv = 60
			}
		}

		mode := "point"
		if samplingMode != nil && *samplingMode != "" {
			mode = *samplingMode
		} else if sampleIntervalMin != nil || prev == nil {
			mode = "point"
		} else if pm, _ := prev["sampling_mode"].(string); pm == "continuous" {
			mode = "continuous"
		}

		storeObj := map[string]any{
			"expected":            expected,
			"sample_interval_min": iv,
			"sampling_mode":       mode,
			"updated_at":          model.JSONFloat(nowSec),
		}
		encoded, err := marshalCompactNoEscape(storeObj)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO app_state(key, value) VALUES (?, ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			key, encoded,
		); err != nil {
			return err
		}
		if !expected {
			staleKey := "peer_loc_stale_state:" + user.ID
			staleVal := `{"armed":true,"outage_since":null,"alerted_at":null,"reminded_at":null}`
			if _, err := conn.ExecContext(
				ctx,
				`INSERT INTO app_state(key, value) VALUES (?, ?)
				 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
				staleKey, staleVal,
			); err != nil {
				return err
			}
		}
		payload = storeObj
		return nil
	})
	return payload, err
}

// SavePeerReportPresets implements PUT /api/peer/report-presets.
func (s *Service) SavePeerReportPresets(ctx context.Context, rawPresets []map[string]any) ([]map[string]any, int64, error) {
	cleaned := make([]map[string]any, 0, len(rawPresets))
	limit := len(rawPresets)
	if limit > 12 {
		limit = 12
	}
	for _, item := range rawPresets[:limit] {
		scene := truncateRunes(strings.TrimSpace(stringOrEmpty(item["scene"])), 32)
		label := truncateRunes(strings.TrimSpace(stringOrEmpty(item["label"])), 16)
		if scene == "" || label == "" {
			continue
		}
		emoji := truncateRunes(strings.TrimSpace(stringOrEmpty(item["emoji"])), 8)
		if emoji == "" {
			emoji = "💬"
		}
		summary := label
		if _, has := item["summary"]; has && item["summary"] != nil {
			s := truncateRunes(strings.TrimSpace(stringOrEmpty(item["summary"])), 80)
			if s != "" {
				summary = s
			}
		}
		push := true
		if pv, has := item["push"]; has {
			push = isTruthy(pv)
		}
		cleaned = append(cleaned, map[string]any{
			"scene":   scene,
			"label":   label,
			"emoji":   emoji,
			"summary": summary,
			"push":    push,
		})
	}

	var rev int64
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		encoded, err := marshalCompactNoEscape(cleaned)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO app_state(key, value) VALUES ('peer_report_presets', ?)
			 ON CONFLICT(key) DO UPDATE SET value=excluded.value`,
			encoded,
		); err != nil {
			return err
		}
		rev, err = store.BumpPeerRevisionTx(ctx, conn)
		return err
	})
	return cleaned, rev, err
}

// TriggerPeerSOS implements POST /api/peer/sos.
func (s *Service) TriggerPeerSOS(ctx context.Context, user store.UserRow, nowSec float64) (string, error) {
	var eid string
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		eid = store.NewUUIDHex()
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO peer_events(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,?,?)`,
			eid, user.ID, "sos", nowSec, "紧急求助", 2, nowSec,
		); err != nil {
			return err
		}
		if err := store.InsertNoticeTx(ctx, conn, "peer", "对方发起了紧急求助！", "", user.ID, "", "", nowSec); err != nil {
			return err
		}
		_, err := store.BumpPeerRevisionTx(ctx, conn)
		return err
	})
	return eid, err
}

// AckPeerEvent implements POST /api/peer/events/{event_id}/ack.
func (s *Service) AckPeerEvent(ctx context.Context, user store.UserRow, eventID, emoji string, nowSec float64) (map[string]any, int64, error) {
	var eventMap map[string]any
	var rev int64
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := store.GetPeerEventTx(ctx, conn, eventID)
		if err != nil {
			return err
		}
		if row == nil {
			return errNotFound("报备事件不存在")
		}
		if row.User == user.ID {
			return errBadRequest("不能回应自己的报备")
		}
		cleanEmoji := truncateRunes(strings.TrimSpace(emoji), 8)
		if cleanEmoji == "" {
			cleanEmoji = "❤️"
		}
		if _, err := conn.ExecContext(
			ctx,
			"UPDATE peer_events SET ack_by=?, ack_emoji=?, ack_at=? WHERE id=?",
			user.ID, cleanEmoji, nowSec, eventID,
		); err != nil {
			return err
		}
		rev, err = store.BumpPeerRevisionTx(ctx, conn)
		if err != nil {
			return err
		}
		updated, err := store.GetPeerEventTx(ctx, conn, eventID)
		if err != nil || updated == nil {
			return err
		}
		eventMap = serializePeerEvent(*updated)
		summary, _ := eventMap["summary"].(string)
		title := truncateRunes("回应了你的报备 "+emoji+" · "+summary, 120)
		return store.InsertNoticeTx(ctx, conn, "peer_report_ack", title, "", user.ID, "", row.User, nowSec)
	})
	return eventMap, rev, err
}
