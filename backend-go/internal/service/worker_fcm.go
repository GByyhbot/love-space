package service

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

const fcmHost = "fcm.googleapis.com"

var errFCMConfig = errors.New("invalid FCM proxy configuration")
var errFCMUnavailable = errors.New("FCM proxy unavailable before tunnel")

// Only the administrator-specified proxy may be private. The tunnel
// destination is fixed, independent of subscription data and global proxies.
func webPushClient(host string) (*http.Client, error) {
	if host != fcmHost {
		return notifyHTTP, nil
	}
	raw := strings.TrimSpace(os.Getenv("WEBPUSH_FCM_PROXY"))
	mode := strings.TrimSpace(os.Getenv("WEBPUSH_FCM_FALLBACK"))
	if mode != "" && mode != "off" && mode != "direct" {
		return nil, errFCMConfig
	}
	if raw == "" {
		if mode != "" {
			return nil, errFCMConfig
		}
		return notifyHTTP, nil
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" ||
		(u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.ForceQuery || strings.Contains(raw, "#") ||
		strings.Contains(u.Host, "%") || strings.HasSuffix(u.Host, ":") {
		return nil, errFCMConfig
	}
	if u.User != nil && (u.Scheme != "https" || u.User.Username() == "") {
		return nil, errFCMConfig
	}
	if v := u.Port(); v != "" {
		n, e := strconv.ParseUint(v, 10, 16)
		if e != nil || n == 0 {
			return nil, errFCMConfig
		}
	}
	tr := &http.Transport{
		DisableKeepAlives: true,
		Proxy: func(r *http.Request) (*url.URL, error) {
			if r.URL.Scheme != "https" || r.URL.User != nil || !strings.EqualFold(strings.TrimSuffix(r.URL.Hostname(), "."), fcmHost) || (r.URL.Port() != "" && r.URL.Port() != "443") {
				return nil, errFCMConfig
			}
			return u, nil
		},
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			c, e := (&net.Dialer{Timeout: 3 * time.Second}).DialContext(ctx, network, addr)
			if e != nil && ctx.Err() == nil {
				return nil, errFCMUnavailable
			}
			return c, e
		},
		TLSHandshakeTimeout: 5 * time.Second,
		OnProxyConnectResponse: func(_ context.Context, _ *url.URL, _ *http.Request, resp *http.Response) error {
			switch resp.StatusCode {
			case 200:
				return nil
			case 502, 503, 504:
				return errFCMUnavailable
			default:
				return errors.New("FCM proxy rejected tunnel")
			}
		},
	}
	c := *notifyHTTP
	c.Transport = tr
	if mode == "direct" {
		c.Transport = fcmFallback{proxy: tr, direct: notifyHTTP.Transport}
	}
	return &c, nil
}

type fcmFallback struct{ proxy, direct http.RoundTripper }

func (f fcmFallback) RoundTrip(req *http.Request) (*http.Response, error) {
	resp, err := f.proxy.RoundTrip(req)
	// Never replay a POST after a tunnel was established, even on timeout.
	if resp != nil || !errors.Is(err, errFCMUnavailable) || req.Context().Err() != nil || req.GetBody == nil {
		return resp, err
	}
	retry := req.Clone(req.Context())
	retry.Body, err = req.GetBody()
	if err != nil {
		return nil, err
	}
	upstreamFailure(req.Context(), "webpush", "fcm_proxy_fallback", 0, errFCMUnavailable, 1)
	return f.direct.RoundTrip(retry)
}
