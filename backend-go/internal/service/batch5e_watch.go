package service

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	WatchProxySettingKey   = "watch_proxy"
	WatchHPPSettingKey     = "watch_hpp"
	DramaSourcesSettingKey = "drama_sources"

	PurposeWatchImg    = "love-space:watch-img:v1"
	PurposeWatchStream = "love-space:watch-stream:v1"
	PurposeWatchPart   = "love-space:watch-part:v1"
	PurposeCapyCover   = "capy-cover-v1"
	PurposeHLSPart     = "love-space:hls-part:v1"

	WatchImageTTL      = 12 * 3600
	DefaultWatchUA     = "HGhub/1.0"
	watchImageMaxBytes = 8 * 1024 * 1024

	defaultDramaServiceID = "capy"
	dramaEpisodeMax       = 2000
)

var (
	watchLocalPluginIDRe = regexp.MustCompile(`^[A-Za-z0-9._-]{1,80}$`)
	watchHPPPluginIDRe   = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)
	dramaItemIDRe        = regexp.MustCompile(`^[A-Za-z0-9_@.:-]{1,160}$`)
	dramaSIDRe           = regexp.MustCompile(`^[a-z0-9]{1,16}$`)
	dramaProviderRe      = regexp.MustCompile(`^[A-Za-z0-9_-]{1,32}$`)
	httpURLPrefixRe      = regexp.MustCompile(`(?i)^https?://`)

	vpnPreferredPlugins = map[string]bool{
		"tangxin.vlog": true, "av321.source": true, "hanime16.source": true, "hlws.source": true, "cg91.source": true,
		"av591.source": true, "huangguo.source": true, "lovebox.source": true, "heiliao.source": true, "hl365.source": true,
		"dbku.source": true, "hhkan.source": true, "juzong.source": true, "chengguo.source": true, "netflixgc.source": true,
		"auete.source": true, "dhvideo.source": true, "jisu.source": true, "yingxi.source": true, "pianku.source": true,
		"duanju55.source": true, "mfdmgw.source": true,
		"capy:missav-official": true, "capy:missav": true, "capy:hanime1": true, "capy:jable": true, "capy:eporner": true,
		"capy:phb": true, "capy:69ck": true, "capy:lissav": true, "capy:lissav-domestic": true, "capy:rouav": true,
		"capy:badnews": true, "capy:51chigua": true, "capy:hlbdy": true, "capy:mitao": true, "capy:mrds": true,
		"capy:ptt": true, "capy:dsd": true, "capy:yeguo": true, "capy:hsex": true, "capy:huangdou": true, "capy:huangju": true,
		"capy:huangguo": true,
	}

	directPreferredPlugins = map[string]bool{
		"kxyy.source": true, "dpw.source": true, "bfzy.source": true, "zy155.source": true,
		"iqiyizy.source": true, "ikunzy.source": true, "lz.source": true, "zy360.source": true,
		"capy:hongguo": true,
	}

	watchHTTPMu        sync.RWMutex
	watchHTTPTransport http.RoundTripper
)

// SetWatchHTTPTransport overrides the outbound transport used by watch proxy & image fetches (for tests).
func SetWatchHTTPTransport(rt http.RoundTripper) func() {
	watchHTTPMu.Lock()
	prev := watchHTTPTransport
	watchHTTPTransport = rt
	watchHTTPMu.Unlock()
	return func() {
		watchHTTPMu.Lock()
		watchHTTPTransport = prev
		watchHTTPMu.Unlock()
	}
}

func getWatchHTTPTransport() http.RoundTripper {
	watchHTTPMu.RLock()
	rt := watchHTTPTransport
	watchHTTPMu.RUnlock()
	return rt
}

func watchHTTPClient(proxyURL string, timeout time.Duration, checkPublic bool) (*http.Client, error) {
	if rt := getWatchHTTPTransport(); rt != nil {
		c := &http.Client{
			Transport: rt,
			Timeout:   timeout,
		}
		if checkPublic {
			c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
				if len(via) >= 10 {
					return &DomainError{Status: 502, Detail: "媒体重定向次数过多"}
				}
				_, err := AssertWatchPublicURL(req.URL.String())
				return err
			}
		}
		return c, nil
	}

	tr := &http.Transport{
		Proxy: nil,
	}
	if strings.TrimSpace(proxyURL) != "" {
		pu, err := url.Parse(strings.TrimSpace(proxyURL))
		if err != nil {
			return nil, &DomainError{Status: 400, Detail: "代理地址格式不正确"}
		}
		scheme := strings.ToLower(pu.Scheme)
		if scheme == "socks5" || scheme == "socks5h" {
			return nil, &DomainError{Status: 400, Detail: "当前服务端缺少 socksio 依赖，请改用 HTTP 代理或更新镜像"}
		}
		tr.Proxy = http.ProxyURL(pu)
	}
	c := &http.Client{
		Transport: tr,
		Timeout:   timeout,
	}
	if checkPublic {
		c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return &DomainError{Status: 502, Detail: "媒体重定向次数过多"}
			}
			_, err := AssertWatchPublicURL(req.URL.String())
			return err
		}
	}
	return c, nil
}

