package httpapi

import (
	"context"
	"crypto/subtle"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/model"
)

const (
	proxyHeaderName        = "x-love-proxy-token"
	accessCtxKey    ctxKey = "access_info"
)

var (
	lanPrefixes = mustParsePrefixes([]string{
		"127.0.0.0/8",
		"10.0.0.0/8",
		"172.16.0.0/12",
		"192.168.0.0/16",
		"169.254.0.0/16",
		"::1/128",
		"fc00::/7",
		"fe80::/10",
	})
	portDigitsRe = regexp.MustCompile(`^[0-9]{1,5}$`)
)

func mustParsePrefixes(list []string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(list))
	for _, s := range list {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}

func isLAN(addr netip.Addr, ok bool) bool {
	if !ok {
		return false
	}
	for _, p := range lanPrefixes {
		if p.Contains(addr) {
			return true
		}
	}
	return false
}

var errProxyDenied = errors.New("proxy denied")

type accessInfo struct {
	peer         string
	client       string
	proxied      bool
	https        bool
	authority    config.Authority
	lanHTTP      bool
	mode         string
	clientSource string
}

func requestAccess(r *http.Request) accessInfo {
	if ai, ok := r.Context().Value(accessCtxKey).(accessInfo); ok {
		return ai
	}
	rawPeer := r.RemoteAddr
	if host, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		rawPeer = host
	}
	client := rawPeer
	if client == "" {
		client = "local"
	}
	return accessInfo{peer: rawPeer, client: client, mode: "direct", clientSource: "peer"}
}

func clientIP(r *http.Request) string {
	return requestAccess(r).client
}

func singleHeader(h http.Header, name string) (string, error) {
	vals := h.Values(name)
	if len(vals) > 1 {
		return "", errors.New("重复的请求头")
	}
	if len(vals) == 0 {
		return "", nil
	}
	return strings.TrimSpace(vals[0]), nil
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] > 127 {
			return false
		}
	}
	return true
}

func authenticateProxy(h http.Header, rules map[config.Authority]string, host string) (config.Authority, error) {
	supplied := h.Values(proxyHeaderName)
	if len(supplied) != 1 || !isASCII(supplied[0]) {
		return config.Authority{}, errProxyDenied
	}
	proto, err := singleHeader(h, "x-forwarded-proto")
	if err != nil || strings.ToLower(proto) != "https" {
		return config.Authority{}, errProxyDenied
	}
	external, err := singleHeader(h, "x-forwarded-host")
	if err != nil {
		return config.Authority{}, errProxyDenied
	}
	if external == "" {
		external = host
	}
	auth, err := config.ParseAuthority(external, true)
	if err != nil {
		return config.Authority{}, err
	}
	portStr, err := singleHeader(h, "x-forwarded-port")
	if err != nil {
		return config.Authority{}, errProxyDenied
	}
	if portStr != "" {
		if !portDigitsRe.MatchString(portStr) {
			return config.Authority{}, errProxyDenied
		}
		if u, uerr := url.Parse("//" + external); uerr == nil && u.Port() == "" {
			auth, err = config.ParseAuthority(external+":"+portStr, true)
			if err != nil {
				return config.Authority{}, err
			}
		}
		pInt, _ := strconv.Atoi(portStr)
		if auth.Port != pInt {
			return config.Authority{}, errProxyDenied
		}
	}
	expected, ok := rules[auth]
	if !ok || subtle.ConstantTimeCompare([]byte(expected), []byte(supplied[0])) != 1 {
		return config.Authority{}, errProxyDenied
	}
	return auth, nil
}

