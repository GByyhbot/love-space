package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
	"math"
	"time"
)

func (s *Service) checkCollector(ctx context.Context, t time.Time) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		now := float64(t.UnixMilli()) / 1000
		hour := t.In(spaceLocTx(ctx, c)).Hour()
		rows, e := c.QueryContext(ctx, "SELECT user,updated,coalesce(state_updated,0) FROM peer_location_latest WHERE updated>0 AND user IN (SELECT id FROM users)")
		if e != nil {
			return e
		}
		defer rows.Close()
		for rows.Next() {
			var uid string
			var updated, state float64
			if e = rows.Scan(&uid, &updated, &state); e != nil {
				return e
			}
			load := func(k string) (map[string]any, error) {
				var raw string
				v := map[string]any{}
				err := c.QueryRowContext(ctx, "SELECT value FROM app_state WHERE key=?", k+":"+uid).Scan(&raw)
				if errors.Is(err, sql.ErrNoRows) {
					return v, nil
				}
				if err != nil {
					return nil, err
				}
				if err = json.Unmarshal([]byte(raw), &v); err != nil || v == nil {
					return nil, errors.New("bad peer state")
				}
				return v, nil
			}
			exp, e := load("peer_collector_expected")
			if e != nil {
				return e
			}
			if exp["expected"] != true {
				continue
			}
			settings, e := load("peer_settings")
			if e != nil {
				return e
			}
			policy := extractPeerPolicy(settings)
			if policy["location_level"] == "off" || peerHaltState(policy, now)["halted"] == true {
				continue
			}
			st, e := load("peer_loc_stale_state")
			if e != nil {
				return e
			}
			minutes := 75
			if exp["sampling_mode"] == "continuous" {
				minutes = 45
			} else if exp["sample_interval_min"] == float64(60) {
				minutes = 135
			}
			if hour < 7 || hour >= 23 {
				minutes = min(240, minutes*2)
			}
			threshold := float64(minutes * 60)
			gap := now - updated
			outage := toFloatAny(st["outage_since"])
			detail := "后台定位权限或 GPS 信号疑似中断"
			if now-state >= threshold {
				detail = "进程/服务疑似已停止，请打开 App 恢复"
			}
			var title, key string
			switch {
			case st["armed"] == false && gap < 300 && updated > outage:
				title = fmt.Sprintf("✅ 定位已恢复连接（本次中断约 %d 分钟）", max(1, int(math.RoundToEven((updated-outage)/60))))
				key = fmt.Sprintf("peer-stale-recover:%s:%d:%d", uid, int64(outage), int64(updated))
				st = map[string]any{"armed": true, "outage_since": nil, "alerted_at": nil, "reminded_at": nil}
			case gap < threshold:
				continue
			case st["armed"] != false:
				title = fmt.Sprintf("定位采集已中断约 %d 分钟：%s", int(gap/60), detail)
				key = fmt.Sprintf("peer-stale:%s:%d:first", uid, int64(updated))
				st = map[string]any{"armed": false, "outage_since": updated, "alerted_at": now, "reminded_at": nil}
			case st["reminded_at"] == nil && now-toFloatAny(st["alerted_at"]) >= 43200:
				title = fmt.Sprintf("定位采集仍未恢复（已中断约 %d 小时）：%s", max(12, int(gap/3600)), detail)
				if outage == 0 {
					outage = updated
				}
				key = fmt.Sprintf("peer-stale:%s:%d:12h", uid, int64(outage))
				st["reminded_at"] = now
			default:
				continue
			}
			if e = store.InsertNoticeTx(ctx, c, "peer_alert", title, "", "", key, uid, now); e != nil {
				return e
			}
			b, _ := json.Marshal(st)
			if _, e = c.ExecContext(ctx, "INSERT OR REPLACE INTO app_state(key,value) VALUES(?,?)", "peer_loc_stale_state:"+uid, string(b)); e != nil {
				return e
			}
		}
		return rows.Err()
	})
}
