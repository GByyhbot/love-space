package store

import (
	"context"
)

// StorageMediaRow holds columns required by GET /api/storage.
type StorageMediaRow struct {
	Mime    string
	Size    int64
	Created float64
	Zone    string
}

// ListActiveRecordsOrdered loads all non-deleted records ordered by created (and id) ASC or DESC.
func (s *Store) ListActiveRecordsOrdered(ctx context.Context, desc bool) ([]RecordRow, error) {
	order := "ASC"
	if desc {
		order = "DESC"
	}
	rows, err := s.mainDB.QueryContext(
		ctx,
		`SELECT id, kind, author, body, created, updated, deleted, published, client_id
		 FROM records WHERE deleted IS NULL
		 ORDER BY created `+order+`, id `+order,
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

// ListRecordsByIDs loads active records by IDs in chunks of 500.
func (s *Store) ListRecordsByIDs(ctx context.Context, ids []string) (map[string]RecordRow, error) {
	out := make(map[string]RecordRow, len(ids))
	if len(ids) == 0 {
		return out, nil
	}
	const chunkSize = 500
	for pos := 0; pos < len(ids); pos += chunkSize {
		end := pos + chunkSize
		if end > len(ids) {
			end = len(ids)
		}
		chunk := ids[pos:end]
		marks := placeholders(len(chunk))
		args := make([]any, len(chunk))
		for i, id := range chunk {
			args[i] = id
		}
		rows, err := s.mainDB.QueryContext(
			ctx,
			`SELECT id, kind, author, body, created, updated, deleted, published, client_id
			 FROM records WHERE deleted IS NULL AND id IN (`+marks+`)`,
			args...,
		)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var r RecordRow
			if err := rows.Scan(
				&r.ID, &r.Kind, &r.Author, &r.Body, &r.Created, &r.Updated,
				&r.Deleted, &r.Published, &r.ClientID,
			); err != nil {
				_ = rows.Close()
				return nil, err
			}
			out[r.ID] = r
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return nil, err
		}
		_ = rows.Close()
	}
	return out, nil
}

// CountLikesAndCommentsByRecord returns per-record likes and comments counts.
// When recordIDs is nil, aggregates across all rows (used by yearbook).
func (s *Store) CountLikesAndCommentsByRecord(ctx context.Context, recordIDs []string) (likes map[string]int, comments map[string]int, err error) {
	likes = make(map[string]int)
	comments = make(map[string]int)
	if recordIDs == nil {
		for _, spec := range []struct {
			table string
			dst   map[string]int
		}{
			{"likes", likes},
			{"comments", comments},
		} {
			rows, qerr := s.mainDB.QueryContext(ctx, "SELECT record_id, count(*) FROM "+spec.table+" GROUP BY record_id")
			if qerr != nil {
				return nil, nil, qerr
			}
			for rows.Next() {
				var rid string
				var n int
				if serr := rows.Scan(&rid, &n); serr != nil {
					_ = rows.Close()
					return nil, nil, serr
				}
				spec.dst[rid] = n
			}
			if rerr := rows.Err(); rerr != nil {
				_ = rows.Close()
				return nil, nil, rerr
			}
			_ = rows.Close()
		}
		return likes, comments, nil
	}
	if len(recordIDs) == 0 {
		return likes, comments, nil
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
		for _, spec := range []struct {
			table string
			dst   map[string]int
		}{
			{"likes", likes},
			{"comments", comments},
		} {
			rows, qerr := s.mainDB.QueryContext(
				ctx,
				"SELECT record_id, count(*) FROM "+spec.table+" WHERE record_id IN ("+marks+") GROUP BY record_id",
				args...,
			)
			if qerr != nil {
				return nil, nil, qerr
			}
			for rows.Next() {
				var rid string
				var n int
				if serr := rows.Scan(&rid, &n); serr != nil {
					_ = rows.Close()
					return nil, nil, serr
				}
				spec.dst[rid] = n
			}
			if rerr := rows.Err(); rerr != nil {
				_ = rows.Close()
				return nil, nil, rerr
			}
			_ = rows.Close()
		}
	}
	return likes, comments, nil
}

// CountImageMediaIDs counts how many IDs in mediaIDs have MIME starting with image/.
func (s *Store) CountImageMediaIDs(ctx context.Context, mediaIDs []string) (int, error) {
	if len(mediaIDs) == 0 {
		return 0, nil
	}
	total := 0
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
		var n int
		if err := s.mainDB.QueryRowContext(
			ctx,
			"SELECT count(*) FROM media WHERE id IN ("+marks+") AND mime LIKE 'image/%'",
			args...,
		).Scan(&n); err != nil {
			return 0, err
		}
		total += n
	}
	return total, nil
}

// ListAllImageMediaIDs returns the set of all media IDs with image/* MIME.
func (s *Store) ListAllImageMediaIDs(ctx context.Context) (map[string]bool, error) {
	out := make(map[string]bool)
	rows, err := s.mainDB.QueryContext(ctx, "SELECT id FROM media WHERE mime LIKE 'image/%'")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out[id] = true
	}
	return out, rows.Err()
}

// ListMediaMimesByIDs returns a map of media_id -> mime for the requested IDs.
func (s *Store) ListMediaMimesByIDs(ctx context.Context, mediaIDs []string) (map[string]string, error) {
	out := make(map[string]string, len(mediaIDs))
	if len(mediaIDs) == 0 {
		return out, nil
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
		rows, err := s.mainDB.QueryContext(ctx, "SELECT id, mime FROM media WHERE id IN ("+marks+")", args...)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var id, mime string
			if err := rows.Scan(&id, &mime); err != nil {
				_ = rows.Close()
				return nil, err
			}
			out[id] = mime
		}
		if err := rows.Err(); err != nil {
			_ = rows.Close()
			return nil, err
		}
		_ = rows.Close()
	}
	return out, nil
}

// ListAllMediaForStorage returns mime/size/created/zone for all media rows.
func (s *Store) ListAllMediaForStorage(ctx context.Context) ([]StorageMediaRow, error) {
	rows, err := s.mainDB.QueryContext(ctx, "SELECT mime, size, created, zone FROM media")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []StorageMediaRow
	for rows.Next() {
		var r StorageMediaRow
		if err := rows.Scan(&r.Mime, &r.Size, &r.Created, &r.Zone); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// CountActiveMainAndPeriodRecords returns active main records count, active period.db count, and total media rows.
func (s *Store) CountActiveMainAndPeriodRecords(ctx context.Context) (mainCount int, periodCount int, mediaCount int, err error) {
	if err = s.mainDB.QueryRowContext(ctx, "SELECT count(*) FROM records WHERE deleted IS NULL").Scan(&mainCount); err != nil {
		return 0, 0, 0, err
	}
	if err = s.mainDB.QueryRowContext(ctx, "SELECT count(*) FROM media").Scan(&mediaCount); err != nil {
		return 0, 0, 0, err
	}
	if pdb := s.getPeriodDB(ctx); pdb != nil {
		if perr := pdb.QueryRowContext(ctx, "SELECT count(*) FROM period WHERE deleted IS NULL").Scan(&periodCount); perr != nil {
			periodCount = 0
		}
	}
	return mainCount, periodCount, mediaCount, nil
}
