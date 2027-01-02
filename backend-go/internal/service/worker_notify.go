package service

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	webpush "github.com/SherClockHolmes/webpush-go"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/smtp"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

func notifyDial(ctx context.Context, network, addr string) (net.Conn, error) {
	host, port, e := net.SplitHostPort(addr)
	if e != nil {
		return nil, e
	}
	allowed := false
	for _, v := range strings.Split(os.Getenv("NOTIFY_ALLOWED_PRIVATE_HOSTS"), ",") {
		if strings.EqualFold(strings.TrimSuffix(host, "."), strings.TrimSuffix(strings.TrimSpace(v), ".")) {
			allowed = true
		}
	}
	ips, e := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if e != nil {
		return nil, e
	}
	return dialResolved(ctx, network, port, ips, allowed, (&net.Dialer{}).DialContext)
}

// Try only addresses from the checked answer. Never replay the POST.
func dialResolved(ctx context.Context, network, port string, ips []netip.Addr, allowed bool, dial func(context.Context, string, string) (net.Conn, error)) (net.Conn, error) {
	if len(ips) == 0 {
		return nil, errors.New("empty DNS")
	}
	for _, ip := range ips {
		if !allowed && !isPublicIP(netip.Addr(ip)) {
			return nil, errors.New("non-public notification target")
		}
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	var last error
	for i, ip := range ips {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		deadline, _ := ctx.Deadline()
		budget := time.Until(deadline)
		if i+1 < len(ips) {
			budget = min(2*time.Second, budget/2)
		}
		attempt, done := context.WithTimeout(ctx, budget)
		conn, err := dial(attempt, network, net.JoinHostPort(ip.String(), port))
		done()
		if err == nil {
			return conn, nil
		}
		last = err
	}
	return nil, last
}

var notifyHTTP = &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{DialContext: notifyDial, DisableKeepAlives: true}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

func sendMail(ctx context.Context, f func(string) string, title, body, id string) error {
	h, p := f("host"), f("port")
	conn, e := notifyDial(ctx, "tcp", net.JoinHostPort(h, p))
	if e != nil {
		return e
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(15 * time.Second))
	cfg := &tls.Config{ServerName: h, MinVersion: tls.VersionTLS12}
	if p == "465" {
		conn = tls.Client(conn, cfg)
	}
	client, e := smtp.NewClient(conn, h)
	if e != nil {
		return e
	}
	defer client.Close()
	if p == "587" {
		if e = client.StartTLS(cfg); e != nil {
			return e
		}
	}
	if e = client.Auth(smtp.PlainAuth("", f("username"), f("password"), h)); e != nil {
		return e
	}
	if e = client.Mail(f("from")); e != nil {
		return e
	}
	if e = client.Rcpt(f("to")); e != nil {
		return e
	}
	w, e := client.Data()
	if e != nil {
		return e
	}
	if strings.ContainsAny(title+id, "\r\n") {
		return errors.New("invalid header")
	}
	_, e = fmt.Fprintf(w, "Subject: %s\r\nFrom: %s\r\nTo: %s\r\nMessage-ID: <%s@love-space.local>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n%s", mime.QEncoding.Encode("utf-8", title), f("from"), f("to"), id, body)
	if e != nil {
		return e
	}
	return w.Close()
}

func sendChannel(ctx context.Context, kind string, cfg map[string]any, title, body, id string) error {
	if e := validateChannelConfig(kind, cfg); e != nil {
		return e
	}
	f := func(k string) string { return configValStr(cfg[k]) }
	public := strings.TrimRight(os.Getenv("PUBLIC_URL"), "/")
	if public != "" {
		body += "\n" + public
	}
	text := title + "\n" + body
	endpoint := f("url")
	tok := f("token")
	var payload any
	switch kind {
	case "smtp":
		return sendMail(ctx, f, title, body, id)
	case "bark":
		if endpoint == "" {
			endpoint = "https://api.day.app"
		}
		endpoint = strings.TrimRight(endpoint, "/") + "/push"
		payload = map[string]string{"device_key": f("key"), "title": title, "body": body, "url": public, "group": "恋爱空间"}
	case "serverchan":
		for _, r := range f("key") {
			if !strings.ContainsRune("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", r) {
				return errors.New("invalid key")
			}
		}
		endpoint = "https://sctapi.ftqq.com/" + f("key") + ".send"
		payload = map[string]string{"title": title, "desp": body}
	case "pushplus":
		endpoint = "https://www.pushplus.plus/send"
		payload = map[string]string{"token": tok, "title": title, "content": body, "template": "txt"}
	case "telegram":
		endpoint = "https://api.telegram.org/bot" + url.PathEscape(tok) + "/sendMessage"
		payload = map[string]any{"chat_id": f("chat_id"), "text": text, "parse_mode": "HTML", "disable_web_page_preview": true}
	case "dingtalk", "wecom":
		if kind == "dingtalk" {
			ts := strconv.FormatInt(time.Now().UnixMilli(), 10)
			mac := hmac.New(sha256.New, []byte(f("secret")))
			mac.Write([]byte(ts + "\n" + f("secret")))
			endpoint = "https://oapi.dingtalk.com/robot/send?access_token=" + url.QueryEscape(tok) + "&timestamp=" + ts + "&sign=" + url.QueryEscape(base64.StdEncoding.EncodeToString(mac.Sum(nil)))
		}
		payload = map[string]any{"msgtype": "text", "text": map[string]string{"content": text}}
	case "feishu":
		ts := strconv.FormatInt(time.Now().Unix(), 10)
		mac := hmac.New(sha256.New, []byte(ts+"\n"+f("secret")))
		endpoint = "https://open.feishu.cn/open-apis/bot/v2/hook/" + url.PathEscape(tok) + "?timestamp=" + ts + "&sign=" + url.QueryEscape(base64.StdEncoding.EncodeToString(mac.Sum(nil)))
		payload = map[string]any{"msg_type": "text", "content": map[string]string{"text": text}}
	case "ntfy":
		endpoint = strings.TrimRight(f("host"), "/") + "/" + strings.TrimLeft(f("topic"), "/")
	case "webhook":
		payload = map[string]string{"id": id, "title": title, "body": body, "url": public}
	default:
		return errors.New("unsupported notification")
	}
	if _, e := validateHTTPSNotifyURL(endpoint); e != nil {
		return e
	}
	data, e := json.Marshal(payload)
	if e != nil {
		return e
	}
	if kind == "ntfy" {
		data = []byte(text)
	}
	req, e := http.NewRequestWithContext(ctx, "POST", endpoint, bytes.NewReader(data))
	if e != nil {
		return e
	}
	req.Header.Set("Idempotency-Key", id)
	if kind == "ntfy" {
		req.Header.Set("Title", "LoveSpace")
		req.Header.Set("Tags", "heart")
	} else {
		req.Header.Set("Content-Type", "application/json")
	}
	if kind == "webhook" && tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	resp, e := notifyHTTP.Do(req)
	if e != nil {
		return e
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return errors.New("notification rejected")
	}
	if kind == "ntfy" || kind == "webhook" {
		return nil
	}
	var result map[string]any
	if e = json.NewDecoder(io.LimitReader(resp.Body, 65536)).Decode(&result); e != nil {
		return e
	}
	key := "code"
	var want any = float64(0)
	switch kind {
	case "wecom", "dingtalk":
		key = "errcode"
	case "feishu":
		key = "StatusCode"
	case "bark", "pushplus":
		want = float64(200)
	case "telegram":
		key = "ok"
		want = true
	}
	if result[key] != want {
		return errors.New("provider rejected notification")
	}
	return nil
}

func (s *Service) webDelivery(ctx context.Context, token, msg, nid string) (int, error) {
	raw, e := s.keys.OpenWebPushSub(token)
	if e != nil {
		return 0, e
	}
	var sub webpush.Subscription
	if e = json.Unmarshal(raw, &sub); e != nil {
		return 0, e
	}
	host, e := validateHTTPSNotifyURL(sub.Endpoint)
	if e != nil {
		return 0, e
	}
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	if !(host == "fcm.googleapis.com" || strings.HasSuffix(host, ".push.services.mozilla.com") || strings.HasSuffix(host, ".notify.windows.com") || strings.HasSuffix(host, ".push.apple.com")) {
		return 0, errors.New("bad push host")
	}
	pub, e := s.keys.WebPushPublicKey()
	if e != nil {
		return 0, e
	}
	priv, e := s.keys.VAPIDPrivateKey()
	if e != nil {
		return 0, e
	}
	data, _ := json.Marshal(map[string]string{"title": "恋爱空间", "body": msg, "url": "/#notices", "tag": "love-" + nid[:min(len(nid), 24)]})
	origin := strings.TrimRight(os.Getenv("PUBLIC_URL"), "/")
	if origin == "" {
		origin = "love-space@example.invalid"
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	client, e := webPushClient(host)
	if e != nil {
		return 0, e
	}
	resp, e := webpush.SendNotificationWithContext(ctx, data, &sub, &webpush.Options{HTTPClient: client, Subscriber: origin, TTL: 86400, VAPIDPublicKey: pub, VAPIDPrivateKey: priv})
	if e != nil {
		return 0, e
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		return resp.StatusCode, errors.New("push rejected")
	}
	return resp.StatusCode, nil
}
