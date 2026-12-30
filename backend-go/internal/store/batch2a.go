package store

import (
	"context"
	"strings"
)

// MediaSummaryRow holds columns returned by media picker endpoints.
type MediaSummaryRow struct {
	ID      string
	Name    string
	Owner   string
	Created float64
	Status  string
}

// ListActiveRecords loads all non-deleted records from love.db in read-only mode.
func (s *Store) ListActiveRecords(ctx context.Context) ([]RecordRow, error) {
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id
		 FROM records WHERE deleted IS NULL`,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []RecordRow
	for rows.Next() {
		var r RecordRow
		if err := rows.Scan(
			&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated,
			&r.Deleted, &r.Published, &r.ClientID,
		); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// CountLikesAndComments returns aggregate likes and comments counts for the given record IDs.
func (s *Store) CountLikesAndComments(ctx context.Context, recordIDs []string) (likes int, comments int, err error) {
	if len(recordIDs) == 0 {
		return 0, 0, nil
	}
	const chunkSize = 500
	for pos := 0; pos < len(recordIDs); pos += chunkSize {
		end := pos + chunkSize
		if end > len(recordIDs) {
			end = len(recordIDs)
		}
		chunk := recordIDs[pos:end]
		marks := placeholders(len(chunk))
		args := make([]any, len(chunk))
		for i, id := range chunk {
			args[i] = id
		}
		var n int
		if err = s.mainDB.QueryRowContext(ctx, "SELECT count(*) FROM likes WHERE record_id IN ("+marks+")", args...).Scan(&n); err != nil {
			return 0, 0, err
		}
		likes += n
		if err = s.mainDB.QueryRowContext(ctx, "SELECT count(*) FROM comments WHERE record_id IN ("+marks+")", args...).Scan(&n); err != nil {
			return 0, 0, err
		}
		comments += n
	}
	return likes, comments, nil
}

// ListRecentMediaByMimePrefix returns recent media rows matching a MIME prefix pattern (e.g. "image/%").
func (s *Store) ListRecentMediaByMimePrefix(ctx context.Context, mimePattern string, limit int) ([]MediaSummaryRow, error) {
	if limit <= 0 {
		return []MediaSummaryRow{}, nil
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, name, owner, created, status
		 FROM media
		 WHERE mime LIKE ?
		 ORDER BY created DESC
		 LIMIT ?`,
		mimePattern, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []MediaSummaryRow
	for rows.Next() {
		var r MediaSummaryRow
		if err := rows.Scan(&r.ID, &r.Name, &r.Owner, &r.Created, &r.Status); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListImportMessageMediaIDs returns the subset of mediaIDs referenced in import_messages.
// Gracefully returns an empty map when the optional table is absent in minimal test databases.
func (s *Store) ListImportMessageMediaIDs(ctx context.Context, mediaIDs []string) (map[string]bool, error) {
	res := make(map[string]bool)
	if len(mediaIDs) == 0 {
		return res, nil
	}
	var tbl string
	if err := s.mainDB.QueryRowContext(ctx, "SELECT name FROM sqlite_master WHERE type='table' AND name='import_messages'").Scan(&tbl); err != nil {
		return res, nil
	}
	const chunkSize = 500
	for pos := 0; pos < len(mediaIDs); pos += chunkSize {
		end := pos + chunkSize
		if end > len(mediaIDs) {
			end = len(mediaIDs)
		}
		chunk := mediaIDs[pos:end]
		marks := placeholders(len(chunk))
		args := make([]any, len(chunk))
		for i, id := range chunk {
			args[i] = id
		}
		rows, err := s.mainDB.QueryContext(ctx, "SELECT DISTINCT media_id FROM import_messages WHERE media_id IN ("+marks+")", args...)
		if err != nil {
			if strings.Contains(err.Error(), "no such table") {
				return res, nil
			}
			return nil, err
		}
		for rows.Next() {
			var mid string
			if err := rows.Scan(&mid); err != nil {
				_ = rows.Close()
				return nil, err
			}
			if mid != "" {
				res[mid] = true
			}
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return nil, err
		}
		_ = rows.Close()
	}
	return res, nil
}

// ListUserAvatars returns non-empty avatar media IDs configured on any user account.
func (s *Store) ListUserAvatars(ctx context.Context) (map[string]bool, error) {
	res := make(map[string]bool)
	rows, err := s.mainDB.QueryContext(ctx, "SELECT avatar FROM users WHERE avatar != ''")
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	for rows.Next() {
		var av string
		if err := rows.Scan(&av); err != nil {
			return nil, err
		}
		if av != "" {
			res[av] = true
		}
	}
	return res, rows.Err()
}
