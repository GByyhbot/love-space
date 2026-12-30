package service

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	musicLoginMu       sync.Mutex
	musicLoginSessions = make(map[string]musicLoginSession)
	musicPhoneRe       = regexp.MustCompile(`^1[3-9][0-9]{9}$`)
	musicCodeRe        = regexp.MustCompile(`^[0-9]{4,8}$`)
	musicUIDRe         = regexp.MustCompile(`^[0-9]{0,22}$`)
	musicURe           = regexp.MustCompile(`(?:^|;\s*)MUSIC_U=([^;\s]+)`)
)

type musicLoginSession struct {
	userID   string
	platform string
	mode     string
	value    string
	expires  time.Time
}

// MusicLoginInput mirrors app/music_login.py:Login.
type MusicLoginInput struct {
	Platform string
	Action   string
	Ticket   string
	Phone    string
	Code     string
	UserID   string
}

func newMusicLoginTicket(uid, platform, mode, value string) string {
	var b [24]byte
	_, _ = rand.Read(b[:])
	key := base64.RawURLEncoding.EncodeToString(b[:])
	now := time.Now()
	musicLoginMu.Lock()
	for k, v := range musicLoginSessions {
		if !v.expires.After(now) {
			delete(musicLoginSessions, k)
		}
	}
	musicLoginSessions[key] = musicLoginSession{
		userID: uid, platform: platform, mode: mode, value: value, expires: now.Add(180 * time.Second),
	}
	musicLoginMu.Unlock()
	return key
}

func musicLoginCall(ctx context.Context, client *http.Client, method, rawURL string, body any, params url.Values) (map[string]any, int, error) {
	if len(params) > 0 {
		rawURL += "?" + params.Encode()
	}
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, rd)
	if err != nil {
		return nil, 0, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, resp.StatusCode, err
	}
	return out, resp.StatusCode, nil
}