func resolveAccess(r *http.Request, cfg *config.Config) (accessInfo, error) {
	rawPeer := r.RemoteAddr
	if host, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		rawPeer = host
	}
	peer, peerOK := config.ParseIP(rawPeer)
	_, proxied := cfg.TrustedProxyIPs[peer]

	host, err := singleHeader(r.Header, "Host")
	if err != nil {
		return accessInfo{}, err
	}
	if host == "" {
		host = r.Host
	}
	https := r.TLS != nil
	client := rawPeer
	if peerOK {
		client = peer.String()
	}
	rules := cfg.ProxyAuthRules[peer]

	var auth config.Authority
	mode := "direct"
	clientSource := "peer"
	if len(rules) > 0 {
		auth, err = authenticateProxy(r.Header, rules, host)
		if err != nil {
			return accessInfo{}, err
		}
		proxied = true
		https = true
		mode = "credential"
	} else if len(r.Header.Values(proxyHeaderName)) > 0 {
		return accessInfo{}, errProxyDenied
	} else if proxied {
		mode = "ip"
		proto, err := singleHeader(r.Header, "x-forwarded-proto")
		if err != nil {
			return accessInfo{}, err
		}
		proto = strings.ToLower(proto)
		if proto != "" && proto != "https" && proto != "http" {
			return accessInfo{}, errors.New("无效代理协议")
		}
		https = proto == "https"
		if xfh, err := singleHeader(r.Header, "x-forwarded-host"); err != nil {
			return accessInfo{}, err
		} else if xfh != "" {
			host = xfh
		}
		realIP, err := singleHeader(r.Header, "x-real-ip")
		if err != nil {
			return accessInfo{}, err
		}
		xff, err := singleHeader(r.Header, "x-forwarded-for")
		if err != nil {
			return accessInfo{}, err
		}
		lastXFF := ""
		if xff != "" {
			parts := strings.Split(xff, ",")
			lastXFF = strings.TrimSpace(parts[len(parts)-1])
		}
		cand := realIP
		if cand == "" {
			cand = lastXFF
		}
		if fwdIP, ok := config.ParseIP(cand); ok {
			client = fwdIP.String()
			if realIP != "" {
				clientSource = "x-real-ip"
			} else {
				clientSource = "x-forwarded-for"
			}
		}
	}
	if len(rules) == 0 {
		auth, err = config.ParseAuthority(host, https)
		if err != nil {
			return accessInfo{}, err
		}
	}

	name := auth.Host
	nameIP, nameIsIP := config.ParseIP(name)
	localName := isLAN(nameIP, nameIsIP) || name == "localhost.localdomain" ||
		(!nameIsIP && (!strings.Contains(name, ".") ||
			strings.HasSuffix(name, ".lan") ||
			strings.HasSuffix(name, ".local") ||
			strings.HasSuffix(name, ".home") ||
			strings.HasSuffix(name, ".internal")))

	forwardedHeaders := false
	for _, key := range []string{
		"forwarded", "x-forwarded-host", "x-forwarded-proto", "x-forwarded-for",
		"x-forwarded-port", "x-real-ip", "x-real-proto",
	} {
		if len(r.Header.Values(key)) > 0 {
			forwardedHeaders = true
			break
		}
	}
	lanHTTP := !https && !proxied && isLAN(peer, peerOK) && localName && !forwardedHeaders

	if client == "" {
		client = "local"
	}
	return accessInfo{
		peer:         rawPeer,
		client:       client,
		proxied:      proxied,
		https:        https,
		authority:    auth,
		lanHTTP:      lanHTTP,
		mode:         mode,
		clientSource: clientSource,
	}, nil
}

func buildCSP(cfg *config.Config) string {
	pushOrigin := config.DefaultNtfyServerURL
	if cfg.NtfyServer != "" {
		pushOrigin = cfg.NtfyServer
	}
	u, err := url.Parse(pushOrigin)
	pushHost := "ntfy.350921.xyz"
	pushPort := ""
	if err == nil && u.Hostname() != "" {
		pushHost = u.Hostname()
		if strings.Contains(pushHost, ":") && !strings.HasPrefix(pushHost, "[") {
			pushHost = "[" + pushHost + "]"
		}
		if p := u.Port(); p != "" && p != "443" {
			pushPort = ":" + p
		}
	}
	routeSrc := strings.Join(config.RouteOrigins(), " ")
	connectSrc := "connect-src 'self' https://" + pushHost + pushPort + " wss://" + pushHost + pushPort
	if routeSrc != "" {
		connectSrc += " " + routeSrc
	}
	return "default-src 'self'; img-src 'self' blob: data: https:; media-src 'self' blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; frame-src 'self'; " + connectSrc + "; frame-ancestors 'none'; base-uri 'self'; form-action 'self'"
}

type jsonWriter struct {
	http.ResponseWriter
	gzip bool
}

func (j jsonWriter) Unwrap() http.ResponseWriter { return j.ResponseWriter }

func parseOrigin(raw string) (config.Authority, bool) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || !strings.EqualFold(raw, u.Scheme+"://"+u.Host) {
		return config.Authority{}, false
	}
	a, err := config.ParseAuthority(u.Host, u.Scheme == "https")
	return a, err == nil
}