func marshalCompactJSON(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

// SignWatchToken mirrors app/watch_shared.py:sign_token using raw secret.key file bytes.
func (s *Service) SignWatchToken(purpose string, payload map[string]any, ttl int, nowSec float64) (string, error) {
	rawKey, err := s.keys.RawSecretKey()
	if err != nil {
		return "", err
	}
	data := make(map[string]any, len(payload)+1)
	for k, v := range payload {
		data[k] = v
	}
	data["exp"] = int64(nowSec) + int64(ttl)
	raw, err := marshalCompactJSON(data)
	if err != nil {
		return "", err
	}
	b64 := base64.RawURLEncoding.EncodeToString(raw)
	mac := hmac.New(sha256.New, rawKey)
	mac.Write([]byte(purpose))
	mac.Write([]byte(":"))
	mac.Write([]byte(b64))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return b64 + "." + sig, nil
}

// VerifyWatchToken mirrors app/watch_shared.py:verify_token.
func (s *Service) VerifyWatchToken(purpose, token string, nowSec float64) (map[string]any, error) {
	if token == "" || !strings.Contains(token, ".") {
		return nil, &DomainError{Status: 400, Detail: "无效的媒体令牌"}
	}
	b64, sigB64, _ := strings.Cut(token, ".")
	rawKey, err := s.keys.RawSecretKey()
	if err != nil {
		return nil, err
	}
	mac := hmac.New(sha256.New, rawKey)
	mac.Write([]byte(purpose))
	mac.Write([]byte(":"))
	mac.Write([]byte(b64))
	expected := mac.Sum(nil)

	actual, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(sigB64, "="))
	if err != nil {
		return nil, &DomainError{Status: 400, Detail: "无效的媒体令牌"}
	}
	if !hmac.Equal(expected, actual) {
		return nil, &DomainError{Status: 403, Detail: "媒体令牌校验失败"}
	}
	decoded, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(b64, "="))
	if err != nil {
		return nil, &DomainError{Status: 400, Detail: "媒体令牌已损坏"}
	}
	var data map[string]any
	if err := json.Unmarshal(decoded, &data); err != nil || data == nil {
		return nil, &DomainError{Status: 400, Detail: "媒体令牌已损坏"}
	}
	if int64(toFloatAny(data["exp"])) < int64(nowSec) {
		return nil, &DomainError{Status: 410, Detail: "媒体令牌已过期，请刷新后重试"}
	}
	return data, nil
}

// ValidateWatchProxyURL mirrors app/watch_shared.py:validate_proxy_url.
func ValidateWatchProxyURL(raw string) (string, error) {
	u := strings.TrimSpace(raw)
	if u == "" {
		return "", nil
	}
	for _, r := range u {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' || r == '\v' || r == '\f' {
			return "", &DomainError{Status: 400, Detail: "代理地址不能包含空白字符"}
		}
	}
	parsed, err := url.Parse(u)
	if err != nil {
		return "", &DomainError{Status: 400, Detail: "代理端口格式不正确"}
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" && scheme != "socks5" && scheme != "socks5h" {
		return "", &DomainError{Status: 400, Detail: "代理地址仅支持 http://、https:// 或 socks5://"}
	}
	if parsed.Hostname() == "" {
		return "", &DomainError{Status: 400, Detail: "代理地址缺少主机名"}
	}
	if portStr := parsed.Port(); portStr != "" {
		p, err := strconv.Atoi(portStr)
		if err != nil || p < 1 || p > 65535 {
			return "", &DomainError{Status: 400, Detail: "代理端口必须在 1–65535 之间"}
		}
	}
	if scheme == "socks5" || scheme == "socks5h" {
		return "", &DomainError{Status: 400, Detail: "当前服务端缺少 socksio 依赖，请改用 HTTP 代理或更新镜像"}
	}
	return u, nil
}

// IsPrivateOrLANHost mirrors app/net_guard.py:is_blocked_hostname.
func IsPrivateOrLANHost(rawURL string) bool {
	parsed, err := url.Parse(rawURL)
	if err != nil {
		return true
	}
	h := strings.TrimRight(strings.ToLower(strings.TrimSpace(parsed.Hostname())), ".")
	if h == "" {
		return true
	}
	if h == "localhost" || h == "localhost.localdomain" || h == "metadata.google.internal" || h == "metadata" {
		return true
	}
	if strings.HasSuffix(h, ".local") || strings.HasSuffix(h, ".internal") || strings.HasSuffix(h, ".localhost") {
		return true
	}
	if ip, err := netip.ParseAddr(h); err == nil {
		return !isPublicIP(ip)
	}
	return false
}

