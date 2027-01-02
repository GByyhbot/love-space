package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"time"
)

type deliveryJob struct {
	table, group, id, nid, user, event, title, target, kind, config string
	attempts                                                        int
	cutoff                                                          float64
}

func isQuiet(h, start, end int) bool {
	return start < end && h >= start && h < end || start > end && (h >= start || h < end)
}
func (s *Service) deliver(ctx context.Context) error {
	var errs []error
	for _, table := range []string{"deliveries", "push_outbox", "webpush_outbox"} {
		if e := s.deliverTable(ctx, table); e != nil {
			errs = append(errs, e)
		}
	}
	return errors.Join(errs...)
}
func (s *Service) deliverTable(ctx context.Context, table string) error {

	limit := 20
	if table == "webpush_outbox" {
		limit = 40
	}
	rows, e := s.store.MainDB().QueryContext(ctx, "SELECT id FROM "+table+" WHERE status='pending' AND next_at<=? ORDER BY next_at LIMIT ?", time.Now().Unix(), limit)
	if e != nil {
		return e
	}
	var ids []string
	for rows.Next() {
		var id string
		if e = rows.Scan(&id); e != nil {
			rows.Close()
			return e
		}
		ids = append(ids, id)
	}
	rows.Close()
	if e = rows.Err(); e != nil {
		return e
	}
	for _, id := range ids {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		j := deliveryJob{id: id, table: table}
		if e = s.claimDelivery(ctx, &j); e != nil {
			return e
		}
		if j.attempts == 0 {
			continue
		}
		status, err := s.sendJob(ctx, j)
		if err != nil && j.table == "webpush_outbox" {
			upstreamFailure(ctx, "webpush", "send", status, err, j.attempts)
		}
		finish, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		e = s.finishDelivery(finish, j, status, err)
		cancel()
		if e != nil {
			return e
		}
	}
	return nil
}
func (s *Service) claimDelivery(ctx context.Context, j *deliveryJob) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		now := time.Now()
		j.cutoff = float64(now.UnixMicro()) / 1e6
		var seen, attempts int
		base := "SELECT d.notice_id,n.user_id,n.event,n.seen,d.attempts,"
		common := []any{&j.nid, &j.user, &j.event, &seen, &attempts}
		end := " JOIN notices n ON n.id=d.notice_id WHERE d.id=? AND d.status='pending' AND d.next_at<=?"
		var e error
		switch j.table {
		case "deliveries":
			j.group = "channel_id"
			var enabled, start, stop, interval int
			e = c.QueryRowContext(ctx, base+"n.title,d.channel_id,c.kind,c.config,c.enabled,c.quiet_start,c.quiet_end,c.interval FROM deliveries d JOIN channels c ON c.id=d.channel_id"+end, j.id, j.cutoff).Scan(append(common, &j.title, &j.target, &j.kind, &j.config, &enabled, &start, &stop, &interval)...)
			if e == nil {
				if enabled == 0 || j.event == "chat" && seen != 0 {
					seen = 1
				} else {
					seen = 0
					if j.event != "test" {
						var recent sql.NullFloat64
						if e = c.QueryRowContext(ctx, "SELECT max(sent_at) FROM deliveries WHERE status='sent' AND channel_id=?", j.target).Scan(&recent); e != nil {
							return e
						}
						due := recent.Float64 + float64(interval)
						if isQuiet(now.In(spaceLocTx(ctx, c)).Hour(), start, stop) {
							due = j.cutoff + 300
						}
						if due > j.cutoff {
							_, e = c.ExecContext(ctx, "UPDATE deliveries SET next_at=? WHERE id=?", due, j.id)
							return e
						}
					}
				}
			}
		case "push_outbox":
			j.group = "user_id"
			e = c.QueryRowContext(ctx, base+"d.title,d.topic FROM push_outbox d"+end, j.id, j.cutoff).Scan(append(common, &j.title, &j.config)...)
			j.target = j.user
		case "webpush_outbox":
			j.group = "subscription_id"
			e = c.QueryRowContext(ctx, base+"d.subscription_id,s.payload FROM webpush_outbox d JOIN webpush_subscriptions s ON s.id=d.subscription_id"+end, j.id, j.cutoff).Scan(append(common, &j.target, &j.config)...)
		}
		if errors.Is(e, sql.ErrNoRows) {
			return nil
		}
		if e != nil {
			return e
		}
		if seen != 0 {
			_, e = c.ExecContext(ctx, "UPDATE "+j.table+" SET status='skipped' WHERE id=?", j.id)
			return e
		}
		r, e := c.ExecContext(ctx, "UPDATE "+j.table+" SET status='sending',attempts=attempts+1 WHERE id=? AND status='pending'", j.id)
		if e != nil {
			return e
		}
		if n, _ := r.RowsAffected(); n == 1 {
			j.attempts = attempts + 1
		}
		return nil
	})
}
func (s *Service) sendJob(ctx context.Context, j deliveryJob) (int, error) {
	if j.table == "push_outbox" {
		host := os.Getenv("NTFY_SERVER")
		if host == "" {
			host = "https://ntfy.350921.xyz"
		}
		if j.event == "chat" {
			j.title = "你有新的聊天消息"
		}
		return 0, sendChannel(ctx, "ntfy", map[string]any{"host": host, "topic": j.config}, j.title, "打开恋爱空间查看详情。", j.id)
	}
	if j.table == "webpush_outbox" {
		j.title = "你有一条新的提醒，打开空间查看。"
	}
	if j.event == "chat" {
		var count int
		if e := s.store.MainDB().QueryRowContext(ctx, "SELECT count(*) FROM notices WHERE user_id=? AND event='chat' AND seen=0 AND created<=?", j.user, j.cutoff).Scan(&count); e != nil {
			return 0, e
		}
		j.title = fmt.Sprintf("你有 %d 条新消息", count)
	}
	if j.table == "webpush_outbox" {
		return s.webDelivery(ctx, j.config, j.title, j.nid)
	}
	raw, e := s.keys.OpenChannel(j.config)
	if e != nil {
		return 0, e
	}
	var cfg map[string]any
	if e = json.Unmarshal(raw, &cfg); e != nil {
		return 0, e
	}
	return 0, sendChannel(ctx, j.kind, cfg, j.title, "打开你们的恋爱空间查看详情。", j.id)
}
func (s *Service) finishDelivery(ctx context.Context, j deliveryJob, code int, sendErr error) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		now := time.Now().Unix()
		if sendErr != nil {
			if j.table == "webpush_outbox" && (code == 404 || code == 410) {
				_, e := c.ExecContext(ctx, "DELETE FROM webpush_subscriptions WHERE id=?", j.target)
				return e
			}
			limit, delay, msg := 6, 30, "推送失败，稍后重试"
			if j.table == "deliveries" {
				limit, delay, msg = 4, 60, "发送失败，请检查渠道配置、网络和额度"
			}
			if j.table == "webpush_outbox" {
				msg = "浏览器推送失败，稍后重试"
			}
			status := "pending"
			if j.attempts >= limit {
				status = "failed"
			}
			_, e := c.ExecContext(ctx, "UPDATE "+j.table+" SET status=?,next_at=?,error=? WHERE id=? AND status='sending'", status, now+int64(min(3600, delay<<min(j.attempts, 8))), msg, j.id)
			return e
		}
		_, e := c.ExecContext(ctx, "UPDATE "+j.table+" SET status='sent',sent_at=?,error=NULL WHERE id=? AND status='sending'", now, j.id)
		if e == nil && j.event == "chat" {
			_, e = c.ExecContext(ctx, "UPDATE "+j.table+" SET status='merged' WHERE "+j.group+"=? AND status='pending' AND notice_id IN (SELECT id FROM notices WHERE event='chat' AND created<=?)", j.target, j.cutoff)
		}
		return e
	})
}