func allowsOrigin(ctx accessInfo, cfg *config.Config, raw string) bool {
	a, ok := parseOrigin(raw)
	if !ok {
		return false
	}
	if a == ctx.authority {
		return true
	}
	if !ctx.https || !a.HTTPS {
		return false
	}
	allowed := append(config.RouteOrigins(), strings.TrimRight(cfg.PublicURL, "/"))
	for _, host := range cfg.AllowedHosts {
		allowed = append(allowed, "https://"+host)
	}
	for _, entry := range allowed {
		if v, ok := parseOrigin(entry); ok && a == v {
			return true
		}
	}
	return false
}

func protectionMiddleware(cfg *config.Config) func(http.Handler) http.Handler {
	csp := buildCSP(cfg)
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			ctx, err := resolveAccess(r, cfg)
			if err != nil {
				if errors.Is(err, errProxyDenied) {
					w.Header().Set("Cache-Control", "no-store")
					writeJSON(w, http.StatusForbidden, model.ErrorResponse{Detail: "代理认证失败"})
					return
				}
				writeJSON(w, http.StatusBadRequest, model.ErrorResponse{Detail: "请求头或代理配置无效"})
				return
			}
			// Strip proxy auth credential before downstream handlers.
			r.Header.Del(proxyHeaderName)

			if !ctx.https && !ctx.lanHTTP && r.URL.Path != "/healthz" {
				if strings.HasPrefix(cfg.PublicURL, "https://") && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
					target := cfg.PublicURL + r.URL.Path
					if r.URL.RawQuery != "" {
						target += "?" + r.URL.RawQuery
					}
					http.Redirect(w, r, target, http.StatusPermanentRedirect)
					return
				}
				writeJSON(w, http.StatusForbidden, model.ErrorResponse{Detail: "请通过 HTTPS 域名访问恋爱空间"})
				return
			}

			if r.Method == http.MethodPost || r.Method == http.MethodPut || r.Method == http.MethodPatch || r.Method == http.MethodDelete {
				// The gallery omits the custom header, but still requires Origin validation.
				if r.URL.Path != "/api/proxy" && r.Header.Get("X-Love-Space") != "1" {
					writeJSON(w, 403, model.ErrorResponse{Detail: "请求校验失败，请刷新页面"})
					return
				}
				origins := r.Header.Values("Origin")
				if len(origins) > 1 || len(origins) == 1 && !allowsOrigin(ctx, cfg, origins[0]) {
					writeJSON(w, 403, model.ErrorResponse{Detail: "来源校验失败"})
					return
				}
			}
			h := w.Header()
			h.Set("X-Content-Type-Options", "nosniff")
			h.Set("Referrer-Policy", "same-origin")
			h.Set("X-Frame-Options", "DENY")
			h.Set("Content-Security-Policy", csp)
			if ctx.https {
				h.Set("Strict-Transport-Security", "max-age=31536000")
			}
			if strings.HasPrefix(r.URL.Path, "/api/") {
				if r.URL.Path == "/api/events" {
					h.Set("Cache-Control", "no-cache")
				} else {
					h.Set("Cache-Control", "no-store")
				}
			} else if strings.HasPrefix(r.URL.Path, "/media/") {
				h.Set("Cache-Control", "private, max-age=0, must-revalidate")
			}

			rWithAccess := r.WithContext(context.WithValue(r.Context(), accessCtxKey, ctx))
			next.ServeHTTP(jsonWriter{w, strings.Contains(r.Header.Get("Accept-Encoding"), "gzip")}, rWithAccess)
		})
	}
}

func recoverMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				writeJSON(w, http.StatusInternalServerError, model.ErrorResponse{Detail: "服务器内部错误"})
			}
		}()
		next.ServeHTTP(w, r)
	})
}

func timeoutMiddleware(d time.Duration) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodGet && r.URL.Path == "/api/events" {
				next.ServeHTTP(w, r)
				return
			}
			effective := d
			if r.Method == http.MethodPost && (r.URL.Path == "/api/media" || r.URL.Path == "/api/media/chunk") {
				effective = 10 * time.Minute
			}
			ctx, cancel := context.WithTimeout(r.Context(), effective)
			defer cancel()
			next.ServeHTTP(w, r.WithContext(ctx))
		})
	}
}