// AssertWatchPublicURL mirrors app/watch_shared.py:assert_public_url (without DNS lookup).
func AssertWatchPublicURL(rawURL string) (string, error) {
	u := strings.TrimSpace(rawURL)
	parsed, err := url.Parse(u)
	if err != nil {
		return "", &DomainError{Status: 400, Detail: "目标地址格式不安全"}
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", &DomainError{Status: 400, Detail: "仅允许 http/https 地址"}
	}
	if parsed.Hostname() == "" || parsed.User != nil {
		return "", &DomainError{Status: 400, Detail: "目标地址格式不安全"}
	}
	if IsPrivateOrLANHost(u) {
		return "", &DomainError{Status: 403, Detail: "不允许访问内网或回环地址"}
	}
	return u, nil
}

// SameOrigin mirrors app/watch_shared.py:same_origin.
func SameOrigin(a, b string) bool {
	pa, errA := url.Parse(a)
	pb, errB := url.Parse(b)
	if errA != nil || errB != nil {
		return false
	}
	return strings.EqualFold(pa.Scheme, pb.Scheme) && strings.EqualFold(pa.Host, pb.Host)
}

// MergeMediaHeaders mirrors app/watch_shared.py:_merge_media_headers.
func MergeMediaHeaders(base, own map[string]string, targetURL, originURL string) map[string]string {
	merged := map[string]string{"User-Agent": DefaultWatchUA}
	for _, layer := range []map[string]string{base, own} {
		for k, v := range layer {
			kl := strings.ToLower(k)
			if kl == "range" {
				continue
			}
			if (kl == "cookie" || kl == "authorization") && originURL != "" && !SameOrigin(targetURL, originURL) {
				continue
			}
			merged[k] = v
		}
	}
	return merged
}

// SignWatchImageRef mirrors app/watch_shared.py:sign_image_ref.
func (s *Service) SignWatchImageRef(ref any, pluginID string, useProxy bool, defaultHeaders map[string]string, nowSec float64) string {
	switch v := ref.(type) {
	case string:
		u := strings.TrimSpace(v)
		if u == "" || strings.HasPrefix(u, "/api/watch/image") {
			return u
		}
		if !httpURLPrefixRe.MatchString(u) {
			return ""
		}
		payload := map[string]any{
			"u":   u,
			"h":   MergeMediaHeaders(defaultHeaders, nil, u, u),
			"p":   useProxy,
			"pid": pluginID,
		}
		tok, err := s.SignWatchToken(PurposeWatchImg, payload, WatchImageTTL, nowSec)
		if err != nil {
			return ""
		}
		return "/api/watch/image?t=" + tok
	case map[string]any:
		u := strings.TrimSpace(stringOrEmpty(v["url"]))
		if !httpURLPrefixRe.MatchString(u) {
			return ""
		}
		own := map[string]string{}
		if hm, ok := v["headers"].(map[string]any); ok {
			for k, val := range hm {
				if val != nil {
					own[k] = fmt.Sprint(val)
				}
			}
		} else if hs, ok := v["headers"].(map[string]string); ok {
			own = hs
		}
		payload := map[string]any{
			"u":   u,
			"h":   MergeMediaHeaders(defaultHeaders, own, u, u),
			"p":   useProxy,
			"pid": pluginID,
		}
		if tr, ok := v["transform"].(map[string]any); ok {
			payload["tr"] = tr
		}
		tok, err := s.SignWatchToken(PurposeWatchImg, payload, WatchImageTTL, nowSec)
		if err != nil {
			return ""
		}
		return "/api/watch/image?t=" + tok
	default:
		return ""
	}
}

// MaskProxyURL mirrors app/watch_server.py:_mask_proxy_url.
func MaskProxyURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || !strings.Contains(s, "@") {
		return s
	}
	p, err := url.Parse(s)
	if err != nil {
		return "***"
	}
	if p.User == nil {
		return s
	}
	host := p.Hostname()
	if strings.Contains(host, ":") && !strings.HasPrefix(host, "[") {
		host = "[" + host + "]"
	}
	if port := p.Port(); port != "" {
		p.Host = host + ":" + port
	} else {
		p.Host = host
	}
	p.User = nil
	out := p.String()
	// Insert "***@" directly after scheme://
	if idx := strings.Index(out, "://"); idx >= 0 {
		return out[:idx+3] + "***@" + out[idx+3:]
	}
	return "***"
}

// PublicWatchProxyConfig mirrors app/watch_server.py:_public_proxy_cfg.
func PublicWatchProxyConfig(cfg map[string]any) map[string]any {
	out := make(map[string]any, len(cfg))
	for k, v := range cfg {
		out[k] = v
	}
	for _, k := range []string{"proxy_url", "env_proxy", "effective_proxy_url"} {
		if sv, ok := out[k].(string); ok {
			out[k] = MaskProxyURL(sv)
		}
	}
	return out
}

func (s *Service) loadSettingMap(ctx context.Context, key string) map[string]any {
	raw, ok, err := s.store.GetSettingRaw(ctx, key)
	if err != nil || !ok || len(raw) == 0 {
		return nil
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) == nil && m != nil {
		return m
	}
	return nil
}

