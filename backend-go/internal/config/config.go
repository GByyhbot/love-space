package config

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const (
	DefaultListenAddr    = "127.0.0.1:8000"
	DefaultNtfyServerURL = "https://ntfy.350921.xyz"
)

// SpaceRouteURLs mirrors app/config.py SPACE_ROUTES for CSP connect-src and origin checks.
var SpaceRouteURLs = []string{
	"https://love.yangyuhui.xyz/",
	"https://love-space.iepose.cn/",
	"https://love.350921.xyz/",
	"https://love-space.yangyuhui.xyz:4019/",
	"http://192.168.31.95:1314/",
}

// Authority mirrors Python request_context.py authority tuple (https, hostname, port).
type Authority struct {
	HTTPS bool
	Host  string
	Port  int
}

// Config holds runtime settings for the Go service.
type Config struct {
	DataDir           string
	ListenAddr        string
	RunWorker         bool
	WatchServerHPP    bool
	NtfyEnabled       bool
	NtfyServer        string
	SetupToken        string
	MaxUploadMB       int
	PublicURL         string
	AllowedHosts      []string
	TrustedProxyIPs   map[netip.Addr]struct{}
	ProxyAuthRules    map[netip.Addr]map[Authority]string
	ReadHeaderTimeout time.Duration
	ReadTimeout       time.Duration
	WriteTimeout      time.Duration
	IdleTimeout       time.Duration
	RequestTimeout    time.Duration
	ShutdownTimeout   time.Duration
}

var (
	authorityRe = regexp.MustCompile(`^(?:[a-zA-Z0-9_.-]+|\[[a-fA-F0-9:.]+\])(?::[0-9]+)?$`)
	proxyTokRe  = regexp.MustCompile(`^[A-Za-z0-9_-]{43,128}$`)
)

// Python defaults only an absent variable to "0"; an explicit empty value enables HPP.
func watchServerHPP() bool {
	raw, ok := os.LookupEnv("WATCH_SERVER_HPP")
	if !ok {
		return false
	}
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "0", "false", "off", "no":
		return false
	default:
		return true
	}
}

// Load parses and validates environment variables.
func Load() (*Config, error) {
	rawData := strings.TrimSpace(os.Getenv("DATA_DIR"))
	if rawData == "" {
		rawData = "data"
	}
	absData, err := filepath.Abs(rawData)
	if err != nil {
		return nil, fmt.Errorf("invalid DATA_DIR: %w", err)
	}

	listenAddr := strings.TrimSpace(os.Getenv("LISTEN_ADDR"))
	if listenAddr == "" {
		listenAddr = DefaultListenAddr
	}
	if _, _, err := net.SplitHostPort(listenAddr); err != nil {
		return nil, fmt.Errorf("invalid LISTEN_ADDR %q: %w", listenAddr, err)
	}

	runWorker := strings.EqualFold(strings.TrimSpace(os.Getenv("RUN_WORKER")), "true")
	maxUploadMB := 250
	if raw := strings.TrimSpace(os.Getenv("MAX_UPLOAD_MB")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			maxUploadMB = n
		}
	}
	ntfyEnv := strings.ToLower(strings.TrimSpace(os.Getenv("NTFY_ENABLED")))
	ntfyEnabled := ntfyEnv == "1" || ntfyEnv == "true" || ntfyEnv == "yes" || ntfyEnv == "on"

	publicURL := strings.TrimRight(strings.TrimSpace(os.Getenv("PUBLIC_URL")), "/")

	var allowedHosts []string
	for _, h := range strings.Split(os.Getenv("ALLOWED_HOSTS"), ",") {
		if trimmed := strings.TrimSpace(h); trimmed != "" {
			allowedHosts = append(allowedHosts, trimmed)
		}
	}

	trusted, err := parseTrustedProxies(os.Getenv("TRUSTED_PROXY_IPS"))
	if err != nil {
		return nil, err
	}
	proxyRules, err := parseProxyAuthRules(os.Getenv("PROXY_AUTH_RULES"), trusted)
	if err != nil {
		return nil, err
	}

	return &Config{
		DataDir:           absData,
		ListenAddr:        listenAddr,
		RunWorker:         runWorker,
		WatchServerHPP:    watchServerHPP(),
		NtfyEnabled:       ntfyEnabled,
		NtfyServer:        ParseNtfyServerURL(os.Getenv("NTFY_SERVER")),
		SetupToken:        os.Getenv("SETUP_TOKEN"),
		MaxUploadMB:       maxUploadMB,
		PublicURL:         publicURL,
		AllowedHosts:      allowedHosts,
		TrustedProxyIPs:   trusted,
		ProxyAuthRules:    proxyRules,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
		RequestTimeout:    15 * time.Second,
		ShutdownTimeout:   10 * time.Second,
	}, nil
}

