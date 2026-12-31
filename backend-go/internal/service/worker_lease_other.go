//go:build !linux

package service

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
)

// Separate SQLite file: never hold the application's writer lock while idle.
// An OS-released lock avoids stale leases after crashes or long backups.
func acquireWorker(dir string) (func(), error) {
	db, err := sql.Open("sqlite", filepath.Join(dir, "worker-lock.db"))
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	conn, err := db.Conn(context.Background())
	if err != nil {
		db.Close()
		return nil, err
	}
	release := func() { conn.Close(); db.Close() }
	if _, err = conn.ExecContext(context.Background(), "BEGIN EXCLUSIVE"); err != nil {
		release()
		return nil, fmt.Errorf("worker lock: %w", err)
	}
	return release, nil
}

func holdBackup(f *os.File) error { return nil }