// MusicLogin implements POST /api/music/login (app/music_login.py).
func (s *Service) MusicLogin(ctx context.Context, user store.UserRow, clientIP string, in MusicLoginInput, nowSec float64) (map[string]any, error) {
	limits := map[string][2]int{
		"sms":    {1, 60},
		"verify": {5, 300},
		"qr":     {6, 60},
		"poll":   {60, 60},
	}
	lim, ok := limits[in.Action]
	if !ok {
		return nil, errValidation("不支持的登录方式")
	}
	if err := s.rateLimitOrError(ctx, "music-login-"+in.Action+"-"+user.ID, clientIP, lim[0], float64(lim[1]), nowSec); err != nil {
		return nil, err
	}
	cfg := s.loadMusicConfigMap(ctx)
	ncm, goBase, kg := musicLoginBases(cfg)
	mode := "sms"
	if in.Action == "qr" || in.Action == "poll" {
		mode = "qr"
	}
	if !slices.Contains(musicLoginMethods(cfg)[in.Platform], mode) {
		return nil, errValidation("请先在服务器配置该平台登录服务")
	}
	client := s.newMusicHTTPClient(cfg, 12*time.Second, false)
	netease := in.Platform == "netease"
	stamp := url.Values{"timestamp": {fmt.Sprintf("%d", time.Now().UnixMilli())}}
	endpoint := goBase + "/api/v1/system/qr_login/kugou"
	failMsg := "音乐登录服务暂时不可用，请检查服务器配置或稍后重试"

	switch in.Action {
	case "qr":
		var key, qrURL string
		if netease {
			kRes, _, err := musicLoginCall(ctx, client, http.MethodPost, ncm+"/login/qr/key", map[string]any{}, stamp)
			if err != nil {
				return nil, errValidation(failMsg)
			}
			dm, _ := kRes["data"].(map[string]any)
			key = stringOrEmpty(dm["unikey"])
			if key == "" {
				msg := stringOrEmpty(kRes["message"])
				if msg == "" {
					msg = "获取网易云二维码失败，请稍后重试"
				}
				return nil, errValidation(msg)
			}
			qRes, _, err := musicLoginCall(ctx, client, http.MethodPost, ncm+"/login/qr/create", map[string]any{"key": key}, stamp)
			if err != nil {
				return nil, errValidation(failMsg)
			}
			qd, _ := qRes["data"].(map[string]any)
			qrURL = stringOrEmpty(qd["qrurl"])
		} else {
			res, _, err := musicLoginCall(ctx, client, http.MethodPost, endpoint, map[string]any{}, nil)
			if err != nil {
				return nil, errValidation(failMsg)
			}
			dm, _ := res["data"].(map[string]any)
			key = stringOrEmpty(dm["key"])
			qrURL = stringOrEmpty(dm["url"])
		}
		if key == "" || qrURL == "" {
			return nil, errValidation(failMsg)
		}
		return map[string]any{
			"url":    qrURL,
			"ticket": newMusicLoginTicket(user.ID, in.Platform, mode, key),
		}, nil

	case "sms":
		if !musicPhoneRe.MatchString(in.Phone) {
			return nil, errValidation("请输入中国大陆手机号")
		}
		if netease {
			data, _, err := musicLoginCall(ctx, client, http.MethodPost, ncm+"/captcha/sent", map[string]any{"phone": in.Phone, "ctcode": "86"}, stamp)
			if err != nil {
				return nil, errValidation(failMsg)
			}
			codeF, _ := pyNumber(data["code"])
			if int(codeF) != 200 || data["data"] == false {
				msg := stringOrEmpty(data["message"])
				if msg == "" {
					msg = "短信发送失败，建议使用扫码登录或在官方客户端完成验证"
				}
				return nil, errValidation(msg)
			}
		} else {
			data, _, err := musicLoginCall(ctx, client, http.MethodPost, kg+"/captcha/sent", map[string]any{"mobile": in.Phone}, nil)
			if err != nil {
				return nil, errValidation(failMsg)
			}
			stF, _ := pyNumber(data["status"])
			if int(stF) != 1 {
				return nil, errValidation("短信发送失败，请检查号码或在官方客户端完成验证")
			}
		}
		return map[string]any{"ticket": newMusicLoginTicket(user.ID, in.Platform, mode, in.Phone)}, nil
	}

	// poll or verify require a valid active ticket
	musicLoginMu.Lock()
	sess, ok := musicLoginSessions[in.Ticket]
	musicLoginMu.Unlock()
	if !ok || !sess.expires.After(time.Now()) || sess.userID != user.ID || sess.platform != in.Platform || sess.mode != mode {
		return nil, &DomainError{Status: 410, Detail: "登录会话已失效，请重新获取"}
	}

	if in.Action == "poll" {
		var status string
		var data map[string]any
		if netease {
			p := url.Values{"timestamp": stamp["timestamp"], "noCookie": {"true"}}
			res, _, err := musicLoginCall(ctx, client, http.MethodPost, ncm+"/login/qr/check", map[string]any{"key": sess.value}, p)
			if err != nil {
				return nil, errValidation(failMsg)
			}
			data = res
			cF, _ := pyNumber(res["code"])
			switch int(cF) {
			case 800:
				status = "expired"
			case 801:
				status = "waiting"
			case 802:
				status = "scanned"
			case 803:
				status = "success"
			default:
				status = "failed"
			}
		} else {
			res, _, err := musicLoginCall(ctx, client, http.MethodGet, endpoint, nil, url.Values{"key": {sess.value}})
			if err != nil {
				return nil, errValidation(failMsg)
			}
			dm, _ := res["data"].(map[string]any)
			data = dm
			status = stringOrEmpty(dm["status"])
		}
		if status == "waiting" || status == "scanned" {
			out := map[string]any{"status": status}
			if netease && status == "scanned" {
				if nick := stringOrEmpty(data["nickname"]); nick != "" {
					out["nickname"] = truncateRunes(nick, 60)
				}
			}
			return out, nil
		}
		musicLoginMu.Lock()
		delete(musicLoginSessions, in.Ticket)
		musicLoginMu.Unlock()
		if status == "expired" {
			return map[string]any{"status": "expired"}, nil
		}
		if status != "success" {
			return nil, &DomainError{Status: 410, Detail: "二维码已过期或登录取消，请重新扫码"}
		}
		if netease {
			m := musicURe.FindStringSubmatch(stringOrEmpty(data["cookie"]))
			if len(m) < 2 || len(m[1]) > 3850 {
				return nil, errValidation("平台未返回有效登录态，请在官方客户端确认")
			}
			ck := "MUSIC_U=" + m[1]
			if _, err := s.UpdateMusicConfig(ctx, MusicConfigUpdateInput{NeteaseCookie: &ck}); err != nil {
				return nil, err
			}
		} else {
			ex, _ := data["extra"].(map[string]any)
			if stringOrEmpty(ex["cookie_saved"]) != "true" {
				return nil, errValidation("扫码成功，但音乐服务未保存登录态")
			}
		}
		return map[string]any{"status": "success"}, nil
	}

	// verify
	if !musicCodeRe.MatchString(in.Code) || !musicUIDRe.MatchString(in.UserID) {
		return nil, errValidation("请检查验证码或账号编号")
	}
	if netease {
		res, _, err := musicLoginCall(ctx, client, http.MethodPost, ncm+"/login/cellphone", map[string]any{
			"phone": sess.value, "captcha": in.Code, "countrycode": "86",
		}, stamp)
		if err != nil {
			return nil, errValidation(failMsg)
		}
		cF, _ := pyNumber(res["code"])
		if int(cF) != 200 {
			msg := stringOrEmpty(res["message"])
			if msg == "" {
				msg = "验证码无效或触发风控，建议改用扫码登录"
			}
			return nil, errValidation(msg)
		}
		m := musicURe.FindStringSubmatch(stringOrEmpty(res["cookie"]))
		if len(m) < 2 || len(m[1]) > 3850 {
			return nil, errValidation("平台未返回有效登录态，请在官方客户端确认")
		}
		ck := "MUSIC_U=" + m[1]
		if _, err := s.UpdateMusicConfig(ctx, MusicConfigUpdateInput{NeteaseCookie: &ck}); err != nil {
			return nil, err
		}
	} else {
		payload := map[string]any{"mobile": sess.value, "code": in.Code}
		if in.UserID != "" {
			payload["userid"] = in.UserID
		}
		res, _, err := musicLoginCall(ctx, client, http.MethodPost, kg+"/login/cellphone", payload, nil)
		if err != nil {
			return nil, errValidation(failMsg)
		}
		stF, _ := pyNumber(res["status"])
		dm, _ := res["data"].(map[string]any)
		if int(stF) != 1 || stringOrEmpty(dm["token"]) == "" || fmt.Sprint(dm["userid"]) == "" {
			return nil, errValidation("验证码无效，多账号请同时填写酷狗用户 ID")
		}
		var fields []string
		for _, k := range []string{"userid", "token", "vip_token", "vip_type", "t1"} {
			v := strings.TrimSpace(fmt.Sprint(dm[k]))
			if v != "" && v != "<nil>" && !strings.ContainsAny(v, "; \t\r\n") {
				fields = append(fields, k+"="+v)
			}
		}
		saved, _, err := musicLoginCall(ctx, client, http.MethodPost, goBase+"/api/v1/system/cookies", map[string]any{"kugou": strings.Join(fields, "; ")}, nil)
		if err != nil || stringOrEmpty(saved["status"]) != "ok" {
			return nil, errValidation(failMsg)
		}
	}
	musicLoginMu.Lock()
	delete(musicLoginSessions, in.Ticket)
	musicLoginMu.Unlock()
	return map[string]any{"status": "success"}, nil
}