// LoadWatchProxyConfig mirrors app/watch_shared.py:load_proxy_config.
func (s *Service) LoadWatchProxyConfig(ctx context.Context) map[string]any {
	raw := s.loadSettingMap(ctx, WatchProxySettingKey)
	envProxy := strings.TrimSpace(os.Getenv("WATCH_PROXY"))
	cfg := map[string]any{
		"proxy_url":           "",
		"env_proxy":           envProxy,
		"effective_proxy_url": envProxy,
		"default_mode":        "direct",
		"manifest_use_proxy":  true,
		"plugin_proxy":        map[string]string{},
	}
	if raw != nil {
		savedURL := strings.TrimSpace(stringOrEmpty(raw["proxy_url"]))
		cfg["proxy_url"] = savedURL
		if savedURL != "" {
			cfg["effective_proxy_url"] = savedURL
		}
		dm := strings.ToLower(stringOrEmpty(raw["default_mode"]))
		if dm != "direct" && dm != "proxy" {
			dm = "direct"
		}
		cfg["default_mode"] = dm
		if mv, has := raw["manifest_use_proxy"]; has {
			cfg["manifest_use_proxy"] = toBoolAny(mv)
		}
		if pp, ok := raw["plugin_proxy"].(map[string]any); ok {
			outPP := make(map[string]string, len(pp))
			for k, v := range pp {
				vs := fmt.Sprint(v)
				if vs == "inherit" || vs == "proxy" || vs == "direct" {
					outPP[k] = vs
				}
			}
			cfg["plugin_proxy"] = outPP
		}
	}
	return cfg
}

// SaveWatchProxyConfig mirrors app/watch_shared.py:save_proxy_config.
func (s *Service) SaveWatchProxyConfig(ctx context.Context, patch map[string]any) (map[string]any, error) {
	var result map[string]any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		cur := map[string]any{
			"proxy_url":          "",
			"default_mode":       "direct",
			"manifest_use_proxy": true,
			"plugin_proxy":       map[string]any{},
		}
		var rawStr string
		if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", WatchProxySettingKey).Scan(&rawStr); err == nil {
			var decoded map[string]any
			if json.Unmarshal([]byte(rawStr), &decoded) == nil && decoded != nil {
				cur = decoded
			}
		}
		if v, has := patch["proxy_url"]; has {
			clean, err := ValidateWatchProxyURL(stringOrEmpty(v))
			if err != nil {
				return err
			}
			cur["proxy_url"] = clean
		}
		if v, has := patch["default_mode"]; has {
			dm := strings.ToLower(stringOrEmpty(v))
			if dm == "" {
				dm = "direct"
			}
			if dm != "direct" && dm != "proxy" {
				return &DomainError{Status: 400, Detail: "default_mode 必须是 direct 或 proxy"}
			}
			cur["default_mode"] = dm
		}
		if v, has := patch["manifest_use_proxy"]; has {
			cur["manifest_use_proxy"] = toBoolAny(v)
		}
		if v, has := patch["plugin_proxy"]; has {
			if ppIn, ok := v.(map[string]any); ok {
				pp := map[string]any{}
				if existing, ok2 := cur["plugin_proxy"].(map[string]any); ok2 {
					for ek, ev := range existing {
						pp[ek] = ev
					}
				}
				for k, modeAny := range ppIn {
					mode := strings.TrimSpace(stringOrEmpty(modeAny))
					if mode == "" {
						mode = "inherit"
					}
					if mode != "inherit" && mode != "proxy" && mode != "direct" {
						return &DomainError{Status: 400, Detail: "插件代理模式必须是 inherit / proxy / direct"}
					}
					if mode == "inherit" {
						delete(pp, k)
					} else {
						pp[k] = mode
					}
				}
				cur["plugin_proxy"] = pp
			}
		}
		enc, err := json.Marshal(cur)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx,
			"INSERT INTO settings(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
			WatchProxySettingKey, string(enc),
		); err != nil {
			return err
		}
		// Build return payload matching load_proxy_config inside tx.
		envProxy := strings.TrimSpace(os.Getenv("WATCH_PROXY"))
		savedURL := strings.TrimSpace(stringOrEmpty(cur["proxy_url"]))
		eff := envProxy
		if savedURL != "" {
			eff = savedURL
		}
		dm := strings.ToLower(stringOrEmpty(cur["default_mode"]))
		if dm != "direct" && dm != "proxy" {
			dm = "direct"
		}
		mv := true
		if rawMV, has := cur["manifest_use_proxy"]; has {
			mv = toBoolAny(rawMV)
		}
		outPP := map[string]string{}
		if ppMap, ok := cur["plugin_proxy"].(map[string]any); ok {
			for k, val := range ppMap {
				vs := fmt.Sprint(val)
				if vs == "inherit" || vs == "proxy" || vs == "direct" {
					outPP[k] = vs
				}
			}
		}
		result = map[string]any{
			"proxy_url":           savedURL,
			"env_proxy":           envProxy,
			"effective_proxy_url": eff,
			"default_mode":        dm,
			"manifest_use_proxy":  mv,
			"plugin_proxy":        outPP,
		}
		return nil
	})
	return result, err
}

