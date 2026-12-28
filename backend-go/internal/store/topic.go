package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"time"
)

// EnsurePushTopic mirrors db.ensure_push_topic. Only a missing topic needs
// a short-lived writer. mode=rw cannot create a database or run migrations.
func (s *Store) EnsurePushTopic(ctx context.Context, userID string) (string, error) {
	if topic, exists, err := s.GetPushTopic(ctx, userID); err != nil || exists {
		return topic, err
	}
	u := sqliteFileURL(s.mainPath)
	q := u.Query()
	q.Set("mode", "rw")
	q.Add("_pragma", "foreign_keys(ON)")
	q.Add("_pragma", "busy_timeout(5000)")
	u.RawQuery = q.Encode()
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return "", err
	}
	defer db.Close()
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return "", err
	}
	defer tx.Rollback()

	// Another process can finish provisioning after the read-only lookup.
	// Never replace its topic or refresh the original creation timestamp.
	var entropy [24]byte
	rand.Read(entropy[:])
	topic := base64.RawURLEncoding.EncodeToString(entropy[:])
	_, err = tx.ExecContext(ctx, `INSERT INTO push_topics(user_id, topic, created)
        VALUES (?, ?, ?) ON CONFLICT(user_id) DO NOTHING`,
		userID, topic, float64(time.Now().UnixNano())/1e9)
	if err != nil {
		return "", err
	}
	if err := tx.QueryRowContext(ctx, "SELECT topic FROM push_topics WHERE user_id=?", userID).Scan(&topic); err != nil {
		return "", err
	}
	if err := tx.Commit(); err != nil {
		return "", err
	}
	return topic, nil
}
