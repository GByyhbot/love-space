package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"
)

type cancellableFile struct {
	ctx context.Context
	r   io.Reader
}

func (f cancellableFile) Read(p []byte) (int, error) {
	if e := f.ctx.Err(); e != nil {
		return 0, e
	}
	return f.r.Read(p)
}

var buildingDir = regexp.MustCompile("^[.]building-([0-9]{1,10}|[a-z0-9_]{8})$")

// Called with backupOpMu held. Never follow links or remove a leased workspace.
func (s *Service) reapInterrupted() error {
	if err := reapWorkspaces(filepath.Join(s.cfg.DataDir, "backups"), buildingDir); err != nil {
		return err
	}
	return reapWorkspaces(filepath.Join(s.cfg.DataDir, "tmp"), verifyDir)
}

var verifyDir = regexp.MustCompile("^verify-[a-z0-9_]{8}$")
var replicaTmp = regexp.MustCompile("^[.]love-[A-Za-z0-9_]+[.]partial$")

func reapWorkspaces(dir string, pattern *regexp.Regexp) error {
	info, e := os.Lstat(dir)
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	if !info.IsDir() {
		return errors.New("unsafe backup root")
	}
	entries, e := os.ReadDir(dir)
	if e != nil {
		return e
	}
	for _, entry := range entries {
		if !entry.IsDir() || !pattern.MatchString(entry.Name()) {
			continue
		}
		st, e := entry.Info()
		if e != nil || time.Since(st.ModTime()) < time.Hour {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		leasePath := filepath.Join(path, ".love-backup-lock")
		if !isRegularNoSymlink(leasePath) {
			continue
		}
		lease, e := os.OpenFile(leasePath, os.O_RDWR, 0)
		if e != nil {
			continue
		}
		if holdBackup(lease) != nil {
			lease.Close()
			continue
		}
		// Windows cannot unlink an open lease. backupOpMu excludes other writers in the process.
		if runtime.GOOS == "windows" {
			lease.Close()
		}
		e = os.RemoveAll(path)
		lease.Close()
		if e != nil {
			return e
		}
	}
	return nil
}
func syncFolder(dir string) {
	if f, e := os.Open(dir); e == nil {
		_ = f.Sync()
		f.Close()
	}
}
func backupAlert(ctx context.Context, c *sql.Conn, code, msg string) error {
	return store.InsertNoticeTx(ctx, c, "backup", msg, "", "", "backup-"+code+":"+time.Now().UTC().Format(time.DateOnly), "", float64(time.Now().Unix()))
}
func (s *Service) pruneHistory(ctx context.Context, dir string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		var history map[string]json.RawMessage
		if e := workerSetting(ctx, c, "backup_health_v1", &history); e != nil {
			return e
		}
		changed := false
		for k, row := range history {
			if !backupName.MatchString(k) {
				continue
			}
			if _, e := os.Lstat(filepath.Join(dir, k)); !os.IsNotExist(e) {
				continue
			}
			var v struct{ Replica string }
			if e := json.Unmarshal(row, &v); e != nil {
				return e
			}
			if strings.EqualFold(v.Replica, "pending") {
				if e := backupAlert(ctx, c, "replica-expired", "未完成复制的旧备份已超出保留范围，请尽快检查副本目录"); e != nil {
					return e
				}
			}
			delete(history, k)
			changed = true
		}
		if !changed {
			return nil
		}
		b, e := json.Marshal(history)
		if e != nil {
			return e
		}
		_, e = c.ExecContext(ctx, "UPDATE settings SET value=? WHERE key='backup_health_v1'", string(b))
		return e
	})
}

func reapReplicaPartials(dir string) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.Type().IsRegular() || !replicaTmp.MatchString(entry.Name()) {
			continue
		}
		info, e := entry.Info()
		if e != nil || time.Since(info.ModTime()) < time.Hour {
			continue
		}
		path := filepath.Join(dir, entry.Name())
		f, e := os.OpenFile(path, os.O_RDWR, 0)
		if e != nil {
			continue
		}
		if holdBackup(f) == nil {
			_ = os.Remove(path)
		}
		f.Close()
	}
}
