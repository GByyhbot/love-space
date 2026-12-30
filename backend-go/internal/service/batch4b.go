package service

import (
	"fmt"
	"strconv"
	"strings"
	"sync"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	typingTTLSec  = 5.0
	sseMaxPerUser = 8
	sseMaxTotal   = 24
)

var spaceRouteList = []map[string]string{
	{"name": "Cloudflare 隧道", "url": "https://love.yangyuhui.xyz/"},
	{"name": "节点小宝", "url": "https://love-space.iepose.cn/"},
	{"name": "腾讯云 CloudBase", "url": "https://love.350921.xyz/"},
	{"name": "Lucky 直连", "url": "https://love-space.yangyuhui.xyz:4019/"},
	{"name": "内网直连", "url": "http://192.168.31.95:1314/"},
}

// SSESlot represents one active SSE connection for a user.
type SSESlot struct {
	UserID   string
	Wake     chan struct{}
	Done     chan struct{}
	closeMu  sync.Mutex
	closed   bool
	released bool
}

func (sl *SSESlot) closeDone() {
	sl.closeMu.Lock()
	if !sl.closed {
		sl.closed = true
		close(sl.Done)
	}
	sl.closeMu.Unlock()
}

// GetRoutes implements GET /api/routes.
func (s *Service) GetRoutes() map[string]any {
	return map[string]any{"routes": spaceRouteList}
}

// SetTyping implements POST /api/typing (in-memory only, 5s TTL, wakes SSE).
func (s *Service) SetTyping(userID string, typing bool, nowSec float64) {
	s.typingMu.Lock()
	if s.typing == nil {
		s.typing = make(map[string]float64)
	}
	if !typing {
		delete(s.typing, userID)
	} else {
		s.typing[userID] = nowSec + typingTTLSec
	}
	s.typingMu.Unlock()
	s.WakeSSE()
}

// PeerIsTyping returns 1 if any other user has a non-expired typing heartbeat.
func (s *Service) PeerIsTyping(userID string, nowSec float64) int {
	s.typingMu.Lock()
	defer s.typingMu.Unlock()
	for k, deadline := range s.typing {
		if deadline < nowSec {
			delete(s.typing, k)
		}
	}
	for k := range s.typing {
		if k != userID {
			return 1
		}
	}
	return 0
}

// AcquireSSESlot registers an SSE slot, evicting the oldest slot for the same user
// if >= 8, and returning 503 if global active slots >= 24.
func (s *Service) AcquireSSESlot(userID string) (*SSESlot, error) {
	var evicted []*SSESlot
	s.sseMu.Lock()
	if s.sseSlots == nil {
		s.sseSlots = make(map[string][]*SSESlot)
	}
	list := s.sseSlots[userID]
	for len(list) >= sseMaxPerUser {
		old := list[0]
		list = list[1:]
		old.released = true
		evicted = append(evicted, old)
	}
	s.sseSlots[userID] = list

	total := 0
	for _, ul := range s.sseSlots {
		total += len(ul)
	}
	if total >= sseMaxTotal {
		if len(list) == 0 {
			delete(s.sseSlots, userID)
		}
		s.sseMu.Unlock()
		for _, old := range evicted {
			old.closeDone()
		}
		return nil, &DomainError{Status: 503, Detail: "实时连接数已达上限，请关闭多余标签页后重试"}
	}
	slot := &SSESlot{
		UserID: userID,
		Wake:   make(chan struct{}, 1),
		Done:   make(chan struct{}),
	}
	s.sseSlots[userID] = append(list, slot)
	s.sseMu.Unlock()

	for _, old := range evicted {
		old.closeDone()
	}
	return slot, nil
}

// ReleaseSSESlot removes a slot idempotently.
func (s *Service) ReleaseSSESlot(slot *SSESlot) {
	if slot == nil {
		return
	}
	s.sseMu.Lock()
	if slot.released {
		s.sseMu.Unlock()
		slot.closeDone()
		return
	}
	slot.released = true
	list := s.sseSlots[slot.UserID]
	for i, it := range list {
		if it == slot {
			list = append(list[:i], list[i+1:]...)
			break
		}
	}
	if len(list) == 0 {
		delete(s.sseSlots, slot.UserID)
	} else {
		s.sseSlots[slot.UserID] = list
	}
	s.sseMu.Unlock()
	slot.closeDone()
}

// WakeSSE signals every active SSE connection to re-probe immediately.
func (s *Service) WakeSSE() {
	s.sseMu.Lock()
	for _, list := range s.sseSlots {
		for _, sl := range list {
			select {
			case sl.Wake <- struct{}{}:
			default:
			}
		}
	}
	s.sseMu.Unlock()
}

// SSESignature formats the 8-segment signature matching app/event_routes.py.
func SSESignature(st *store.SSEProbeState, peerTyping int) string {
	return fmt.Sprintf("%d:%d:%d:%d:%d:%d:%d:%d",
		st.Revision, st.PrivateRevision, st.Unread,
		st.ChatRevision, st.OtherRevision, peerTyping,
		st.PeerRevision, st.WatchRevision,
	)
}

// BuildSSEPayload matches app/event_routes.py:_sse_payload.
func BuildSSEPayload(cur *store.SSEProbeState, peerTyping int, previous string) map[string]any {
	parts := strings.Split(previous, ":")
	prevInt := func(idx int) int64 {
		if idx >= len(parts) {
			return -1
		}
		v, err := strconv.ParseInt(parts[idx], 10, 64)
		if err != nil {
			return -1
		}
		return v
	}
	changed := cur.Revision != prevInt(0) || cur.PrivateRevision != prevInt(1) || cur.Unread != prevInt(2)
	var chat, other, peer, watch bool
	if len(parts) < 5 {
		chat, other, peer, watch = true, true, true, true
	} else {
		chat = cur.ChatRevision != prevInt(3)
		other = cur.OtherRevision != prevInt(4)
		peer = len(parts) < 7 || cur.PeerRevision != prevInt(6)
		watch = len(parts) < 8 || cur.WatchRevision != prevInt(7)
	}
	return map[string]any{
		"refresh": changed,
		"unread":  cur.Unread,
		"chat":    chat,
		"other":   other,
		"typing":  peerTyping != 0,
		"peer":    peer,
		"watch":   watch,
	}
}