// EffectiveWatchProxyDecision mirrors app/watch_shared.py:effective_proxy_decision.
func EffectiveWatchProxyDecision(cfg map[string]any, key, providerID string) (string, bool, string) {
	proxyURL := strings.TrimSpace(stringOrEmpty(cfg["effective_proxy_url"]))
	mode := "inherit"
	if pp, ok := cfg["plugin_proxy"].(map[string]string); ok {
		if m, exists := pp[key]; exists {
			mode = m
		}
	} else if ppAny, ok := cfg["plugin_proxy"].(map[string]any); ok {
		if m, exists := ppAny[key]; exists {
			mode = fmt.Sprint(m)
		}
	}
	if mode == "direct" {
		return "", false, "direct"
	}
	if mode == "proxy" {
		return proxyURL, proxyURL != "", "proxy"
	}
	candidates := []string{key}
	if providerID != "" {
		candidates = append(candidates, "capy:"+providerID)
	}
	for _, k := range candidates {
		if directPreferredPlugins[k] {
			return "", false, "inherit"
		}
	}
	for _, k := range candidates {
		if vpnPreferredPlugins[k] {
			return proxyURL, proxyURL != "", "inherit"
		}
	}
	use := stringOrEmpty(cfg["default_mode"]) == "proxy" && proxyURL != ""
	if use {
		return proxyURL, true, "inherit"
	}
	return "", false, "inherit"
}

// IsVPNRecommended mirrors app/watch_shared.py:is_vpn_recommended.
func IsVPNRecommended(key, providerID string) bool {
	if vpnPreferredPlugins[key] {
		return true
	}
	if providerID != "" && vpnPreferredPlugins["capy:"+providerID] {
		return true
	}
	return false
}

// TestWatchProxy mirrors app/hpp_host.py:test_proxy.
func (s *Service) TestWatchProxy(ctx context.Context, proxyURL, targetURL string) (map[string]any, error) {
	clean, err := ValidateWatchProxyURL(proxyURL)
	if err != nil {
		return nil, err
	}
	if clean == "" {
		return nil, &DomainError{Status: 400, Detail: "请先填写代理地址"}
	}
	if targetURL == "" {
		targetURL = "https://www.google.com/generate_204"
	}
	if _, err := AssertWatchPublicURL(targetURL); err != nil {
		return nil, err
	}
	started := time.Now()
	client, err := watchHTTPClient(clean, 10*time.Second, true)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return map[string]any{"ok": false, "status": 0, "ms": int(time.Since(started).Milliseconds()), "error": truncStr(err.Error(), 180)}, nil
	}
	req.Header.Set("User-Agent", DefaultWatchUA)
	resp, err := client.Do(req)
	ms := int(time.Since(started).Milliseconds())
	if err != nil {
		return map[string]any{"ok": false, "status": 0, "ms": ms, "error": truncStr(err.Error(), 180)}, nil
	}
	defer resp.Body.Close()
	ok := resp.StatusCode < 400
	errStr := ""
	if !ok {
		errStr = fmt.Sprintf("HTTP %d", resp.StatusCode)
	}
	return map[string]any{"ok": ok, "status": resp.StatusCode, "ms": ms, "error": errStr}, nil
}

func applyWatchAESTransform(raw []byte, tr any) ([]byte, error) {
	trMap, ok := tr.(map[string]any)
	if !ok || trMap == nil {
		return raw, nil
	}
	if strings.ToLower(stringOrEmpty(trMap["type"])) != "aes-cbc" {
		return raw, nil
	}
	key, err1 := base64.StdEncoding.DecodeString(stringOrEmpty(trMap["key"]))
	iv, err2 := base64.StdEncoding.DecodeString(stringOrEmpty(trMap["iv"]))
	if err1 != nil || err2 != nil || (len(key) != 16 && len(key) != 24 && len(key) != 32) || len(iv) != 16 {
		return nil, &DomainError{Status: 502, Detail: "媒体解密参数无效"}
	}
	if len(raw) == 0 || len(raw)%aes.BlockSize != 0 {
		return nil, &DomainError{Status: 502, Detail: "媒体解密参数无效"}
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, &DomainError{Status: 502, Detail: "媒体解密参数无效"}
	}
	plain := make([]byte, len(raw))
	cipher.NewCBCDecrypter(block, iv).CryptBlocks(plain, raw)
	padding := strings.ToLower(stringOrEmpty(trMap["padding"]))
	if padding == "" || padding == "pkcs7" {
		padLen := int(plain[len(plain)-1])
		if padLen == 0 || padLen > aes.BlockSize || padLen > len(plain) {
			return nil, &DomainError{Status: 502, Detail: "媒体解密参数无效"}
		}
		for i := len(plain) - padLen; i < len(plain); i++ {
			if plain[i] != byte(padLen) {
				return nil, &DomainError{Status: 502, Detail: "媒体解密参数无效"}
			}
		}
		plain = plain[:len(plain)-padLen]
	}
	return plain, nil
}

