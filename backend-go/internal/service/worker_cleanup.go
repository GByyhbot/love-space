package service

import (
	"context"
	"database/sql"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var workerResume = regexp.MustCompile("^resume-([a-f0-9]{64})[.](part|done)$")
var workerInbox = regexp.MustCompile("^([a-f0-9]{32})[.]")

// Keep references in the trash and encrypted records. Abort on decode failure.
func (s *Service) mediaReferences(ctx context.Context, c *sql.Conn) (map[string]bool, error) {
	used := map[string]bool{}
	rows, err := c.QueryContext(ctx, "SELECT id,kind,body FROM records")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id, kind, raw string
		if e := rows.Scan(&id, &kind, &raw); e != nil {
			return nil, e
		}
		_, b, e := s.decodeBody(id, kind, raw)
		if e != nil {
			return nil, e
		}
		if b["media"] != nil {
			items, ok := b["media"].([]any)
			if !ok {
				return nil, errors.New("invalid media reference")
			}
			for _, item := range items {
				mid, ok := item.(string)
				if !ok {
					return nil, errors.New("invalid media id")
				}
				used[mid] = true
			}
		}
		if song, ok := b["song"].(map[string]any); ok {
			used[stringOrEmpty(song["mid"])] = true
		}
	}
	if e := rows.Err(); e != nil {
		return nil, e
	}
	var space map[string]any
	if e := workerSetting(ctx, c, "space", &space); e != nil {
		return nil, e
	}
	used[stringOrEmpty(space["cover"])] = true
	used[stringOrEmpty(space["chat_bg_media"])] = true
	if people, ok := space["chat_bg_users"].(map[string]any); ok {
		for _, p := range people {
			if u, ok := p.(map[string]any); ok {
				used[stringOrEmpty(u["media"])] = true
			}
		}
	}
	var pose []string
	if e := workerSetting(ctx, c, "pose_ai_media", &pose); e != nil {
		return nil, e
	}
	for _, id := range pose {
		used[id] = true
	}
	refs, e := c.QueryContext(ctx, "SELECT avatar FROM users WHERE avatar IS NOT NULL UNION SELECT media_id FROM import_messages WHERE media_id!=''")
	if e != nil {
		return nil, e
	}
	defer refs.Close()
	for refs.Next() {
		var id string
		if e = refs.Scan(&id); e != nil {
			return nil, e
		}
		used[id] = true
	}
	return used, refs.Err()
}
func (s *Service) cleanup(ctx context.Context, t time.Time) error {
	backupOpMu.Lock()
	defer backupOpMu.Unlock()
	if err := s.reapInterrupted(); err != nil {
		return err
	}
	root, e := os.OpenRoot(s.cfg.DataDir)
	if e != nil {
		return e
	}
	defer root.Close()
	now := t.Unix()
	var paths []string
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		if _, e := c.ExecContext(ctx, "DELETE FROM notices WHERE seen=1 AND created<?", now-90*86400); e != nil {
			return e
		}
		rows, e := c.QueryContext(ctx, "SELECT id FROM media WHERE status!='processing' AND ((attached=0 AND created<?) OR created<?)", now-86400, now-30*86400)
		if e != nil {
			return e
		}
		defer rows.Close()
		var ids []string
		for rows.Next() {
			var id string
			if e = rows.Scan(&id); e != nil {
				return e
			}
			ids = append(ids, id)
		}
		if e = rows.Err(); e != nil {
			return e
		}
		if len(ids) == 0 {
			return nil
		}
		used, e := s.mediaReferences(ctx, c)
		if e != nil {
			return e
		}
		for _, id := range ids {
			if used[id] {
				continue
			}
			row, e := queryMediaFileRowTx(ctx, c, id)
			if e != nil {
				return e
			}
			if row == nil {
				continue
			}
			folder := mediaDirAt(s.cfg.DataDir, row.Zone, row.Mime, row.Created)
			names := mediaFileNames(*row)
			if row.Zone == "music" && strings.HasPrefix(row.Mime, "audio/") {
				names = []string{id + ".preview.m4a"}
				original := s.resolveMediaOriginalPath(*row)
				if original != "" {
					rel, err := filepath.Rel(s.cfg.DataDir, original)
					if err != nil || !filepath.IsLocal(rel) {
						return errors.New("invalid music file")
					}
					paths = append(paths, rel)
				}
			}
			for _, n := range names {
				if filepath.Base(n) != n || !strings.HasPrefix(n, id+".") || strings.ContainsAny(n, "/\\") {
					return errors.New("invalid media path")
				}
				rel, err := filepath.Rel(s.cfg.DataDir, filepath.Join(folder, n))
				if err != nil || !filepath.IsLocal(rel) {
					return errors.New("invalid media zone")
				}
				paths = append(paths, rel)
			}
			if _, e = c.ExecContext(ctx, "DELETE FROM media WHERE id=?", id); e != nil {
				return e
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	// Physical cleanup only after the database commit.
	for _, p := range paths {
		if err = root.Remove(p); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	for _, dir := range []string{"tmp", "backups", filepath.Join("media", "inbox")} {
		fi, e := root.Lstat(dir)
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return e
		}
		if !fi.IsDir() {
			continue
		}
		e = fs.WalkDir(root.FS(), filepath.ToSlash(dir), func(name string, d fs.DirEntry, e error) error {
			if e != nil {
				return e
			}
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if d.Type()&os.ModeSymlink != 0 || name == filepath.ToSlash(dir) {
				return nil
			}
			p := filepath.FromSlash(name)
			base := d.Name()
			if d.IsDir() && dir != "tmp" && dir != "backups" {
				return nil
			}
			info, e := d.Info()
			if e != nil {
				return e
			}
			age := t.Sub(info.ModTime())
			if d.IsDir() {
				if dir == "tmp" && strings.HasPrefix(base, "tmp") && age > time.Hour {
					if err := root.RemoveAll(p); err != nil {
						return err
					}
				}
				return fs.SkipDir
			}
			if !info.Mode().IsRegular() {
				return nil
			}
			switch dir {
			case "backups":
				if !strings.HasSuffix(base, ".partial") || age <= time.Hour {
					return nil
				}
			case "tmp":
				if age <= 24*time.Hour {
					return nil
				}
				if m := workerResume.FindStringSubmatch(base); m != nil {
					lock := lockForChunkKey(m[1])
					if !lock.TryLock() {
						return nil
					}
					defer lock.Unlock()
					if st, e := root.Lstat(p); e != nil || !st.Mode().IsRegular() || t.Sub(st.ModTime()) <= 24*time.Hour {
						return nil
					}
				} else if !strings.HasSuffix(base, ".zip") {
					return nil
				}
			default:
				if age <= 24*time.Hour {
					return nil
				}
				m := workerInbox.FindStringSubmatch(base)
				if m == nil {
					return nil
				}
				var exists int
				e := s.store.MainDB().QueryRowContext(ctx, "SELECT 1 FROM media WHERE id=?", m[1]).Scan(&exists)
				if !errors.Is(e, sql.ErrNoRows) {
					return e
				}
			}
			e = root.Remove(p)
			if os.IsNotExist(e) {
				return nil
			}
			return e
		})
		if e != nil && !os.IsNotExist(e) {
			return e
		}
	}
	return nil
}
