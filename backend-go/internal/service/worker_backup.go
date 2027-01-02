package service

import (
	"context"
	"database/sql"
	"fmt"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
	"os"
	"time"
)

func (s *Service) automaticBackup(ctx context.Context, t time.Time) error {
	var users int
	if err := s.store.MainDB().QueryRowContext(ctx, "SELECT count(*) FROM users").Scan(&users); err != nil {
		return err
	}
	anchors := map[string]float64{}
	for _, key := range []string{"last_backup", "last_backup_manual", "backup_retry_at"} {
		b, _, err := s.store.GetSettingRaw(ctx, key)
		if err != nil {
			return err
		}
		anchors[key] = parseSettingFloat(b)
	}
	now := float64(t.UnixMilli()) / 1000
	day := t.UTC().Format(time.DateOnly)
	last := anchors["last_backup"]
	newest := max(last, anchors["last_backup_manual"])
	if users > 0 && (last == 0 || now-last >= 86400) && now >= anchors["backup_retry_at"] {
		var err error
		if os.Getenv("BACKUP_PASSWORD") == "" {
			err = fmt.Errorf("no password")
		} else {
			_, err = s.makeBackup(ctx, now, true)
		}
		if err == nil {
			return nil
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if e := s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
			_, e := c.ExecContext(ctx, "INSERT OR REPLACE INTO settings(key,value) VALUES('backup_retry_at',?)", fmt.Sprintf("%.3f", max(now, float64(time.Now().Unix()))+3600))
			if e != nil {
				return e
			}
			title, key := "自动备份失败，请检查存储和目录权限", "backup-failed:"
			if os.Getenv("BACKUP_PASSWORD") == "" {
				title, key = "未设置备份密码，已跳过备份：请在服务器环境变量里配置 BACKUP_PASSWORD", "backup-no-password:"
			}
			return store.InsertNoticeTx(ctx, c, "backup", title, "", "", key+day, "", now)
		}); e != nil {
			return e
		}
	}
	if newest > 0 && now-newest >= 172800 {
		return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
			return store.InsertNoticeTx(ctx, c, "backup", fmt.Sprintf("已有 %d 小时没有成功备份，请检查备份密码与存储空间", int((now-newest)/3600)), "", "", "backup-stale:"+day, "", now)
		})
	}
	return nil
}
