package store

import (
	"context"
	"database/sql"
	"errors"
)

// MediaFileRow holds metadata required to authorize and locate a media file on disk.
type MediaFileRow struct {
	ID        string
	Owner     string
	Name      string
	Mime      string
	Ext       string
	Created   float64
	Preview   string
	Zone      string
	MusicFile string
}

// GetMediaByID reads media metadata guarding optional legacy columns.
func (s *Store) GetMediaByID(ctx context.Context, mid string) (*MediaFileRow, error) {
	if !s.hasTable(ctx, "media") || mid == "" {
		return nil, nil
	}
	previewSel := "'' AS preview"
	if s.hasColumn(ctx, "media", "preview") {
		previewSel = "COALESCE(preview, '') AS preview"
	}
	zoneSel := "'inbox' AS zone"
	if s.hasColumn(ctx, "media", "zone") {
		zoneSel = "COALESCE(zone, 'inbox') AS zone"
	}
	musicSel := "'' AS music_file"
	if s.hasColumn(ctx, "media", "music_file") {
		musicSel = "COALESCE(music_file, '') AS music_file"
	}
	var r MediaFileRow
	err := s.mainDB.QueryRowContext(
		ctx,
		`SELECT id, owner, name, mime, ext, created, `+previewSel+`, `+zoneSel+`, `+musicSel+`
		 FROM media WHERE id=?`,
		mid,
	).Scan(&r.ID, &r.Owner, &r.Name, &r.Mime, &r.Ext, &r.Created, &r.Preview, &r.Zone, &r.MusicFile)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// ListNonPrivateRecordsForMedia mirrors the SQL phase of app/db.py:media_in_visible_record.
func (s *Store) ListNonPrivateRecordsForMedia(ctx context.Context, mid string) ([]RecordRow, error) {
	if !s.hasTable(ctx, "records") || mid == "" {
		return []RecordRow{}, nil
	}
	out := make([]RecordRow, 0)
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT r.id, r.kind, r.author, r.deleted, r.body
		 FROM records r, json_each(r.body, '$.media') j
		 WHERE r.deleted IS NULL
		   AND r.kind NOT IN ('diary','draft','surprise')
		   AND j.value=?`,
		mid,
	)
	if err == nil {
		defer rows.Close()
		for rows.Next() {
			var r RecordRow
			if err := rows.Scan(&r.ID, &r.Kind, &r.Author, &r.Deleted, &r.Body); err != nil {
				return nil, err
			}
			out = append(out, r)
		}
		if err := rows.Err(); err != nil {
			return nil, err
		}
	}

	songRows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT r.id, r.kind, r.author, r.deleted, r.body
		 FROM records r
		 WHERE r.deleted IS NULL
		   AND r.kind NOT IN ('diary','draft','surprise')
		   AND json_extract(r.body, '$.song.mid')=?`,
		mid,
	)
	if err == nil {
		defer songRows.Close()
		for songRows.Next() {
			var r RecordRow
			if err := songRows.Scan(&r.ID, &r.Kind, &r.Author, &r.Deleted, &r.Body); err != nil {
				return nil, err
			}
			out = append(out, r)
		}
		if err := songRows.Err(); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// ListUserPrivateRecords returns a user's own non-deleted private records for media visibility checks.
func (s *Store) ListUserPrivateRecords(ctx context.Context, userID string) ([]RecordRow, error) {
	if !s.hasTable(ctx, "records") || userID == "" {
		return []RecordRow{}, nil
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, kind, body FROM records
		 WHERE deleted IS NULL AND author=? AND kind IN ('diary','draft','surprise')`,
		userID,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]RecordRow, 0)
	for rows.Next() {
		var r RecordRow
		if err := rows.Scan(&r.ID, &r.Kind, &r.Body); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// MediaInImportMessages reports whether mid is referenced by shared import_messages.
func (s *Store) MediaInImportMessages(ctx context.Context, mid string) (bool, error) {
	if !s.hasTable(ctx, "import_messages") || !s.hasColumn(ctx, "import_messages", "media_id") || mid == "" {
		return false, nil
	}
	var one int
	err := s.mainDB.QueryRowContext(ctx, "SELECT 1 FROM import_messages WHERE media_id=? LIMIT 1", mid).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}

// MediaIsUserAvatar reports whether mid is used as any user's avatar.
func (s *Store) MediaIsUserAvatar(ctx context.Context, mid string) (bool, error) {
	if !s.hasTable(ctx, "users") || mid == "" {
		return false, nil
	}
	var one int
	err := s.mainDB.QueryRowContext(ctx, "SELECT 1 FROM users WHERE avatar=? LIMIT 1", mid).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, nil
}
