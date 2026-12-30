package service

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

func marshalCompactNoEscape(v any) (string, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return "", err
	}
	return string(bytes.TrimSuffix(buf.Bytes(), []byte("\n"))), nil
}

var (
	noticeWSRe = regexp.MustCompile(`\s+`)

	sharedEditKinds = map[string]bool{
		"trip": true, "album": true, "anniversary": true, "wish": true,
		"habit": true, "quest": true, "ledger": true, "music": true, "period": true,
	}
)

func errBadRequest(msg string) error { return &DomainError{Status: 400, Detail: msg} }
func errForbidden(msg string) error  { return &DomainError{Status: 403, Detail: msg} }

func noticePlain(text any) string {
	s, ok := text.(string)
	if !ok {
		return ""
	}
	return strings.TrimSpace(noticeWSRe.ReplaceAllString(s, " "))
}

func noticeExcerpt(text any, limit int) string {
	s := noticePlain(text)
	r := []rune(s)
	if len(r) <= limit {
		return s
	}
	return string(r[:limit]) + "…"
}

func buildCommentNoticeTitle(content string) string {
	ex := noticeExcerpt(content, 30)
	if ex != "" {
		return "对方评论了你的记录：" + ex
	}
	return "对方评论了你的记录"
}

func buildCheckNoticeTitle(body map[string]any) string {
	title := noticePlain(body["title"])
	if title != "" {
		return "对方完成了打卡「" + title + "」"
	}
	return "对方完成了一次打卡"
}

func (s *Service) getVisibleRecordTx(ctx context.Context, conn *sql.Conn, rid, userID string, editable bool) (*store.RecordRow, error) {
	row, err := store.GetRecordTx(ctx, conn, rid)
	if err != nil {
		return nil, err
	}
	if row == nil || !isVisibleRow(*row, userID) {
		return nil, errNotFound("记录不存在")
	}
	if row.Kind == "post" {
		_, otherPersonal, err := s.store.GetAlbumLockSetsConn(ctx, conn, userID)
		if err != nil {
			return nil, err
		}
		if len(otherPersonal) > 0 {
			var body map[string]any
			if json.Unmarshal([]byte(row.Body), &body) == nil && body != nil {
				if alb, _ := body["album"].(string); alb != "" {
					if _, hidden := otherPersonal[alb]; hidden {
						return nil, errNotFound("记录不存在")
					}
				}
			}
		}
	}
	if editable && row.Author != userID && !sharedEditKinds[row.Kind] {
		return nil, errForbidden("只有作者可以修改这条记录")
	}
	return row, nil
}

func spaceTodayTx(ctx context.Context, conn *sql.Conn, nowSec float64) string {
	var raw string
	tzName := "Asia/Shanghai"
	err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='space'").Scan(&raw)
	if err == nil && raw != "" {
		var m map[string]any
		if json.Unmarshal([]byte(raw), &m) == nil && m != nil {
			if tz, ok := m["timezone"].(string); ok && strings.TrimSpace(tz) != "" {
				tzName = strings.TrimSpace(tz)
			}
		}
	}
	loc := resolveSpaceLocation(map[string]any{"timezone": tzName})
	return time.Unix(0, int64(nowSec*1e9)).In(loc).Format("2006-01-02")
}

// MarkOneNoticeRead implements POST /api/notices/{notice_id}/read.
func (s *Service) MarkOneNoticeRead(ctx context.Context, user store.UserRow, noticeID string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(
			ctx,
			"UPDATE notices SET seen=1 WHERE id=? AND user_id=? AND event!='chat'",
			noticeID, user.ID,
		)
		if err != nil {
			return err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if affected == 0 {
			return errNotFound("提醒不存在")
		}
		return nil
	})
}

// MarkNoticesRead implements POST /api/notices/read.
func (s *Service) MarkNoticesRead(ctx context.Context, user store.UserRow, recordID, event string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		switch {
		case recordID != "":
			_, err := conn.ExecContext(ctx, "UPDATE notices SET seen=1 WHERE user_id=? AND record_id=?", user.ID, recordID)
			return err
		case event != "":
			_, err := conn.ExecContext(ctx, "UPDATE notices SET seen=1 WHERE user_id=? AND event=?", user.ID, event)
			return err
		default:
			_, err := conn.ExecContext(ctx, "UPDATE notices SET seen=1 WHERE user_id=?", user.ID)
			return err
		}
	})
}

// DeleteReadNotices implements DELETE /api/notices/read.
func (s *Service) DeleteReadNotices(ctx context.Context, user store.UserRow) (int64, error) {
	var deleted int64
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(
			ctx,
			"DELETE FROM notices WHERE user_id=? AND seen=1 AND event!='chat'",
			user.ID,
		)
		if err != nil {
			return err
		}
		deleted, err = res.RowsAffected()
		return err
	})
	return deleted, err
}

// ToggleLike implements POST /api/records/{rid}/like.
func (s *Service) ToggleLike(ctx context.Context, user store.UserRow, rid string, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, false)
		if err != nil {
			return err
		}
		var one int
		qerr := conn.QueryRowContext(ctx, "SELECT 1 FROM likes WHERE record_id=? AND user_id=?", rid, user.ID).Scan(&one)
		if qerr == nil {
			if _, err := conn.ExecContext(ctx, "DELETE FROM likes WHERE record_id=? AND user_id=?", rid, user.ID); err != nil {
				return err
			}
		} else if errors.Is(qerr, sql.ErrNoRows) {
			if _, err := conn.ExecContext(ctx, "INSERT INTO likes VALUES (?,?)", rid, user.ID); err != nil {
				return err
			}
			_, isPriv := privateKinds[row.Kind]
			if !isPriv && row.Kind != "chat" {
				if err := store.InsertNoticeTx(ctx, conn, "comment", "对方喜欢了你的记录", rid, user.ID, "like:"+rid, row.Author, nowSec); err != nil {
					return err
				}
			}
		} else {
			return qerr
		}
		return store.BumpSharedTx(ctx, conn, row.Kind == "chat")
	})
}