func sniffWatchImageMime(data []byte, fallback string) string {
	if bytes.HasPrefix(data, []byte{0xff, 0xd8, 0xff}) {
		return "image/jpeg"
	}
	if bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}) {
		return "image/png"
	}
	if len(data) >= 12 && bytes.Equal(data[:4], []byte("RIFF")) && bytes.Equal(data[8:12], []byte("WEBP")) {
		return "image/webp"
	}
	if bytes.HasPrefix(data, []byte("GIF87a")) || bytes.HasPrefix(data, []byte("GIF89a")) {
		return "image/gif"
	}
	if fallback != "" {
		return fallback
	}
	return "image/jpeg"
}

// FetchWatchImage mirrors app/hpp_host.py:fetch_image.
func (s *Service) FetchWatchImage(ctx context.Context, token string, nowSec float64) ([]byte, string, error) {
	info, err := s.VerifyWatchToken(PurposeWatchImg, token, nowSec)
	if err != nil {
		return nil, "", err
	}
	targetURL, err := AssertWatchPublicURL(stringOrEmpty(info["u"]))
	if err != nil {
		return nil, "", err
	}
	proxyURL := ""
	if toBoolAny(info["p"]) {
		proxyURL = strings.TrimSpace(stringOrEmpty(s.LoadWatchProxyConfig(ctx)["effective_proxy_url"]))
	}
	headers := map[string]string{"User-Agent": DefaultWatchUA}
	if hm, ok := info["h"].(map[string]any); ok {
		headers = make(map[string]string, len(hm))
		for k, v := range hm {
			if v != nil {
				headers[k] = fmt.Sprint(v)
			}
		}
	}
	client, err := watchHTTPClient(proxyURL, 15*time.Second, true)
	if err != nil {
		return nil, "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return nil, "", &DomainError{Status: 502, Detail: "媒体地址不可用，请检查来源和网络配置"}
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := client.Do(req)
	if err != nil {
		upstreamFailure(ctx, "watch_image", "connect", 0, err, 1)
		if de, ok := err.(*DomainError); ok {
			return nil, "", de
		}
		return nil, "", &DomainError{Status: 502, Detail: "媒体地址不可用，请检查来源和网络配置"}
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		upstreamFailure(ctx, "watch_image", "status", resp.StatusCode, nil, 1)
		return nil, "", &DomainError{Status: 502, Detail: fmt.Sprintf("图片加载失败：HTTP %d", resp.StatusCode)}
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, watchImageMaxBytes+1))
	if err != nil {
		upstreamFailure(ctx, "watch_image", "body", resp.StatusCode, err, 1)
		return nil, "", &DomainError{Status: 502, Detail: "媒体地址不可用，请检查来源和网络配置"}
	}
	if len(raw) > watchImageMaxBytes {
		upstreamFailure(ctx, "watch_image", "size", resp.StatusCode, nil, 1)
		return nil, "", &DomainError{Status: 502, Detail: "图片超出大小限制"}
	}
	data, err := applyWatchAESTransform(raw, info["tr"])
	if err != nil {
		upstreamFailure(ctx, "watch_image", "transform", resp.StatusCode, err, 1)
		return nil, "", err
	}
	mime := sniffWatchImageMime(data, resp.Header.Get("Content-Type"))
	return data, mime, nil
}

// ── Drama config helpers (minimal subset needed by /api/watch; expanded in 5E-2) ──

type dramaService struct {
	ID    string
	Name  string
	Base  string
	Token string
}

type dramaConfig struct {
	Services          []dramaService
	Enabled           []string
	EnabledCustomized bool
}

func loadDramaConfigMap(raw map[string]any) dramaConfig {
	if raw == nil {
		raw = map[string]any{}
	}
	defaultBase := strings.TrimRight(os.Getenv("CAPY_BASE"), "/")
	if defaultBase == "" {
		defaultBase = "http://192.168.31.95:8788"
	}
	defaultToken := strings.TrimSpace(os.Getenv("CAPY_TOKEN"))

	var services []dramaService
	if list, ok := raw["services"].([]any); ok {
		for _, item := range list {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			sid := strings.TrimSpace(stringOrEmpty(m["id"]))
			base := strings.TrimRight(strings.TrimSpace(stringOrEmpty(m["base"])), "/")
			if !dramaSIDRe.MatchString(sid) || base == "" {
				continue
			}
			tok := strings.TrimSpace(stringOrEmpty(m["token"]))
			if sid == defaultDramaServiceID && tok == "" {
				tok = defaultToken
			}
			name := strings.TrimSpace(stringOrEmpty(m["name"]))
			if name == "" {
				name = sid
			}
			services = append(services, dramaService{
				ID:    sid,
				Name:  truncStr(name, 24),
				Base:  base,
				Token: tok,
			})
		}
	}
	if len(services) == 0 {
		services = []dramaService{{
			ID:    defaultDramaServiceID,
			Name:  "Capy",
			Base:  defaultBase,
			Token: defaultToken,
		}}
	}
	known := make(map[string]bool, len(services))
	for _, sv := range services {
		known[sv.ID] = true
	}
	rawEnabled, hasEnabled := raw["enabled"]
	customized := hasEnabled && rawEnabled != nil
	var enabled []string
	if customized {
		if list, ok := rawEnabled.([]any); ok {
			for _, x := range list {
				xs, ok := x.(string)
				if !ok || strings.Count(xs, ":") != 1 {
					continue
				}
				sid, _, _ := strings.Cut(xs, ":")
				if known[sid] {
					enabled = append(enabled, xs)
				}
			}
		}
	}
	return dramaConfig{
		Services:          services,
		Enabled:           enabled,
		EnabledCustomized: customized,
	}
}

