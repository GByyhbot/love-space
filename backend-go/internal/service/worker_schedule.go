package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"sort"
	"strconv"
	"time"
	_ "time/tzdata"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

func workerSetting(ctx context.Context, c *sql.Conn, key string, dest any) error {
	var raw string
	err := c.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", key).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	return json.Unmarshal([]byte(raw), dest)
}
func dueAnniversary(date, today time.Time, annual any) time.Time {
	if annual == false {
		return date
	}
	for year := today.Year(); year <= today.Year()+1; year++ {
		var next time.Time
		if annual == "lunar" {
			l, ok := lunarFromSolar(date)
			if !ok {
				break
			}
			next, ok = lunarAnniversary(l, year)
			if !ok {
				continue
			}
		} else {
			next = time.Date(year, date.Month(), date.Day(), 0, 0, 0, 0, time.UTC)
			if next.Month() != date.Month() {
				next = next.AddDate(0, 0, -1)
			}
		}
		if !next.Before(today) {
			return next
		}
	}
	return date
}
func (s *Service) periodDue(ctx context.Context, today time.Time) (string, string) {
	rows, err := s.store.QueryPeriodRecords(ctx, store.PeriodRecordQuery{Limit: -1})
	if err != nil {
		return "", ""
	}
	type segment struct {
		day    time.Time
		length int
	}
	var segs []segment
	for _, r := range rows {
		_, b, e := s.decodeBody(r.ID, r.Kind, r.Body)
		if e != nil {
			continue
		}
		start := stringOrEmpty(b["start"])
		if len(start) < 10 {
			continue
		}
		t, e := time.Parse(time.DateOnly, start[:10])
		if e != nil {
			continue
		}
		segs = append(segs, segment{t, min(15, max(1, int(toFloatAny(b["length"]))))})
	}
	if len(segs) == 0 {
		return "", ""
	}
	sort.Slice(segs, func(i, j int) bool { return segs[i].day.Before(segs[j].day) })
	var last, end time.Time
	sum, count := 0, 0
	for _, v := range segs {
		if v.day.After(end.AddDate(0, 0, 1)) {
			gap := int(v.day.Sub(last).Hours() / 24)
			if gap >= 15 && gap <= 60 {
				sum += gap
				count++
			}
			last = v.day
		}
		if until := v.day.AddDate(0, 0, v.length-1); until.After(end) {
			end = until
		}
	}
	cycle := 28
	if count > 0 {
		cycle = int(math.RoundToEven(float64(sum) / float64(count)))
	}
	next := last.AddDate(0, 0, cycle)
	key := next.Format(time.DateOnly)
	days := int(next.Sub(today).Hours() / 24)
	lead, e := strconv.Atoi(os.Getenv("PERIOD_REMIND_DAYS"))
	if e != nil {
		lead = 2
	}
	switch {
	case days == max(1, lead):
		return fmt.Sprintf("预计 %d 天后经期会来，提前准备一下", days), "period-soon:" + key
	case days == 0:
		return "预计今天经期会来", "period-today:" + key
	case days <= -3:
		return fmt.Sprintf("这次经期已经推迟 %d 天，记一笔就能重新推算", -days), "period-late:" + key
	}
	return "", ""
}
func (s *Service) schedule(ctx context.Context, t time.Time) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		var space map[string]any
		if err := workerSetting(ctx, c, "space", &space); err != nil {
			return err
		}
		day := t.In(resolveSpaceLocation(space)).Format(time.DateOnly)
		today, _ := time.Parse(time.DateOnly, day)
		now := float64(t.UnixMilli()) / 1000
		notify := func(event, title, id, actor, key string) error {
			return store.InsertNoticeTx(ctx, c, event, title, id, actor, key, "", now)
		}
		rows, err := c.QueryContext(ctx, "SELECT id,author,kind,body FROM records WHERE deleted IS NULL AND kind IN ('surprise','anniversary','wish')")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id, author, kind, raw string
			if err = rows.Scan(&id, &author, &kind, &raw); err != nil {
				return err
			}
			_, b, e := s.decodeBody(id, kind, raw)
			if e != nil {
				return e
			}
			switch kind {
			case "surprise":
				if at, ok := b["publish_at"].(float64); ok && at <= now {
					delete(b, "publish_at")
					b["was_surprise"] = true
					body, e := json.Marshal(b)
					if e != nil {
						return e
					}
					if _, e = c.ExecContext(ctx, "UPDATE records SET kind='post',body=?,published=?,updated=? WHERE id=?", string(body), now, now, id); e != nil {
						return e
					}
					err = notify("surprise", "有一份为你准备的惊喜公开了", id, author, "surprise:"+id)
				}
			case "anniversary":
				date, e := time.Parse(time.DateOnly, stringOrEmpty(b["date"]))
				if e != nil {
					return e
				}
				due := dueAnniversary(date, today, b["annual"])
				lead := 1
				if v, ok := b["remind_days"].(float64); ok {
					lead = int(v)
				}
				if !due.Before(today) && !due.After(today.AddDate(0, 0, lead)) {
					err = notify(kind, "一个重要的纪念日快到了", id, "", "anniversary:"+id+":"+due.Format(time.DateOnly))
				}
			case "wish":
				if target := stringOrEmpty(b["target"]); target != "" && target <= day && b["done"] != true {
					err = notify(kind, "有一个共同愿望到了约定日期", id, "", "wish:"+id+":"+target)
				}
			}
			if err != nil {
				return err
			}
		}
		if err = rows.Err(); err != nil {
			return err
		}
		if title, key := s.periodDue(ctx, today); key != "" {
			if err = notify("period", title, "", "", key); err != nil {
				return err
			}
		}
		if start, e := time.Parse(time.DateOnly, stringOrEmpty(space["since"])); e == nil {
			days := int(today.Sub(start).Hours()/24) + 1
			switch days {
			case 100, 200, 300, 365, 520, 600, 730, 800, 1000, 1314, 1500, 1825, 2000, 2555, 3000, 3650, 5000, 5555, 7300, 10000, 13140, 18250:
				if err = notify("anniversary", fmt.Sprintf("今天是你们相恋 %d 天，值得记一笔", days), "", "", fmt.Sprintf("milestone:%d", days)); err != nil {
					return err
				}
			}
		}
		free, _, err := diskUsage(s.cfg.DataDir)
		if err != nil {
			return err
		}
		low, e := strconv.Atoi(os.Getenv("LOW_STORAGE_MB"))
		if e != nil {
			low = 1024
		}
		if low > 0 && free < uint64(low)<<20 {
			if err = notify("storage", "空间剩余容量不足，请检查存储", "", "", "storage:"+day); err != nil {
				return err
			}
		}
		if _, err = c.ExecContext(ctx, "DELETE FROM sessions WHERE expires<?", now); err != nil {
			return err
		}
		_, err = c.ExecContext(ctx, "DELETE FROM auth_attempts WHERE start<?", now-86400)
		return err
	})
}
func (s *Service) habits(ctx context.Context, t time.Time) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, c *sql.Conn) error {
		local := t.In(spaceLocTx(ctx, c))
		if local.Hour() < 20 {
			return nil
		}
		day := local.Format(time.DateOnly)
		rows, e := c.QueryContext(ctx, "SELECT r.id,r.body,u.id FROM records r CROSS JOIN users u WHERE r.kind='habit' AND r.deleted IS NULL AND NOT EXISTS(SELECT 1 FROM checks WHERE record_id=r.id AND author=u.id AND day=?)", day)
		if e != nil {
			return e
		}
		defer rows.Close()
		for rows.Next() {
			var id, raw, user string
			if e = rows.Scan(&id, &raw, &user); e != nil {
				return e
			}
			_, b, e := s.decodeBody(id, "habit", raw)
			if e != nil {
				return e
			}
			title := stringOrEmpty(b["title"])
			if title == "" {
				title = "共同打卡"
			}
			if e = store.InsertNoticeTx(ctx, c, "habit", "「"+title+"」今天还没打卡，一起坚持一下", id, "", "habit:"+id+":"+day+":"+user, user, float64(t.Unix())); e != nil {
				return e
			}
		}
		return rows.Err()
	})
}