// AddComment implements POST /api/records/{rid}/comments.
func (s *Service) AddComment(ctx context.Context, user store.UserRow, rid, content string, nowSec float64) (string, error) {
	var cid string
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, false)
		if err != nil {
			return err
		}
		cid = store.NewUUIDHex()
		if _, err := conn.ExecContext(ctx, "INSERT INTO comments VALUES (?,?,?,?,?)", cid, rid, user.ID, content, nowSec); err != nil {
			return err
		}
		if err := store.BumpSharedTx(ctx, conn, row.Kind == "chat"); err != nil {
			return err
		}
		if _, isPriv := privateKinds[row.Kind]; !isPriv {
			title := buildCommentNoticeTitle(content)
			if err := store.InsertNoticeTx(ctx, conn, "comment", title, rid, user.ID, "", row.Author, nowSec); err != nil {
				return err
			}
		}
		return nil
	})
	return cid, err
}

// DeleteComment implements DELETE /api/comments/{cid}.
func (s *Service) DeleteComment(ctx context.Context, user store.UserRow, cid string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		res, err := conn.ExecContext(ctx, "DELETE FROM comments WHERE id=? AND author=?", cid, user.ID)
		if err != nil {
			return err
		}
		affected, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if affected == 0 {
			return errNotFound("评论不存在或不是你发布的")
		}
		return nil
	})
}

// UpsertAnswer implements POST /api/records/{rid}/answer.
func (s *Service) UpsertAnswer(ctx context.Context, user store.UserRow, rid, content string, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, false)
		if err != nil {
			return err
		}
		if row.Kind != "question" {
			return errValidation("这不是问答")
		}
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO answers VALUES (?,?,?)
			 ON CONFLICT(record_id, author) DO UPDATE SET content=excluded.content`,
			rid, user.ID, content,
		); err != nil {
			return err
		}
		day := spaceTodayTx(ctx, conn, nowSec)
		return store.InsertNoticeTx(ctx, conn, "activity", "对方回答了情侣问答", rid, user.ID, "answer:"+rid+":"+user.ID+":"+day, "", nowSec)
	})
}

// CheckHabit implements POST /api/records/{rid}/check.
func (s *Service) CheckHabit(ctx context.Context, user store.UserRow, rid string, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, false)
		if err != nil {
			return err
		}
		if row.Kind != "habit" {
			return errValidation("这不是打卡目标")
		}
		day := spaceTodayTx(ctx, conn, nowSec)
		res, err := conn.ExecContext(ctx, "INSERT OR IGNORE INTO checks VALUES (?,?,?)", rid, user.ID, day)
		if err != nil {
			return err
		}
		inserted, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if inserted > 0 {
			_, bodyMap, err := s.decodeBody(row.ID, row.Kind, row.Body)
			if err != nil {
				return err
			}
			title := buildCheckNoticeTitle(bodyMap)
			return store.InsertNoticeTx(ctx, conn, "activity", title, rid, user.ID, "check:"+rid+":"+user.ID+":"+day, "", nowSec)
		}
		return nil
	})
}

// TogglePin implements POST /api/records/{rid}/pin.
func (s *Service) TogglePin(ctx context.Context, user store.UserRow, rid string, nowSec float64) (bool, error) {
	var pinned bool
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, true)
		if err != nil {
			return err
		}
		if row.Kind != "chat" {
			return errBadRequest("只有聊天消息可以置顶")
		}
		_, data, err := s.decodeBody(row.ID, row.Kind, row.Body)
		if err != nil {
			return err
		}
		pinned = !isTruthy(data["pinned"])
		data["pinned"] = pinned
		encoded, err := marshalCompactNoEscape(data)
		if err != nil {
			return err
		}
		_, err = conn.ExecContext(ctx, "UPDATE records SET body=?, updated=? WHERE id=?", encoded, nowSec, rid)
		return err
	})
	return pinned, err
}

// RecallChat implements POST /api/records/{rid}/recall.
func (s *Service) RecallChat(ctx context.Context, user store.UserRow, rid string, nowSec float64) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		row, err := s.getVisibleRecordTx(ctx, conn, rid, user.ID, true)
		if err != nil {
			return err
		}
		if row.Kind != "chat" {
			return errBadRequest("只有悄悄话可以撤回")
		}
		if nowSec-row.Created > 120 {
			return errBadRequest("超过两分钟的消息不能撤回啦")
		}
		_, data, err := s.decodeBody(row.ID, row.Kind, row.Body)
		if err != nil {
			return err
		}
		if isTruthy(data["recalled"]) {
			return nil
		}
		oldMedia := extractMediaIDs(data)
		delete(data, "media")
		data["recalled"] = true
		data["content"] = ""
		encoded, err := marshalCompactNoEscape(data)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx, "UPDATE records SET body=?, updated=? WHERE id=?", encoded, nowSec, rid); err != nil {
			return err
		}
		for _, mid := range oldMedia {
			var one int
			qerr := conn.QueryRowContext(ctx, "SELECT 1 FROM records WHERE body LIKE ? LIMIT 1", "%"+mid+"%").Scan(&one)
			if errors.Is(qerr, sql.ErrNoRows) {
				if _, err := conn.ExecContext(ctx, "UPDATE media SET attached=0 WHERE id=?", mid); err != nil {
					return err
				}
			} else if qerr != nil {
				return qerr
			}
		}
		return nil
	})
}