func (cfg dramaConfig) firstEnabled() (string, string) {
	if len(cfg.Enabled) == 0 {
		return defaultDramaServiceID, ""
	}
	sid, pid, _ := strings.Cut(cfg.Enabled[0], ":")
	return sid, pid
}

func (cfg dramaConfig) resolve(sid, provider string) (dramaService, error) {
	for _, sv := range cfg.Services {
		if sv.ID == sid {
			if provider != "" {
				if !dramaProviderRe.MatchString(provider) {
					return dramaService{}, &DomainError{Status: 400, Detail: "组件编号不对"}
				}
				if cfg.EnabledCustomized {
					found := false
					target := sid + ":" + provider
					for _, k := range cfg.Enabled {
						if k == target {
							found = true
							break
						}
					}
					if !found {
						return dramaService{}, &DomainError{Status: 403, Detail: "这个组件还没启用"}
					}
				}
			}
			return sv, nil
		}
	}
	return dramaService{}, &DomainError{Status: 404, Detail: "没有这个片源服务"}
}

// GetWatch mirrors app/main.py:get_watch.
func (s *Service) GetWatch(ctx context.Context, nowSec float64) map[string]any {
	raw := s.loadSettingMap(ctx, "watch")
	st := map[string]any{}
	for k, v := range raw {
		st[k] = v
	}
	if stringOrEmpty(st["drama_id"]) != "" && stringOrEmpty(st["drama_src"]) == "" {
		cfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
		sid, pid := cfg.firstEnabled()
		st["drama_src"] = sid
		st["drama_provider"] = pid
	}
	if toBoolAny(st["playing"]) {
		elapsed := math.Max(0, nowSec-toFloatAny(st["updated"]))
		dur := toFloatAny(st["duration"])
		rate := toFloatAny(st["rate"])
		if rate == 0 {
			rate = 1
		}
		limit := 1e9
		if dur > 0 {
			limit = dur
		}
		st["position"] = math.Min(toFloatAny(st["position"])+elapsed*rate, limit)
	}
	return st
}