// ParseNtfyServerURL matches app/http_policy.py:ntfy_server_url().
func ParseNtfyServerURL(raw string) string {
	configured := strings.TrimRight(strings.TrimSpace(raw), "/")
	if configured == "" {
		return DefaultNtfyServerURL
	}
	parsed, err := url.Parse(configured)
	if err != nil {
		return DefaultNtfyServerURL
	}
	port := parsed.Port()
	if parsed.Scheme == "https" && parsed.Hostname() != "" && parsed.User == nil && (port == "" || port == "443") {
		return configured
	}
	return DefaultNtfyServerURL
}

// RouteOrigins returns deduplicated origins from SpaceRouteURLs, matching app/config.py:route_origins().
func RouteOrigins() []string {
	seen := make(map[string]struct{}, len(SpaceRouteURLs))
	out := make([]string, 0, len(SpaceRouteURLs))
	for _, raw := range SpaceRouteURLs {
		parsed, err := url.Parse(raw)
		if err != nil || parsed.Host == "" {
			continue
		}
		if parsed.Scheme != "http" && parsed.Scheme != "https" {
			continue
		}
		origin := parsed.Scheme + "://" + parsed.Host
		if _, ok := seen[origin]; !ok {
			seen[origin] = struct{}{}
			out = append(out, origin)
		}
	}
	return out
}

// ParseIP parses a single IP address without zone ID, unmapping IPv4-mapped IPv6.
func ParseIP(raw string) (netip.Addr, bool) {
	if strings.Contains(raw, "%") {
		return netip.Addr{}, false
	}
	addr, err := netip.ParseAddr(strings.TrimSpace(raw))
	if err != nil {
		return netip.Addr{}, false
	}
	return addr.Unmap(), true
}

// ParseAuthority parses host[:port] into an Authority tuple.
func ParseAuthority(value string, https bool) (Authority, error) {
	if !authorityRe.MatchString(value) {
		return Authority{}, errors.New("无效主机")
	}
	u, err := url.Parse("//" + value)
	if err != nil || u.Hostname() == "" {
		return Authority{}, errors.New("无效主机")
	}
	port := 80
	if https {
		port = 443
	}
	if p := u.Port(); p != "" {
		n, err := strconv.Atoi(p)
		if err != nil || n == 0 || n > 65535 {
			return Authority{}, errors.New("无效端口")
		}
		port = n
	}
	return Authority{
		HTTPS: https,
		Host:  strings.ToLower(u.Hostname()),
		Port:  port,
	}, nil
}

func parseTrustedProxies(raw string) (map[netip.Addr]struct{}, error) {
	result := make(map[netip.Addr]struct{})
	for _, item := range strings.Split(raw, ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			continue
		}
		addr, ok := ParseIP(item)
		if !ok || addr.IsUnspecified() || addr.IsMulticast() {
			return nil, errors.New("TRUSTED_PROXY_IPS 只能包含明确的代理 IP")
		}
		result[addr] = struct{}{}
	}
	return result, nil
}

func parseProxyAuthRules(raw string, dedicated map[netip.Addr]struct{}) (map[netip.Addr]map[Authority]string, error) {
	rules := make(map[netip.Addr]map[Authority]string)
	usedTokens := make(map[string]struct{})
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return rules, nil
	}
	for _, entry := range strings.Split(raw, ",") {
		parts := strings.Split(strings.TrimSpace(entry), "|")
		if len(parts) != 3 {
			return nil, errors.New("PROXY_AUTH_RULES 格式错误")
		}
		peer, ok := ParseIP(parts[0])
		if !ok {
			return nil, errors.New("PROXY_AUTH_RULES 格式错误")
		}
		auth, err := ParseAuthority(parts[1], true)
		if err != nil {
			return nil, errors.New("PROXY_AUTH_RULES 格式错误")
		}
		token := parts[2]
		if peer.IsUnspecified() || peer.IsMulticast() || !proxyTokRe.MatchString(token) {
			return nil, errors.New("代理规则冲突、地址无效或凭据不合规")
		}
		if _, isDedicated := dedicated[peer]; isDedicated {
			return nil, errors.New("代理规则冲突、地址无效或凭据不合规")
		}
		if _, dupTok := usedTokens[token]; dupTok {
			return nil, errors.New("代理规则冲突、地址无效或凭据不合规")
		}
		if rules[peer] == nil {
			rules[peer] = make(map[Authority]string)
		}
		if _, dupAuth := rules[peer][auth]; dupAuth {
			return nil, errors.New("代理规则冲突、地址无效或凭据不合规")
		}
		rules[peer][auth] = token
		usedTokens[token] = struct{}{}
	}
	return rules, nil
}
