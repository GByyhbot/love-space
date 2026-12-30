package httpapi

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
)

var ssePaddingFrame = ": padding " + strings.Repeat(" ", 2048) + "\n\n"

func (s *Server) handleRoutes(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.svc.GetRoutes())
}

func (s *Server) handleSetTyping(w http.ResponseWriter, r *http.Request) {
	typing := true
	raw, err := io.ReadAll(io.LimitReader(r.Body, 4096))
	if err == nil && len(raw) > 0 {
		var m map[string]any
		if json.Unmarshal(raw, &m) == nil && m != nil {
			if b, ok := m["typing"].(bool); ok && !b {
				typing = false
			}
		}
	}
	s.svc.SetTyping(currentUser(r).ID, typing, s.nowFn())
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	user := currentUser(r)
	tokenHash := crypto.DigestToken(sessionToken(r))
	slot, err := s.svc.AcquireSSESlot(user.ID)
	if err != nil {
		s.writeServiceError(w, err)
		return
	}
	defer s.svc.ReleaseSSESlot(slot)

	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Time{})

	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("X-Accel-Buffering", "no")
	h.Set("Cache-Control", "no-cache")
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)

	if _, err := io.WriteString(w, "retry: 3000\n\n"); err != nil {
		return
	}
	_ = rc.Flush()

	ctx := r.Context()
	previous := ""
	hasPrev := false
	rounds := 0

	for {
		select {
		case <-ctx.Done():
			return
		case <-slot.Done:
			return
		default:
		}

		nowSec := s.nowFn()
		probe, ok, err := s.store.ProbeSSE(ctx, tokenHash, user.ID, rounds%10 == 0, nowSec)
		if err != nil || !ok {
			return
		}
		peerTyping := s.svc.PeerIsTyping(user.ID, nowSec)
		sig := service.SSESignature(probe, peerTyping)

		var frame string
		if !hasPrev {
			previous = sig
			hasPrev = true
			frame = ssePaddingFrame
		} else if sig != previous {
			payload := service.BuildSSEPayload(probe, peerTyping, previous)
			payload["rev"] = sig
			payload["ts"] = int64(nowSec * 1000)
			raw, _ := json.Marshal(payload)
			frame = "data: " + string(raw) + "\n\n"
			previous = sig
		} else {
			frame = ": heartbeat\n\n"
		}
		if _, err := io.WriteString(w, frame); err != nil {
			return
		}
		_ = rc.Flush()

		rounds++
		timer := time.NewTimer(5 * time.Second)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-slot.Done:
			timer.Stop()
			return
		case <-slot.Wake:
			timer.Stop()
		case <-timer.C:
		}
	}
}