// PutWatch mirrors app/main.py:put_watch.
func (s *Service) PutWatch(ctx context.Context, user store.UserRow, body map[string]any, nowSec float64) (map[string]any, error) {
	data := make(map[string]any, len(body))
	for k, v := range body {
		if v != nil {
			data[k] = v
		}
	}
	if mediaID := stringOrEmpty(data["media"]); mediaID != "" {
		row, err := s.store.GetMediaByID(ctx, mediaID)
		if err != nil {
			return nil, err
		}
		if row == nil {
			return nil, &DomainError{Status: 404, Detail: "这个视频不能一起看"}
		}
		vis, err := s.isMediaVisible(ctx, row, user.ID)
		if err != nil {
			return nil, err
		}
		if !vis {
			return nil, &DomainError{Status: 404, Detail: "这个视频不能一起看"}
		}
	}
	localPlugin := toBoolAny(data["local_plugin"])
	delete(data, "local_plugin")
	if localPlugin {
		pid := stringOrEmpty(data["plugin_id"])
		if stringOrEmpty(data["source_type"]) != "hpp" || stringOrEmpty(data["item_id"]) == "" ||
			strings.Contains(pid, "..") || !watchLocalPluginIDRe.MatchString(pid) {
			return nil, &DomainError{Status: 400, Detail: "本地插件选片信息不完整"}
		}
	} else if pid := stringOrEmpty(data["plugin_id"]); pid != "" {
		if !watchHPPPluginIDRe.MatchString(pid) {
			return nil, &DomainError{Status: 400, Detail: "插件编号不对"}
		}
		hppCfg := s.loadSettingMap(ctx, WatchHPPSettingKey)
		plugins, _ := hppCfg["plugins"].(map[string]any)
		if _, ok := plugins[pid]; !ok {
			return nil, &DomainError{Status: 404, Detail: "找不到这个片源插件"}
		}
	}
	if dramaID := stringOrEmpty(data["drama_id"]); dramaID != "" {
		sid := stringOrEmpty(data["drama_src"])
		pid := stringOrEmpty(data["drama_provider"])
		cfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
		if sid == "" || pid == "" {
			sid, pid = cfg.firstEnabled()
		}
		if _, err := cfg.resolve(sid, pid); err != nil {
			return nil, err
		}
		data["drama_src"] = sid
		data["drama_provider"] = pid
		if strings.Contains(dramaID, "..") || !dramaItemIDRe.MatchString(dramaID) {
			return nil, &DomainError{Status: 400, Detail: "这个内容的编号不对"}
		}
		ep := int(toFloatAny(data["drama_ep"]))
		if ep == 0 {
			ep = 1
		}
		if ep < 1 || ep > dramaEpisodeMax {
			return nil, &DomainError{Status: 400, Detail: "集数超出范围"}
		}
	}

	var result map[string]any
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		old := map[string]any{}
		var rawOld string
		if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key='watch'").Scan(&rawOld); err == nil {
			var decoded map[string]any
			if json.Unmarshal([]byte(rawOld), &decoded) == nil && decoded != nil {
				old = decoded
			}
		}
		st := make(map[string]any, len(old)+len(data)+4)
		for k, v := range old {
			st[k] = v
		}
		for k, v := range data {
			st[k] = v
		}
		srcType := stringOrEmpty(data["source_type"])
		if srcType == "hpp" || (stringOrEmpty(data["plugin_id"]) != "" && stringOrEmpty(data["item_id"]) != "") {
			st["source_type"] = "hpp"
			st["media"] = ""
			for _, k := range []string{"drama_src", "drama_provider", "drama_id"} {
				st[k] = ""
			}
			st["drama_ep"] = 0
		} else if srcType == "capy" || stringOrEmpty(data["drama_id"]) != "" {
			st["source_type"] = "capy"
			st["media"] = ""
			for _, k := range []string{"plugin_id", "item_id", "playlist_id", "episode_id", "episode_label"} {
				st[k] = ""
			}
			st["episode_index"] = 0
		} else if srcType == "media" || stringOrEmpty(data["media"]) != "" {
			st["source_type"] = "media"
			for _, k := range []string{"plugin_id", "item_id", "playlist_id", "episode_id", "episode_label", "drama_src", "drama_provider", "drama_id"} {
				st[k] = ""
			}
			st["episode_index"] = 0
			st["drama_ep"] = 0
		}
		st["by"] = user.ID
		st["updated"] = nowSec
		enc, err := json.Marshal(st)
		if err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx,
			"INSERT INTO settings(key,value) VALUES ('watch',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
			string(enc),
		); err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx,
			"INSERT INTO app_state(key,value) VALUES ('watch_revision',1) ON CONFLICT(key) DO UPDATE SET value=value+1",
		); err != nil {
			return err
		}

		wasPlaying := toBoolAny(old["playing"])
		nowPlaying := toBoolAny(st["playing"])
		srcKey := stringOrEmpty(st["media"])
		if srcKey == "" && stringOrEmpty(st["plugin_id"]) != "" && stringOrEmpty(st["item_id"]) != "" {
			srcKey = stringOrEmpty(st["plugin_id"]) + ":" + stringOrEmpty(st["item_id"])
		}
		if srcKey == "" && stringOrEmpty(st["drama_id"]) != "" {
			srcKey = stringOrEmpty(st["drama_provider"]) + ":" + stringOrEmpty(st["drama_id"])
		}
		if !wasPlaying && nowPlaying && srcKey != "" {
			bucket := int64(nowSec / (6 * 3600))
			titleTxt := strings.TrimSpace(stringOrEmpty(st["title"]))
			if titleTxt == "" {
				titleTxt = "一段视频"
			}
			if err := store.InsertNoticeTx(
				ctx, conn, "activity",
				fmt.Sprintf("%s 开始一起看《%s》", user.Name, titleTxt),
				"", user.ID,
				fmt.Sprintf("watch:%s:%d", srcKey, bucket),
				"", nowSec,
			); err != nil {
				return err
			}
		}
		result = st
		return nil
	})
	return result, err
}

func toBoolAny(v any) bool {
	switch x := v.(type) {
	case bool:
		return x
	case float64:
		return x != 0
	case int:
		return x != 0
	case int64:
		return x != 0
	case string:
		return x != "" && x != "0" && !strings.EqualFold(x, "false")
	default:
		return false
	}
}

func toFloatAny(v any) float64 {
	switch x := v.(type) {
	case float64:
		return x
	case int:
		return float64(x)
	case int64:
		return float64(x)
	case json.Number:
		f, _ := x.Float64()
		return f
	case string:
		f, _ := strconv.ParseFloat(strings.TrimSpace(x), 64)
		return f
	default:
		return 0
	}
}

func truncStr(s string, max int) string {
	r := []rune(s)
	if len(r) > max {
		return string(r[:max])
	}
	return s
}

func respFinalURL(resp *http.Response, fallback string) string {
	if resp != nil && resp.Request != nil && resp.Request.URL != nil {
		return resp.Request.URL.String()
	}
	return fallback
}
