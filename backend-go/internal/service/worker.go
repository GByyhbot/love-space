package service

import (
	"context"
	"database/sql"
	"errors"
	"log"
	"sync"
	"time"
)

type stepResult struct {
	LastOK  *time.Time `json:"last_ok"`
	LastErr *time.Time `json:"last_error_at"`
	Error   string     `json:"last_error"`
}
type workerState struct {
	wake  chan struct{}
	mu    sync.Mutex
	last  *time.Time
	steps map[string]stepResult
}

func (w *workerState) snapshot() (any, map[string]stepResult) {
	w.mu.Lock()
	defer w.mu.Unlock()
	steps := map[string]stepResult{"schedule": {}, "cleanup": {}, "peer_cleanup": {}, "backup": {}}
	for k, v := range w.steps {
		if k != "peer_collector_stale" {
			steps[k] = v
		}
	}
	if w.last == nil {
		return nil, steps
	}
	return *w.last, steps
}
func (s *Service) maintenance(ctx context.Context) {
	for _, step := range []struct {
		name string
		run  func(context.Context, time.Time) error
	}{
		{"schedule", s.schedule}, {"cleanup", s.cleanup}, {"peer_cleanup", s.peerCleanup}, {"backup", s.automaticBackup}, {"peer_collector_stale", s.checkCollector},
	} {
		if ctx.Err() != nil {
			return
		}
		err := step.run(ctx, time.Now())
		if step.name == "backup" && err == nil {
			err = s.retryReplica(ctx)
		}
		now := time.Now().UTC()
		w := &s.worker
		w.mu.Lock()
		if w.steps == nil {
			w.steps = map[string]stepResult{}
		}
		v := w.steps[step.name]
		if err == nil {
			v.LastOK = &now
			v.Error = ""
		} else {
			v.LastErr = &now
			v.Error = "维护步骤失败"
			log.Printf("worker %s: %T", step.name, err)
		}
		w.steps[step.name] = v
		w.mu.Unlock()
	}
	now := time.Now().UTC()
	s.worker.mu.Lock()
	s.worker.last = &now
	s.worker.mu.Unlock()
}
func (s *Service) StartWorker(parent context.Context) (func(), error) {
	if !s.cfg.RunWorker {
		return func() {}, nil
	}
	release, err := acquireWorker(s.cfg.DataDir)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(parent)
	if err = s.recoverWork(ctx); err != nil {
		cancel()
		release()
		return nil, err
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer release()
		mediaDone := make(chan struct{})
		go func() {
			defer close(mediaDone)
			for ctx.Err() == nil {
				if e := s.processMedia(ctx); e != nil {
					log.Printf("media: %T", e)
				}
				select {
				case <-ctx.Done():
					return
				case <-time.After(2 * time.Second):
				}
			}
		}()
		defer func() { <-mediaDone }()
		var last, habit, music time.Time
		for ctx.Err() == nil {
			now := time.Now()
			if now.Sub(last) >= time.Minute {
				last = now
				s.maintenance(ctx)
			}
			if now.Sub(habit) >= 30*time.Second {
				habit = now
				if err := s.habits(ctx, now); err != nil {
					log.Printf("habit: %T", err)
				}
			}
			if now.Sub(music) >= 5*time.Minute {
				music = now
				if _, err := s.MusicDropScan(ctx, float64(now.Unix())); err != nil {
					log.Printf("music: %T", err)
				}
			}
			if e := s.deliver(ctx); e != nil {
				log.Printf("deliver: %T", e)
			}
			select {
			case <-ctx.Done():
				return
			case <-s.worker.wake:
			case <-time.After(5 * time.Second):
			}
		}
	}()
	return func() { cancel(); <-done }, nil
}
func (s *Service) recoverWork(ctx context.Context) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		for _, q := range []string{
			"UPDATE media SET status='pending' WHERE status='processing'",
			"UPDATE deliveries SET status='failed',error='服务重启前发送结果未知，请先检查渠道收件情况' WHERE status='sending'",
			"UPDATE push_outbox SET status='pending',next_at=unixepoch()+60 WHERE status='sending'",
			"UPDATE webpush_outbox SET status='pending',next_at=unixepoch()+60 WHERE status='sending'",
		} {
			if _, err := c.ExecContext(ctx, q); err != nil {
				return err
			}
		}
		return nil
	})
}
func (s *Service) peerCleanup(ctx context.Context, t time.Time) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		cut := t.Unix() - 15*86400
		for _, table := range []string{"peer_location_points", "peer_track_snap_cache", "peer_location_points_ms_backup", "peer_events"} {
			if table == "peer_location_points_ms_backup" {
				var ok int
				err := c.QueryRowContext(ctx, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", table).Scan(&ok)
				if errors.Is(err, sql.ErrNoRows) {
					continue
				}
				if err != nil {
					return err
				}
			}
			q := "DELETE FROM " + table + " WHERE created<?"
			if table == "peer_events" {
				q += " AND source='auto'"
			}
			if _, err := c.ExecContext(ctx, q, cut); err != nil {
				return err
			}
		}
		return nil
	})
}

func (s *Service) wakeDelivery() {
	select {
	case s.worker.wake <- struct{}{}:
	default:
	}
}
