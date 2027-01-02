package service

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	dramaSettingOverlay = "drama_overlay"
	dramaDetailTTL      = 300.0
	dramaProvidersTTL   = 300.0
	dramaListTTL        = 60.0
	dramaDiagTTL        = 120.0
	dramaComponentsTTL  = 300.0
	dramaPlayTTL        = 60.0
	dramaPartTTL        = 6 * 3600
	dramaProbeTimeout   = 3 * time.Second
	dramaDiagTimeout    = 3 * time.Second
	dramaMaxPlaylist    = 2 * 1024 * 1024
	dramaPartPath       = "/api/drama-part?t="
	dramaHLSUA          = "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"
)

var (
	dramaSlugCleanRe = regexp.MustCompile(`[^a-z0-9]`)
	dramaURIAttrRe   = regexp.MustCompile(`(?i)(URI=")([^"]+)(")`)

	dramaBuiltinReason = map[string]string{
		"bilibili": "抓取与 DASH 播放都在手机端组件里完成，服务端没有对应接口",
		"huangguo": "正文抓取在手机端组件里完成，服务端只提供线路与封面",
		"missav":   "内建通道只给编号、不给标题封面，且每片要单独再请求一次",
	}
	dramaBuiltinAlt = map[string]string{
		"missav": "missav-official",
	}
)

type dramaHealthEntry struct {
	OK    bool   `json:"ok"`
	Error string `json:"error"`
	At    int64  `json:"at"`
	MS    int    `json:"ms"`
}

type dramaCacheEntry[T any] struct {
	Exp float64
	Val T
}

type dramaStreamProbeVal struct {
	URL   string
	IsHLS bool
}

var (
	dramaCacheMu   sync.Mutex
	dramaProvCache = map[string]dramaCacheEntry[[]map[string]any]{}
	dramaDiagCache = map[string]dramaCacheEntry[map[string]map[string]any]{}
	dramaCompCache = map[string]dramaCacheEntry[[]map[string]any]{}
	dramaListCache = map[string]dramaCacheEntry[map[string]any]{}
	dramaCoreCache = map[string]dramaCacheEntry[*widgetDetailData]{}
	dramaPlayCache = map[string]dramaCacheEntry[dramaStreamProbeVal]{}
	dramaHealthMap = map[string]dramaHealthEntry{}
)

// ResetDramaCaches clears in-memory drama caches (used in tests).
func ResetDramaCaches() {
	dramaCacheMu.Lock()
	defer dramaCacheMu.Unlock()
	dramaProvCache = map[string]dramaCacheEntry[[]map[string]any]{}
	dramaDiagCache = map[string]dramaCacheEntry[map[string]map[string]any]{}
	dramaCompCache = map[string]dramaCacheEntry[[]map[string]any]{}
	dramaListCache = map[string]dramaCacheEntry[map[string]any]{}
	dramaCoreCache = map[string]dramaCacheEntry[*widgetDetailData]{}
	dramaPlayCache = map[string]dramaCacheEntry[dramaStreamProbeVal]{}
	dramaHealthMap = map[string]dramaHealthEntry{}
}

func dramaNowFloat() float64 {
	return float64(time.Now().UnixNano()) / 1e9
}

func dramaCredHash(token string) string {
	sum := sha256.Sum256([]byte(token))
	return fmt.Sprintf("%x", sum[:8])
}

func dramaNoteHealth(base, provider string, ok bool, message string, started time.Time) {
	if provider == "" {
		return
	}
	errMsg := ""
	if !ok {
		errMsg = truncStr(message, 120)
	}
	ms := 0
	if !started.IsZero() {
		ms = int(time.Since(started).Milliseconds())
	}
	dramaCacheMu.Lock()
	dramaHealthMap[base+"\x00"+provider] = dramaHealthEntry{
		OK:    ok,
		Error: errMsg,
		At:    time.Now().Unix(),
		MS:    ms,
	}
	dramaCacheMu.Unlock()
}

func dramaHealthOf(base, provider string) map[string]any {
	dramaCacheMu.Lock()
	h, ok := dramaHealthMap[base+"\x00"+provider]
	dramaCacheMu.Unlock()
	if !ok {
		return map[string]any{}
	}
	return map[string]any{"ok": h.OK, "error": h.Error, "at": h.At, "ms": h.MS}
}

func dramaWithToken(rawURL, token string) string {
	if token == "" {
		return rawURL
	}
	sep := "?"
	if strings.Contains(rawURL, "?") {
		sep = "&"
	}
	return rawURL + sep + "token=" + url.QueryEscape(token)
}

func dramaValidateRedirect(targetURL string) error {
	parts, err := url.Parse(targetURL)
	if err != nil {
		return &DomainError{Status: 403, Detail: "上游重定向到不安全地址"}
	}
	scheme := strings.ToLower(parts.Scheme)
	host := strings.ToLower(parts.Hostname())
	if (scheme != "http" && scheme != "https") ||
		host == "localhost" || host == "::1" || host == "0.0.0.0" || host == "metadata.google.internal" ||
		isLoopbackOrMetadataIP(host) {
		return &DomainError{Status: 403, Detail: "上游重定向到不安全地址"}
	}
	return nil
}

func dramaHTTPClient(proxyURL string, timeout time.Duration, followRedirects bool) (*http.Client, error) {
	c, err := watchHTTPClient(proxyURL, timeout, false)
	if err != nil {
		return nil, err
	}
	if !followRedirects {
		c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		}
	} else {
		c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return &DomainError{Status: 502, Detail: "上游重定向次数过多"}
			}
			return dramaValidateRedirect(req.URL.String())
		}
	}
	return c, nil
}

func dramaGetJSON(ctx context.Context, base, path, provider, token string) (map[string]any, error) {
	started := time.Now()
	target := dramaWithToken(base+path, token)
	lastErr := "连不上"
	lastStatus := 502
	for attempt := 0; attempt < 2; attempt++ {
		client, err := dramaHTTPClient("", 15*time.Second, false)
		if err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			return nil, &DomainError{Status: 502, Detail: "片源服务暂时连不上"}
		}
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		resp, err := client.Do(req)
		if err != nil {
			lastErr = "连不上"
			lastStatus = 502
		} else {
			raw, readErr := io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024))
			_ = resp.Body.Close()
			if readErr == nil && resp.StatusCode >= 200 && resp.StatusCode < 300 {
				var payload map[string]any
				if json.Unmarshal(raw, &payload) != nil || payload == nil {
					dramaNoteHealth(base, provider, false, "返回了非 JSON", started)
					return nil, &DomainError{Status: 502, Detail: "片源服务返回了非 JSON 内容"}
				}
				dramaNoteHealth(base, provider, true, "", started)
				return payload, nil
			}
			if resp.StatusCode < 500 {
				dramaNoteHealth(base, provider, false, fmt.Sprintf("HTTP %d", resp.StatusCode), started)
				return nil, &DomainError{Status: 404, Detail: "片源服务返回异常"}
			}
			lastErr = fmt.Sprintf("HTTP %d", resp.StatusCode)
			lastStatus = 502
		}
		if attempt == 0 {
			select {
			case <-time.After(250 * time.Millisecond):
			case <-ctx.Done():
				return nil, &DomainError{Status: 504, Detail: "片源服务超时"}
			}
		}
	}
	dramaNoteHealth(base, provider, false, lastErr, started)
	if strings.HasPrefix(lastErr, "HTTP ") {
		return nil, &DomainError{Status: lastStatus, Detail: "片源服务返回异常"}
	}
	return nil, &DomainError{Status: 502, Detail: "片源服务暂时连不上"}
}

func dramaOpenMedia(ctx context.Context, rawURL, proxyURL, base, token string, headers map[string]string, timeout time.Duration) (*http.Response, error) {
	if timeout <= 0 {
		timeout = 12 * time.Second
	}
	serviceChain := base != ""
	curURL := rawURL
	for hop := 0; hop < 6; hop++ {
		parsed, err := url.Parse(curURL)
		if err != nil {
			return nil, &DomainError{Status: 502, Detail: "片源地址无效"}
		}
		scheme := strings.ToLower(parsed.Scheme)
		own := serviceChain && SameOrigin(curURL, base)
		serviceChain = own
		local := IsPrivateOrLANHost(curURL)
		if (scheme != "http" && scheme != "https") || parsed.Hostname() == "" || parsed.User != nil || (local && !own) {
			return nil, &DomainError{Status: 502, Detail: "片源地址无效"}
		}
		reqHdrs := map[string]string{
			"User-Agent":      dramaHLSUA,
			"Accept-Encoding": "identity",
		}
		for k, v := range headers {
			reqHdrs[k] = v
		}
		if !own {
			for k := range reqHdrs {
				kl := strings.ToLower(k)
				if kl == "authorization" || kl == "proxy-authorization" || kl == "host" {
					delete(reqHdrs, k)
				}
			}
		}
		target := curURL
		if own && token != "" {
			reqHdrs["Authorization"] = "Bearer " + token
			if !parsed.Query().Has("token") {
				target = dramaWithToken(curURL, token)
			}
		}
		useProxy := proxyURL
		if local || own {
			useProxy = ""
		}
		client, err := dramaHTTPClient(useProxy, timeout, false)
		if err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			return nil, &DomainError{Status: 502, Detail: "片源地址无效"}
		}
		for k, v := range reqHdrs {
			req.Header.Set(k, v)
		}
		resp, err := client.Do(req)
		if err != nil {
			return nil, err
		}
		if resp.StatusCode == 301 || resp.StatusCode == 302 || resp.StatusCode == 303 || resp.StatusCode == 307 || resp.StatusCode == 308 {
			loc := resp.Header.Get("Location")
			_ = resp.Body.Close()
			if loc == "" {
				return nil, &DomainError{Status: 502, Detail: "片源跳转缺少地址"}
			}
			nextU, err := parsed.Parse(loc)
			if err != nil {
				return nil, &DomainError{Status: 502, Detail: "片源跳转缺少地址"}
			}
			curURL = nextU.String()
			continue
		}
		return resp, nil
	}
	return nil, &DomainError{Status: 502, Detail: "片源跳转次数过多"}
}

func dramaReadLimited(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, &DomainError{Status: 502, Detail: "播放列表过大"}
	}
	return data, nil
}

func dramaReadMedia(ctx context.Context, rawURL, proxyURL, base, token string, headers map[string]string) ([]byte, string, error) {
	resp, err := dramaOpenMedia(ctx, rawURL, proxyURL, base, token, headers, 12*time.Second)
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		return nil, "", &DomainError{Status: 502, Detail: fmt.Sprintf("上游 HTTP %d", resp.StatusCode)}
	}
	body, err := dramaReadLimited(resp.Body, dramaMaxPlaylist)
	if err != nil {
		return nil, "", err
	}
	return body, respFinalURL(resp, rawURL), nil
}

func dramaGetAbsJSON(ctx context.Context, rawURL, proxyURL, token, base string) (map[string]any, string, error) {
	raw, finalURL, err := dramaReadMedia(ctx, rawURL, proxyURL, base, token, nil)
	if err != nil {
		return nil, "", &DomainError{Status: 502, Detail: "片源地址解析不出来"}
	}
	var data map[string]any
	if json.Unmarshal(raw, &data) != nil || data == nil {
		return nil, "", &DomainError{Status: 502, Detail: "片源地址解析不出来"}
	}
	return data, finalURL, nil
}

// ── HLS Signed Part Tokens (12-byte truncated HMAC-SHA256, exact match with dramas.py) ──

func (s *Service) dramaPartKey() ([]byte, error) {
	rawKey, err := s.keys.RawSecretKey()
	if err != nil {
		return nil, err
	}
	mac := hmac.New(sha256.New, rawKey)
	mac.Write([]byte(PurposeHLSPart))
	return mac.Sum(nil), nil
}

// SignDramaPart mirrors app/dramas.py:sign_part.
func (s *Service) SignDramaPart(rawURL, referer string, useProxy bool, nowSec float64) (string, error) {
	key, err := s.dramaPartKey()
	if err != nil {
		return "", err
	}
	body, err := marshalCompactJSON(map[string]any{
		"u": rawURL,
		"r": referer,
		"p": useProxy,
		"x": int64(nowSec) + dramaPartTTL,
	})
	if err != nil {
		return "", err
	}
	payload := base64.RawURLEncoding.EncodeToString(body)
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(payload))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil)[:12])
	return payload + "." + sig, nil
}

// VerifyDramaPart mirrors app/dramas.py:verify_part.
func (s *Service) VerifyDramaPart(token string, nowSec float64) (string, string, bool, bool) {
	payload, sig, ok := strings.Cut(token, ".")
	if !ok || payload == "" || sig == "" {
		return "", "", false, false
	}
	key, err := s.dramaPartKey()
	if err != nil {
		return "", "", false, false
	}
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(payload))
	want := mac.Sum(nil)[:12]
	got, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(sig, "="))
	if err != nil || !hmac.Equal(want, got) {
		return "", "", false, false
	}
	decoded, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(payload, "="))
	if err != nil {
		return "", "", false, false
	}
	var data map[string]any
	if json.Unmarshal(decoded, &data) != nil || data == nil {
		return "", "", false, false
	}
	if int64(toFloatAny(data["x"])) < int64(nowSec) {
		return "", "", false, false
	}
	u := stringOrEmpty(data["u"])
	parts, err := url.Parse(u)
	if err != nil {
		return "", "", false, false
	}
	scheme := strings.ToLower(parts.Scheme)
	if (scheme != "http" && scheme != "https") || parts.Hostname() == "" || parts.User != nil {
		return "", "", false, false
	}
	return u, stringOrEmpty(data["r"]), toBoolAny(data["p"]), true
}

func dramaOrigin(rawURL string) string {
	p, err := url.Parse(rawURL)
	if err != nil || p.Scheme == "" || p.Host == "" {
		return ""
	}
	return p.Scheme + "://" + p.Host + "/"
}

func (s *Service) dramaPartLink(uri, playlistURL, referer string, useProxy bool, nowSec float64) (string, error) {
	baseU, err := url.Parse(playlistURL)
	if err != nil {
		return "", &DomainError{Status: 502, Detail: "播放列表里有不认识的地址"}
	}
	absU, err := baseU.Parse(uri)
	if err != nil {
		return "", &DomainError{Status: 502, Detail: "播放列表里有不认识的地址"}
	}
	scheme := strings.ToLower(absU.Scheme)
	if (scheme != "http" && scheme != "https") || absU.Hostname() == "" || absU.User != nil {
		return "", &DomainError{Status: 502, Detail: "播放列表里有不认识的地址"}
	}
	tok, err := s.SignDramaPart(absU.String(), referer, useProxy, nowSec)
	if err != nil {
		return "", err
	}
	return dramaPartPath + url.QueryEscape(tok), nil
}

// RewriteDramaPlaylist mirrors app/dramas.py:rewrite_playlist.
func (s *Service) RewriteDramaPlaylist(text, playlistURL string, useProxy bool, nowSec float64) (string, error) {
	referer := dramaOrigin(playlistURL)
	lines := strings.Split(text, "\n")
	out := make([]string, 0, len(lines))
	for _, raw := range lines {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if strings.HasPrefix(line, "#") {
			if strings.Contains(line, `URI="`) || strings.Contains(line, `uri="`) {
				var subErr error
				line = dramaURIAttrRe.ReplaceAllStringFunc(line, func(m string) string {
					if subErr != nil {
						return m
					}
					parts := dramaURIAttrRe.FindStringSubmatch(m)
					if len(parts) != 4 {
						return m
					}
					link, err := s.dramaPartLink(parts[2], playlistURL, referer, useProxy, nowSec)
					if err != nil {
						subErr = err
						return m
					}
					return parts[1] + link + parts[3]
				})
				if subErr != nil {
					return "", subErr
				}
			}
			out = append(out, line)
		} else if line != "" {
			link, err := s.dramaPartLink(line, playlistURL, referer, useProxy, nowSec)
			if err != nil {
				return "", err
			}
			out = append(out, link)
		} else {
			out = append(out, "")
		}
	}
	return strings.Join(out, "\n") + "\n", nil
}

// ── Drama Config & Overlay CRUD ──

func CleanDramaBase(raw string) (string, error) {
	base := strings.TrimRight(strings.TrimSpace(raw), "/")
	if base == "" {
		return "", &DomainError{Status: 400, Detail: "地址不能为空"}
	}
	if len([]rune(base)) > 200 {
		return "", &DomainError{Status: 400, Detail: "地址太长了"}
	}
	if strings.Contains(base, "@") {
		return "", &DomainError{Status: 400, Detail: "地址里不要带账号密码"}
	}
	parts, err := url.Parse(base)
	if err != nil {
		return "", &DomainError{Status: 400, Detail: "地址格式不对"}
	}
	scheme := strings.ToLower(parts.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", &DomainError{Status: 400, Detail: "地址要以 http:// 或 https:// 开头"}
	}
	host := strings.ToLower(parts.Hostname())
	if host == "" || strings.Contains(base, " ") {
		return "", &DomainError{Status: 400, Detail: "地址格式不对"}
	}
	if host == "localhost" || host == "localhost.localdomain" || host == "::1" || host == "0.0.0.0" || host == "metadata.google.internal" || isLoopbackOrMetadataIP(host) {
		return "", &DomainError{Status: 400, Detail: "这个地址填不了"}
	}
	return base, nil
}

func dramaSlug(name, base string, taken map[string]bool) string {
	raw := dramaSlugCleanRe.ReplaceAllString(strings.ToLower(name), "")
	if len(raw) > 10 {
		raw = raw[:10]
	}
	if raw == "" {
		if p, err := url.Parse(base); err == nil {
			raw = dramaSlugCleanRe.ReplaceAllString(strings.ToLower(p.Hostname()), "")
			if len(raw) > 10 {
				raw = raw[:10]
			}
		}
	}
	if raw == "" {
		raw = "src"
	}
	sid := raw
	i := 2
	for taken[sid] {
		cand := fmt.Sprintf("%s%d", raw, i)
		if len(cand) > 16 {
			cand = cand[:16]
		}
		sid = cand
		i++
	}
	return sid
}

func (s *Service) saveDramaConfigTx(ctx context.Context, conn *sql.Conn, cfg dramaConfig) error {
	svcs := make([]map[string]any, 0, len(cfg.Services))
	for _, sv := range cfg.Services {
		svcs = append(svcs, map[string]any{
			"id":    sv.ID,
			"name":  sv.Name,
			"base":  sv.Base,
			"token": sv.Token,
		})
	}
	payload := map[string]any{"services": svcs}
	if cfg.EnabledCustomized {
		en := cfg.Enabled
		if en == nil {
			en = []string{}
		}
		payload["enabled"] = en
	}
	enc, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	_, err = conn.ExecContext(ctx,
		"INSERT INTO settings(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
		DramaSourcesSettingKey, string(enc),
	)
	return err
}

func (s *Service) loadDramaOverlay(ctx context.Context) map[string]map[string]any {
	raw := s.loadSettingMap(ctx, dramaSettingOverlay)
	out := map[string]map[string]any{}
	if raw == nil {
		return out
	}
	for k, valAny := range raw {
		if strings.Count(k, ":") != 1 {
			continue
		}
		sid, pid, _ := strings.Cut(k, ":")
		if !dramaSIDRe.MatchString(sid) || !dramaProviderRe.MatchString(pid) {
			continue
		}
		vm, ok := valAny.(map[string]any)
		if !ok || vm == nil {
			continue
		}
		entry := map[string]any{}
		if alias := truncStr(strings.TrimSpace(stringOrEmpty(vm["alias"])), 24); alias != "" {
			entry["alias"] = alias
		}
		if tag := truncStr(strings.TrimSpace(stringOrEmpty(vm["tag"])), 12); tag != "" {
			entry["tag"] = tag
		}
		if ord, has := vm["order"]; has {
			if _, isBool := ord.(bool); !isBool {
				if n := widgetInt(ord, nil); n != nil {
					v := *n
					if v < 0 {
						v = 0
					}
					if v > 9999 {
						v = 9999
					}
					entry["order"] = v
				}
			}
		}
		if toBoolAny(vm["hidden"]) {
			entry["hidden"] = true
		}
		if toBoolAny(vm["proxy"]) {
			entry["proxy"] = true
		}
		if len(entry) > 0 {
			out[k] = entry
		}
	}
	return out
}

func decorateDramaProvider(provider map[string]any, entry map[string]any) map[string]any {
	out := make(map[string]any, len(provider)+6)
	for k, v := range provider {
		out[k] = v
	}
	alias := stringOrEmpty(entry["alias"])
	title := stringOrEmpty(provider["title"])
	out["alias"] = alias
	if alias != "" {
		out["name"] = alias
	} else {
		out["name"] = title
	}
	out["tag"] = stringOrEmpty(entry["tag"])
	out["hidden"] = toBoolAny(entry["hidden"])
	out["proxy"] = toBoolAny(entry["proxy"])
	if entry != nil {
		out["order"] = entry["order"]
	} else {
		out["order"] = nil
	}
	return out
}

func (s *Service) AddDramaService(ctx context.Context, name, rawBase, token string) error {
	base, err := CleanDramaBase(rawBase)
	if err != nil {
		return err
	}
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var rawMap map[string]any
		var rawStr string
		if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", DramaSourcesSettingKey).Scan(&rawStr); err == nil {
			_ = json.Unmarshal([]byte(rawStr), &rawMap)
		}
		cfg := loadDramaConfigMap(rawMap)
		taken := map[string]bool{}
		for _, sv := range cfg.Services {
			if sv.Base == base {
				return &DomainError{Status: 409, Detail: "这个地址已经加过了"}
			}
			taken[sv.ID] = true
		}
		host := ""
		if p, err := url.Parse(base); err == nil {
			host = p.Hostname()
		}
		slugSeed := strings.TrimSpace(name)
		if slugSeed == "" {
			slugSeed = host
		}
		sid := dramaSlug(slugSeed, base, taken)
		dispName := strings.TrimSpace(name)
		if dispName == "" {
			dispName = host
		}
		if dispName == "" {
			dispName = sid
		}
		cfg.Services = append(cfg.Services, dramaService{
			ID:    sid,
			Name:  truncStr(dispName, 24),
			Base:  base,
			Token: truncStr(strings.TrimSpace(token), 256),
		})
		return s.saveDramaConfigTx(ctx, conn, cfg)
	})
}

func (s *Service) RemoveDramaService(ctx context.Context, sid string) error {
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var rawMap map[string]any
		var rawStr string
		if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", DramaSourcesSettingKey).Scan(&rawStr); err == nil {
			_ = json.Unmarshal([]byte(rawStr), &rawMap)
		}
		cfg := loadDramaConfigMap(rawMap)
		left := make([]dramaService, 0, len(cfg.Services))
		for _, sv := range cfg.Services {
			if sv.ID != sid {
				left = append(left, sv)
			}
		}
		if len(left) == len(cfg.Services) {
			return &DomainError{Status: 404, Detail: "没有这个服务"}
		}
		cfg.Services = left
		newEn := make([]string, 0, len(cfg.Enabled))
		for _, k := range cfg.Enabled {
			sPart, _, _ := strings.Cut(k, ":")
			if sPart != sid {
				newEn = append(newEn, k)
			}
		}
		cfg.Enabled = newEn
		return s.saveDramaConfigTx(ctx, conn, cfg)
	})
}

func (s *Service) SetDramaEnabled(ctx context.Context, keys []string) error {
	seen := map[string]bool{}
	err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var rawMap map[string]any
		var rawStr string
		if err := conn.QueryRowContext(ctx, "SELECT value FROM settings WHERE key=?", DramaSourcesSettingKey).Scan(&rawStr); err == nil {
			_ = json.Unmarshal([]byte(rawStr), &rawMap)
		}
		cfg := loadDramaConfigMap(rawMap)
		known := map[string]bool{}
		for _, sv := range cfg.Services {
			known[sv.ID] = true
		}
		out := []string{}
		for _, k := range keys {
			if strings.Count(k, ":") != 1 || seen[k] {
				continue
			}
			sid, pid, _ := strings.Cut(k, ":")
			if !known[sid] || !dramaProviderRe.MatchString(pid) {
				continue
			}
			seen[k] = true
			out = append(out, k)
		}
		cfg.Enabled = out
		cfg.EnabledCustomized = true
		return s.saveDramaConfigTx(ctx, conn, cfg)
	})
	if err != nil {
		return err
	}
	// Match Python cache eviction for disabled providers.
	dramaCacheMu.Lock()
	for k := range dramaCoreCache {
		parts := strings.SplitN(k, "\x00", 3)
		if len(parts) >= 2 && !seen[parts[0]+":"+parts[1]] {
			delete(dramaCoreCache, k)
		}
	}
	for k := range dramaListCache {
		parts := strings.SplitN(k, "\x00", 3)
		if len(parts) >= 2 && !seen[parts[0]+":"+parts[1]] {
			delete(dramaListCache, k)
		}
	}
	dramaCacheMu.Unlock()
	return nil
}

func (s *Service) SetDramaProxy(ctx context.Context, key, proxyMode string) error {
	_, err := s.SaveWatchProxyConfig(ctx, map[string]any{
		"plugin_proxy": map[string]any{key: proxyMode},
	})
	return err
}

func (s *Service) dramaResolve(ctx context.Context, sid, provider string) (dramaService, error) {
	cfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
	return cfg.resolve(sid, provider)
}

func (s *Service) dramaRoute(ctx context.Context, sid, provider string) (dramaService, string, bool, error) {
	svc, err := s.dramaResolve(ctx, sid, provider)
	if err != nil {
		return dramaService{}, "", false, err
	}
	cfg := s.LoadWatchProxyConfig(ctx)
	proxyURL, useProxy, _ := EffectiveWatchProxyDecision(cfg, sid+":"+provider, provider)
	return svc, proxyURL, useProxy, nil
}

// ── Upstream discovery & caching ──

func dramaProviders(ctx context.Context, base string, refresh bool, token string) ([]map[string]any, error) {
	now := dramaNowFloat()
	if !refresh {
		dramaCacheMu.Lock()
		hit, ok := dramaProvCache[base]
		dramaCacheMu.Unlock()
		if ok && hit.Exp > now {
			return hit.Val, nil
		}
	}
	payload, err := dramaGetJSON(ctx, base, "/api/v1/providers", "", token)
	if err != nil {
		return nil, err
	}
	out := widgetProviders(payload)
	dramaCacheMu.Lock()
	dramaProvCache[base] = dramaCacheEntry[[]map[string]any]{Exp: now + dramaProvidersTTL, Val: out}
	dramaCacheMu.Unlock()
	return out, nil
}

func dramaDiagnosticsSnap(ctx context.Context, base string, refresh bool, token string) map[string]map[string]any {
	now := dramaNowFloat()
	if !refresh {
		dramaCacheMu.Lock()
		hit, ok := dramaDiagCache[base]
		dramaCacheMu.Unlock()
		if ok && hit.Exp > now {
			return hit.Val
		}
	}
	dctx, cancel := context.WithTimeout(ctx, dramaDiagTimeout)
	defer cancel()
	payload, err := dramaGetJSON(dctx, base, "/api/v1/diagnostics", "", token)
	var out map[string]map[string]any
	if err != nil {
		out = map[string]map[string]any{}
	} else {
		out = widgetNets(payload)
	}
	dramaCacheMu.Lock()
	dramaDiagCache[base] = dramaCacheEntry[map[string]map[string]any]{Exp: now + dramaDiagTTL, Val: out}
	dramaCacheMu.Unlock()
	return out
}

func dramaComponentsList(ctx context.Context, base string, refresh bool, token string) []map[string]any {
	now := dramaNowFloat()
	if !refresh {
		dramaCacheMu.Lock()
		hit, ok := dramaCompCache[base]
		dramaCacheMu.Unlock()
		if ok && hit.Exp > now {
			return hit.Val
		}
	}
	cctx, cancel := context.WithTimeout(ctx, dramaProbeTimeout)
	defer cancel()
	payload, err := dramaGetJSON(cctx, base, "/api/v1/components/catalog", "", token)
	if err != nil {
		return []map[string]any{}
	}
	out := widgetComponents(payload)
	dramaCacheMu.Lock()
	dramaCompCache[base] = dramaCacheEntry[[]map[string]any]{Exp: now + dramaComponentsTTL, Val: out}
	dramaCacheMu.Unlock()
	return out
}

func dramaBuiltinEntry(svcID string, comp map[string]any, have map[string]bool, overlay map[string]map[string]any) map[string]any {
	cid := stringOrEmpty(comp["id"])
	key := svcID + ":" + cid
	alt := dramaBuiltinAlt[cid]
	if alt != "" && !have[alt] {
		alt = ""
	}
	reason := dramaBuiltinReason[cid]
	if reason == "" {
		reason = "抓取逻辑在手机端组件里完成，服务端没有对应实现"
	}
	base := map[string]any{
		"id":         cid,
		"title":      comp["title"],
		"version":    comp["version"],
		"desc":       comp["desc"],
		"icon":       "",
		"caps":       []string{},
		"categories": []map[string]any{},
	}
	out := decorateDramaProvider(base, overlay[key])
	out["key"] = key
	out["enabled"] = false
	out["health"] = map[string]any{}
	out["net"] = map[string]any{}
	out["builtin"] = true
	out["usable"] = false
	out["reason"] = reason
	out["alt"] = alt
	out["backend_caps"] = comp["caps"]
	return out
}

// GetDramaCatalog mirrors app/dramas.py:catalog.
func (s *Service) GetDramaCatalog(ctx context.Context, refresh bool) (map[string]any, error) {
	cfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
	enabled := map[string]bool{}
	for _, k := range cfg.Enabled {
		enabled[k] = true
	}
	overlay := s.loadDramaOverlay(ctx)
	proxyCfg := s.LoadWatchProxyConfig(ctx)

	type probeRes struct {
		provs []map[string]any
		err   error
		nets  map[string]map[string]any
		comps []map[string]any
	}
	results := make([]probeRes, len(cfg.Services))
	var wg sync.WaitGroup
	for i, sv := range cfg.Services {
		wg.Add(1)
		go func(idx int, svc dramaService) {
			defer wg.Done()
			var r probeRes
			var inner sync.WaitGroup
			inner.Add(3)
			go func() {
				defer inner.Done()
				pctx, cancel := context.WithTimeout(ctx, dramaProbeTimeout)
				defer cancel()
				provs, err := dramaProviders(pctx, svc.Base, refresh, svc.Token)
				if err != nil {
					if pctx.Err() == context.DeadlineExceeded {
						r.err = &DomainError{Status: 502, Detail: "这台服务没响应"}
					} else {
						r.err = err
					}
					return
				}
				r.provs = provs
			}()
			go func() {
				defer inner.Done()
				r.nets = dramaDiagnosticsSnap(ctx, svc.Base, refresh, svc.Token)
			}()
			go func() {
				defer inner.Done()
				r.comps = dramaComponentsList(ctx, svc.Base, refresh, svc.Token)
			}()
			inner.Wait()
			results[idx] = r
		}(i, sv)
	}
	wg.Wait()

	servicesOut := make([]map[string]any, 0, len(cfg.Services))
	for i, svc := range cfg.Services {
		r := results[i]
		entry := map[string]any{
			"id":        svc.ID,
			"name":      svc.Name,
			"base":      svc.Base,
			"has_token": svc.Token != "",
			"online":    false,
			"error":     "",
			"providers": []map[string]any{},
			"total":     0,
		}
		if r.err != nil {
			msg := r.err.Error()
			if msg == "" {
				msg = "这台服务连不上"
			}
			entry["error"] = msg
		} else {
			entry["online"] = true
			have := map[string]bool{}
			provRows := make([]map[string]any, 0, len(r.provs)+len(r.comps))
			for _, p := range r.provs {
				pid := stringOrEmpty(p["id"])
				key := svc.ID + ":" + pid
				one := decorateDramaProvider(p, overlay[key])
				one["key"] = key
				if cfg.EnabledCustomized {
					one["enabled"] = enabled[key]
				} else {
					one["enabled"] = true
				}
				_, resolvedProxy, cfgMode := EffectiveWatchProxyDecision(proxyCfg, key, pid)
				one["proxy_mode"] = cfgMode
				one["resolved_proxy"] = resolvedProxy
				one["vpn_recommended"] = IsVPNRecommended(key, pid)
				one["health"] = dramaHealthOf(svc.Base, pid)
				if netInfo, ok := r.nets[pid]; ok && netInfo != nil {
					one["net"] = netInfo
				} else {
					one["net"] = map[string]any{}
				}
				one["builtin"] = false
				one["usable"] = true
				provRows = append(provRows, one)
				have[pid] = true
			}
			for _, comp := range r.comps {
				if have[stringOrEmpty(comp["id"])] {
					continue
				}
				provRows = append(provRows, dramaBuiltinEntry(svc.ID, comp, have, overlay))
			}
			entry["providers"] = provRows
			if len(r.comps) > 0 {
				entry["total"] = len(r.comps)
			} else {
				entry["total"] = len(provRows)
			}
		}
		servicesOut = append(servicesOut, entry)
	}
	return map[string]any{"services": servicesOut}, nil
}

func (s *Service) dramaAttachPoster(row map[string]any, posterVal string, hdrs map[string]string, base, key string, useProxy bool, nowSec float64) {
	if posterVal == "" {
		return
	}
	baseU, err := url.Parse(strings.TrimRight(base, "/") + "/")
	if err != nil {
		row["poster"] = ""
		return
	}
	uObj, err := baseU.Parse(posterVal)
	if err != nil {
		row["poster"] = ""
		return
	}
	fullURL := uObj.String()
	scheme := strings.ToLower(uObj.Scheme)
	if (scheme != "http" && scheme != "https") || uObj.User != nil {
		row["poster"] = ""
		return
	}
	mergedHdrs := map[string]string{"User-Agent": dramaHLSUA}
	for k, v := range hdrs {
		mergedHdrs[k] = v
	}
	if IsPrivateOrLANHost(fullURL) {
		if !SameOrigin(fullURL, base) {
			row["poster"] = ""
			return
		}
		tok, err := s.SignWatchToken(PurposeCapyCover, map[string]any{
			"u": fullURL,
			"k": key,
			"h": mergedHdrs,
		}, WatchImageTTL, nowSec)
		if err != nil {
			row["poster"] = ""
			return
		}
		row["poster"] = "/api/drama-cover?t=" + tok
		return
	}
	signed := s.SignWatchImageRef(fullURL, key, useProxy, mergedHdrs, nowSec)
	if useProxy {
		row["poster"] = signed
		row["cover_fallback"] = fullURL
	} else {
		row["poster"] = fullURL
		row["cover_fallback"] = signed
	}
	row["cover_headers"] = mergedHdrs
}

func (s *Service) dramaListItemsInternal(ctx context.Context, base, provider, category string, page int, keyword, rank string, fresh bool, token string, useProxy bool, pluginKey string, nowSec float64) (map[string]any, error) {
	if page < 1 {
		page = 1
	}
	if page > 100 {
		page = 100
	}
	keyword = strings.TrimSpace(keyword)
	if keyword == "" && category == "" {
		if provs, err := dramaProviders(ctx, base, false, token); err == nil {
			for _, p := range provs {
				if stringOrEmpty(p["id"]) == provider {
					if cats, ok := p["categories"].([]map[string]any); ok && len(cats) > 0 {
						category = stringOrEmpty(cats[0]["id"])
					}
					break
				}
			}
		}
	}
	cacheKey := fmt.Sprintf("%s\x00%s\x00%s\x00%d\x00%s\x00%s\x00%v\x00%s\x00%s", base, provider, category, page, keyword, rank, useProxy, pluginKey, dramaCredHash(token))
	now := dramaNowFloat()
	if !fresh {
		dramaCacheMu.Lock()
		hit, ok := dramaListCache[cacheKey]
		dramaCacheMu.Unlock()
		if ok && hit.Exp > now {
			return hit.Val, nil
		}
	}

	root := "/api/v1/providers/" + provider
	var path string
	if keyword != "" {
		path = fmt.Sprintf("%s/search?q=%s&page=%d", root, url.QueryEscape(keyword), page)
	} else {
		q := fmt.Sprintf("page=%d", page)
		if category != "" {
			q = "category=" + url.QueryEscape(category) + "&" + q
		}
		if rank != "" {
			q += "&rank=" + url.QueryEscape(rank)
		}
		path = root + "/browse?" + q
	}
	payload, err := dramaGetJSON(ctx, base, path, provider, token)
	if err != nil {
		return nil, err
	}
	rawList, _ := payload["items"].([]any)
	normItems := widgetItems(rawList)
	byID := map[string]map[string]any{}
	for _, r := range rawList {
		if rm, ok := r.(map[string]any); ok {
			if id := widgetPick(rm, 160, "", "id", "mediaId"); id != "" {
				byID[id] = rm
			}
		}
	}
	pkey := pluginKey
	if pkey == "" {
		pkey = "capy:" + provider
	}
	for _, it := range normItems {
		pr, ph := widgetPosterRef(byID[stringOrEmpty(it["id"])])
		s.dramaAttachPoster(it, pr, ph, base, pkey, useProxy, nowSec)
	}
	result := widgetPageMeta(payload, page)
	result["items"] = normItems
	dramaCacheMu.Lock()
	dramaListCache[cacheKey] = dramaCacheEntry[map[string]any]{Exp: now + dramaListTTL, Val: result}
	for k, v := range dramaListCache {
		if v.Exp <= now {
			delete(dramaListCache, k)
		}
	}
	dramaCacheMu.Unlock()
	return result, nil
}

// ListDramas mirrors GET /api/dramas/{sid}/{provider}.
func (s *Service) ListDramas(ctx context.Context, sid, provider, category string, page int, q, rank string, nowSec float64) (map[string]any, error) {
	svc, _, useProxy, err := s.dramaRoute(ctx, sid, provider)
	if err != nil {
		return nil, err
	}
	return s.dramaListItemsInternal(ctx, svc.Base, provider, category, page, q, rank, false, svc.Token, useProxy, sid+":"+provider, nowSec)
}

func dramaDetailInternal(ctx context.Context, base, provider, itemID, token string) (*widgetDetailData, error) {
	if !dramaItemIDRe.MatchString(itemID) || strings.Contains(itemID, "..") {
		return nil, &DomainError{Status: 400, Detail: "内容编号不对"}
	}
	cacheKey := fmt.Sprintf("%s\x00%s\x00%s\x00%s", base, provider, itemID, dramaCredHash(token))
	now := dramaNowFloat()
	dramaCacheMu.Lock()
	hit, ok := dramaCoreCache[cacheKey]
	dramaCacheMu.Unlock()
	if ok && hit.Exp > now {
		return hit.Val, nil
	}
	payload, err := dramaGetJSON(ctx, base, "/api/v1/providers/"+provider+"/items/"+url.PathEscape(itemID), provider, token)
	if err != nil {
		return nil, err
	}
	data := widgetDetail(itemID, payload)
	if data == nil {
		return nil, &DomainError{Status: 404, Detail: "这个内容还没有可播的剧集"}
	}
	dramaCacheMu.Lock()
	dramaCoreCache[cacheKey] = dramaCacheEntry[*widgetDetailData]{Exp: now + dramaDetailTTL, Val: data}
	for k, v := range dramaCoreCache {
		if v.Exp <= now {
			delete(dramaCoreCache, k)
		}
	}
	dramaCacheMu.Unlock()
	return data, nil
}

// GetDramaDetail mirrors GET /api/dramas/{sid}/{provider}/{item_id}.
func (s *Service) GetDramaDetail(ctx context.Context, sid, provider, itemID string, fresh bool, nowSec float64) (map[string]any, error) {
	svc, _, useProxy, err := s.dramaRoute(ctx, sid, provider)
	if err != nil {
		return nil, err
	}
	if fresh {
		dramaCacheMu.Lock()
		delete(dramaCoreCache, fmt.Sprintf("%s\x00%s\x00%s\x00%s", svc.Base, provider, itemID, dramaCredHash(svc.Token)))
		dramaCacheMu.Unlock()
	}
	data, err := dramaDetailInternal(ctx, svc.Base, provider, itemID, svc.Token)
	if err != nil {
		return nil, err
	}
	pub := widgetPublicDetail(data)
	s.dramaAttachPoster(pub, data.PosterRef, data.PosterHdrs, svc.Base, sid+":"+provider, useProxy, nowSec)
	return pub, nil
}

// FetchDramaCover mirrors GET /api/drama-cover.
func (s *Service) FetchDramaCover(ctx context.Context, token string, nowSec float64) ([]byte, string, error) {
	info, err := s.VerifyWatchToken(PurposeCapyCover, token, nowSec)
	if err != nil {
		return nil, "", err
	}
	key := stringOrEmpty(info["k"])
	sid, provider, ok := strings.Cut(key, ":")
	if !ok {
		return nil, "", &DomainError{Status: 502, Detail: "封面不可用"}
	}
	svc, err := s.dramaResolve(ctx, sid, provider)
	if err != nil {
		return nil, "", err
	}
	targetURL := stringOrEmpty(info["u"])
	if !SameOrigin(targetURL, svc.Base) {
		return nil, "", &DomainError{Status: 403, Detail: "封面来源已变更"}
	}
	hdrs := map[string]string{}
	if hm, ok := info["h"].(map[string]any); ok {
		for k, v := range hm {
			if v != nil {
				hdrs[k] = fmt.Sprint(v)
			}
		}
	}
	resp, err := dramaOpenMedia(ctx, targetURL, "", svc.Base, "", hdrs, 12*time.Second)
	if err != nil {
		return nil, "", &DomainError{Status: 502, Detail: "封面不可用"}
	}
	defer resp.Body.Close()
	mime := strings.ToLower(strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0]))
	validMime := mime == "image/jpeg" || mime == "image/png" || mime == "image/webp" || mime == "image/gif" || mime == "image/avif"
	if resp.StatusCode >= 400 || !validMime {
		return nil, "", &DomainError{Status: 502, Detail: "封面不可用"}
	}
	data, err := dramaReadLimited(resp.Body, 8*1024*1024)
	if err != nil {
		return nil, "", &DomainError{Status: 502, Detail: "封面不可用"}
	}
	return data, mime, nil
}

// ── Playback Probing & Streaming ──

func dramaPlayCacheKey(base, provider, itemID string, ep int, token, proxyURL string) string {
	return fmt.Sprintf("%s\x00%s\x00%s\x00%d\x00%s\x00%s", base, provider, itemID, ep, dramaCredHash(token), proxyURL)
}

func dramaCandidates(ctx context.Context, base string, ep widgetEpisode, token, proxyURL, exclude string) []string {
	seen := map[string]bool{}
	var ordered []string
	add := func(u string) {
		if u == "" || seen[u] {
			return
		}
		seen[u] = true
		ordered = append(ordered, u)
	}
	baseU, _ := url.Parse(strings.TrimRight(base, "/") + "/")
	if ep.Resolve != "" && baseU != nil {
		if ru, err := baseU.Parse(ep.Resolve); err == nil {
			if data, finalURL, err := dramaGetAbsJSON(ctx, ru.String(), proxyURL, token, base); err == nil {
				fu, _ := url.Parse(finalURL)
				for _, obj := range []map[string]any{data, asMap(data["data"])} {
					if obj == nil || fu == nil {
						continue
					}
					for _, val := range widgetMediaCandidates(obj) {
						if cu, err := fu.Parse(val); err == nil {
							add(cu.String())
						}
					}
				}
			}
		}
	}
	cands := ep.Candidates
	if len(cands) == 0 && ep.URL != "" {
		cands = []string{ep.URL}
	}
	for _, val := range cands {
		if val == "" || baseU == nil {
			continue
		}
		if cu, err := baseU.Parse(val); err == nil {
			add(cu.String())
		}
	}
	if exclude == "" {
		return ordered
	}
	out := make([]string, 0, len(ordered))
	deferred := false
	for _, u := range ordered {
		if u == exclude {
			deferred = true
			continue
		}
		out = append(out, u)
	}
	if deferred {
		out = append(out, exclude)
	}
	return out
}

func asMap(v any) map[string]any {
	m, _ := v.(map[string]any)
	return m
}

func dramaProbeURL(ctx context.Context, targetURL, base, token, proxyURL string) (bool, error) {
	for _, ranged := range []bool{true, false} {
		hdrs := map[string]string{}
		if ranged {
			hdrs["Range"] = "bytes=0-4095"
		}
		resp, err := dramaOpenMedia(ctx, targetURL, proxyURL, base, token, hdrs, 12*time.Second)
		if err != nil {
			return false, err
		}
		if resp.StatusCode >= 400 {
			code := resp.StatusCode
			_ = resp.Body.Close()
			if ranged && (code == 400 || code == 403 || code == 405 || code == 406 || code == 416 || code == 501) {
				continue
			}
			return false, &DomainError{Status: 502, Detail: fmt.Sprintf("探测 HTTP %d", code)}
		}
		buf := make([]byte, 128)
		n, _ := io.ReadFull(resp.Body, buf)
		ct := strings.ToLower(resp.Header.Get("Content-Type"))
		_ = resp.Body.Close()
		head := bytes.TrimLeft(buf[:n], "\xef\xbb\xbf \n\r\t")
		if bytes.HasPrefix(head, []byte("#EXTM3U")) {
			return true, nil
		}
		if len(head) == 0 || head[0] == '<' || head[0] == '{' || head[0] == '[' ||
			strings.Contains(ct, "html") || strings.Contains(ct, "json") || strings.Contains(ct, "mpegurl") {
			return false, &DomainError{Status: 502, Detail: "片源返回的内容不是视频"}
		}
		if strings.HasPrefix(ct, "text/") && !bytes.Contains(head, []byte("ftyp")) {
			return false, &DomainError{Status: 502, Detail: "片源返回了文本"}
		}
		return false, nil
	}
	return false, &DomainError{Status: 502, Detail: "探测失败"}
}

func dramaSelectStream(ctx context.Context, base, provider, itemID string, episode int, token, proxyURL string, fresh bool, exclude string) (string, bool, error) {
	sctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	ck := dramaPlayCacheKey(base, provider, itemID, episode, token, proxyURL)
	detailKey := fmt.Sprintf("%s\x00%s\x00%s\x00%s", base, provider, itemID, dramaCredHash(token))
	dramaCacheMu.Lock()
	if fresh {
		delete(dramaCoreCache, detailKey)
		delete(dramaPlayCache, ck)
	}
	hit, ok := dramaPlayCache[ck]
	dramaCacheMu.Unlock()
	if ok && hit.Exp > dramaNowFloat() {
		return hit.Val.URL, hit.Val.IsHLS, nil
	}

	attempts := 2
	if fresh {
		attempts = 1
	}
	var lastErr error = &DomainError{Status: 502, Detail: "没有可用的播放地址"}
	for attempt := 0; attempt < attempts; attempt++ {
		if attempt > 0 {
			dramaCacheMu.Lock()
			delete(dramaCoreCache, detailKey)
			dramaCacheMu.Unlock()
		}
		data, err := dramaDetailInternal(sctx, base, provider, itemID, token)
		if err != nil {
			if sctx.Err() == context.DeadlineExceeded {
				return "", false, &DomainError{Status: 504, Detail: "播放探测超时"}
			}
			return "", false, err
		}
		var found *widgetEpisode
		for i := range data.Episodes {
			if data.Episodes[i].N == episode {
				found = &data.Episodes[i]
				break
			}
		}
		if found == nil && episode >= 1 && episode <= len(data.Episodes) {
			found = &data.Episodes[episode-1]
		}
		if found == nil {
			return "", false, &DomainError{Status: 404, Detail: "没有这一集"}
		}
		for _, cand := range dramaCandidates(sctx, base, *found, token, proxyURL, exclude) {
			isHLS, err := dramaProbeURL(sctx, cand, base, token, proxyURL)
			if err != nil {
				lastErr = err
				continue
			}
			now := dramaNowFloat()
			dramaCacheMu.Lock()
			for k, v := range dramaPlayCache {
				if v.Exp <= now {
					delete(dramaPlayCache, k)
				}
			}
			dramaPlayCache[ck] = dramaCacheEntry[dramaStreamProbeVal]{
				Exp: now + dramaPlayTTL,
				Val: dramaStreamProbeVal{URL: cand, IsHLS: isHLS},
			}
			dramaCacheMu.Unlock()
			return cand, isHLS, nil
		}
	}
	if sctx.Err() == context.DeadlineExceeded {
		return "", false, &DomainError{Status: 504, Detail: "播放探测超时"}
	}
	return "", false, lastErr
}

// GetDramaPlayback mirrors GET /api/dramas/{sid}/{provider}/{item_id}/playback/{episode}.
func (s *Service) GetDramaPlayback(ctx context.Context, sid, provider, itemID string, episode int, fresh bool) (map[string]any, error) {
	svc, proxyURL, _, err := s.dramaRoute(ctx, sid, provider)
	if err != nil {
		return nil, err
	}
	_, isHLS, err := dramaSelectStream(ctx, svc.Base, provider, itemID, episode, svc.Token, proxyURL, fresh, "")
	if err != nil {
		return nil, err
	}
	format := "progressive"
	if isHLS {
		format = "hls"
	}
	return map[string]any{"format": format}, nil
}

// OpenDramaStream mirrors GET /api/dramas/{sid}/{provider}/{item_id}/stream/{episode}.
// When hlsBody != nil, caller sends HLS manifest with X-Love-Stream: hls.
// Otherwise caller relays resp.Body and must close resp.Body.
func (s *Service) OpenDramaStream(ctx context.Context, sid, provider, itemID string, episode int, rangeHeader string, nowSec float64) ([]byte, *http.Response, error) {
	svc, proxyURL, _, err := s.dramaRoute(ctx, sid, provider)
	if err != nil {
		return nil, nil, err
	}
	targetURL, isHLS, err := dramaSelectStream(ctx, svc.Base, provider, itemID, episode, svc.Token, proxyURL, false, "")
	if err != nil {
		return nil, nil, err
	}
	for attempt := 0; attempt < 2; attempt++ {
		if isHLS {
			body, finalURL, err := dramaReadMedia(ctx, targetURL, proxyURL, svc.Base, svc.Token, nil)
			if err == nil {
				text := strings.TrimLeft(strings.TrimPrefix(string(body), "\xef\xbb\xbf"), " \t\r\n")
				if strings.HasPrefix(text, "#EXTM3U") {
					rewritten, rwErr := s.RewriteDramaPlaylist(text, finalURL, proxyURL != "", nowSec)
					if rwErr == nil {
						return []byte(rewritten), nil, nil
					}
					err = rwErr
				} else {
					err = &DomainError{Status: 502, Detail: "播放列表失效"}
				}
			}
			if attempt > 0 {
				return nil, nil, err
			}
		} else {
			hdrs := map[string]string{}
			if rangeHeader != "" {
				hdrs["Range"] = rangeHeader
			}
			resp, err := dramaOpenMedia(ctx, targetURL, proxyURL, svc.Base, svc.Token, hdrs, 60*time.Second)
			if err == nil {
				if (resp.StatusCode == 400 || resp.StatusCode == 403 || resp.StatusCode == 405 || resp.StatusCode == 406 || resp.StatusCode == 416 || resp.StatusCode == 501) && rangeHeader == "bytes=0-" {
					_ = resp.Body.Close()
					resp, err = dramaOpenMedia(ctx, targetURL, proxyURL, svc.Base, svc.Token, nil, 60*time.Second)
				}
			}
			if err == nil {
				ct := strings.ToLower(resp.Header.Get("Content-Type"))
				if resp.StatusCode == 416 || (resp.StatusCode < 400 && !strings.Contains(ct, "html") && !strings.Contains(ct, "json")) {
					return nil, resp, nil
				}
				code := resp.StatusCode
				_ = resp.Body.Close()
				err = &DomainError{Status: 502, Detail: fmt.Sprintf("视频请求失败（HTTP %d）", code)}
			}
			if attempt > 0 {
				if _, ok := err.(*DomainError); ok {
					return nil, nil, err
				}
				return nil, nil, &DomainError{Status: 502, Detail: "播放连接失败"}
			}
		}
		targetURL, isHLS, err = dramaSelectStream(ctx, svc.Base, provider, itemID, episode, svc.Token, proxyURL, true, targetURL)
		if err != nil {
			return nil, nil, err
		}
	}
	return nil, nil, &DomainError{Status: 502, Detail: "播放连接失败"}
}

// OpenDramaPart mirrors GET /api/drama-part.
// If hlsBody != nil, return it as application/vnd.apple.mpegurl.
// Otherwise stream prefix bytes followed by resp.Body (caller closes resp.Body).
func (s *Service) OpenDramaPart(ctx context.Context, token, rangeHeader string, nowSec float64) ([]byte, []byte, *http.Response, error) {
	targetURL, referer, useProxy, ok := s.VerifyDramaPart(token, nowSec)
	if !ok {
		return nil, nil, nil, &DomainError{Status: 403, Detail: "播放地址已失效，重新选一次集"}
	}
	hdrs := map[string]string{}
	if referer != "" {
		hdrs["Referer"] = referer
	}
	if rangeHeader != "" {
		hdrs["Range"] = rangeHeader
	}
	proxyURL := ""
	if useProxy {
		proxyURL = strings.TrimSpace(stringOrEmpty(s.LoadWatchProxyConfig(ctx)["effective_proxy_url"]))
	}
	cfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
	var matchSvc dramaService
	for _, sv := range cfg.Services {
		if SameOrigin(targetURL, sv.Base) && SameOrigin(referer, sv.Base) {
			matchSvc = sv
			break
		}
	}
	resp, err := dramaOpenMedia(ctx, targetURL, proxyURL, matchSvc.Base, matchSvc.Token, hdrs, 60*time.Second)
	if err != nil {
		upstreamFailure(ctx, "drama_part", "connect", 0, err, 1)
		return nil, nil, nil, &DomainError{Status: 502, Detail: "分片连接失败"}
	}
	if resp.StatusCode == 416 {
		return nil, nil, resp, nil
	}
	if resp.StatusCode >= 400 {
		code := resp.StatusCode
		upstreamFailure(ctx, "drama_part", "status", code, nil, 1)
		_ = resp.Body.Close()
		return nil, nil, nil, &DomainError{Status: 502, Detail: fmt.Sprintf("分片 HTTP %d", code)}
	}
	first := make([]byte, 4096)
	n, _ := io.ReadFull(resp.Body, first)
	first = first[:n]
	trimmed := bytes.TrimLeft(first, "\xef\xbb\xbf \t\n\r")
	if bytes.HasPrefix(trimmed, []byte("#EXTM3U")) {
		rest, rerr := dramaReadLimited(resp.Body, dramaMaxPlaylist-int64(len(first)))
		finalURL := respFinalURL(resp, targetURL)
		_ = resp.Body.Close()
		if rerr != nil {
			upstreamFailure(ctx, "drama_part", "body", resp.StatusCode, rerr, 1)
			return nil, nil, nil, &DomainError{Status: 502, Detail: "读取子列表或分片失败"}
		}
		text := strings.TrimPrefix(string(append(first, rest...)), "\xef\xbb\xbf")
		rw, rwErr := s.RewriteDramaPlaylist(text, finalURL, useProxy, nowSec)
		if rwErr != nil {
			upstreamFailure(ctx, "drama_part", "playlist", resp.StatusCode, rwErr, 1)
			return nil, nil, nil, &DomainError{Status: 502, Detail: "读取子列表或分片失败"}
		}
		return []byte(rw), nil, nil, nil
	}
	return nil, first, resp, nil
}

// ── Diagnostics & Source Check ──

func (s *Service) dramaDiagnoseOne(ctx context.Context, base string, provider map[string]any, nowSec float64) map[string]any {
	started := time.Now()
	out := map[string]any{
		"ok":            false,
		"browse":        "",
		"detail":        "",
		"items":         0,
		"total":         0,
		"episodes":      0,
		"playable":      false,
		"needs_resolve": false,
		"sample":        "",
		"ms":            0,
	}
	pid := stringOrEmpty(provider["id"])
	cat := ""
	if cats, ok := provider["categories"].([]map[string]any); ok && len(cats) > 0 {
		cat = stringOrEmpty(cats[0]["id"])
	}
	res, err := s.dramaListItemsInternal(ctx, base, pid, cat, 1, "", "", true, "", false, "", nowSec)
	if err != nil {
		out["browse"] = err.Error()
		out["ms"] = int(time.Since(started).Milliseconds())
		return out
	}
	rows, _ := res["items"].([]map[string]any)
	out["browse"] = "ok"
	out["items"] = len(rows)
	out["total"] = res["total"]
	if len(rows) == 0 {
		out["detail"] = "这个分类是空的"
		out["ms"] = int(time.Since(started).Milliseconds())
		return out
	}
	out["sample"] = rows[0]["title"]
	data, err := dramaDetailInternal(ctx, base, pid, stringOrEmpty(rows[0]["id"]), "")
	if err != nil {
		out["detail"] = err.Error()
		out["ms"] = int(time.Since(started).Milliseconds())
		return out
	}
	epsCount := 0
	needsResolve := false
	for _, e := range data.Episodes {
		if e.URL != "" || e.Resolve != "" {
			epsCount++
			if e.URL == "" && e.Resolve != "" {
				needsResolve = true
			}
		}
	}
	out["detail"] = "ok"
	out["episodes"] = epsCount
	out["playable"] = epsCount > 0
	out["needs_resolve"] = needsResolve
	out["ok"] = epsCount > 0
	out["ms"] = int(time.Since(started).Milliseconds())
	return out
}

// GetDramaDiagnostics mirrors GET /api/drama-sources/diagnostics.
func (s *Service) GetDramaDiagnostics(ctx context.Context, probe bool, nowSec float64) (map[string]any, error) {
	cfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
	report := make([]map[string]any, 0, len(cfg.Services))
	for _, svc := range cfg.Services {
		pctx, cancel := context.WithTimeout(ctx, dramaProbeTimeout*3)
		items, err := dramaProviders(pctx, svc.Base, probe, svc.Token)
		cancel()
		online := err == nil
		errStr := ""
		if err != nil {
			items = nil
			errStr = err.Error()
			if errStr == "" {
				errStr = "这台服务连不上"
			}
		}
		var nets map[string]map[string]any
		var extras []map[string]any
		if online {
			nets = dramaDiagnosticsSnap(ctx, svc.Base, false, svc.Token)
			if probe {
				extras = make([]map[string]any, len(items))
				sem := make(chan struct{}, 4)
				var wg sync.WaitGroup
				for i, p := range items {
					wg.Add(1)
					go func(idx int, prov map[string]any) {
						defer wg.Done()
						sem <- struct{}{}
						defer func() { <-sem }()
						extras[idx] = s.dramaDiagnoseOne(ctx, svc.Base, prov, nowSec)
					}(i, p)
				}
				wg.Wait()
			}
		}
		rows := make([]map[string]any, 0, len(items))
		for i, item := range items {
			pid := stringOrEmpty(item["id"])
			catCount := 0
			if cats, ok := item["categories"].([]map[string]any); ok {
				catCount = len(cats)
			}
			netMap := map[string]any{}
			if nm, ok := nets[pid]; ok && nm != nil {
				netMap = nm
			}
			row := map[string]any{
				"id":         pid,
				"title":      item["title"],
				"version":    item["version"],
				"caps":       item["caps"],
				"categories": catCount,
				"health":     dramaHealthOf(svc.Base, pid),
				"net":        netMap,
			}
			if i < len(extras) {
				for k, v := range extras[i] {
					row[k] = v
				}
			}
			rows = append(rows, row)
		}
		report = append(report, map[string]any{
			"id":        svc.ID,
			"name":      svc.Name,
			"base":      svc.Base,
			"online":    online,
			"error":     errStr,
			"providers": rows,
		})
	}
	return map[string]any{"services": report}, nil
}

// CheckDramaSource mirrors GET /api/drama-check/{sid}/{provider}.
func (s *Service) CheckDramaSource(ctx context.Context, sid, provider string, nowSec float64) (map[string]any, error) {
	svc, proxyURL, _, err := s.dramaRoute(ctx, sid, provider)
	if err != nil {
		return nil, err
	}
	line := "直连"
	if proxyURL != "" {
		line = "代理"
	}
	report := map[string]any{"线路": line}
	cctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()

	stage := "服务连接"
	func() {
		if _, err := dramaProviders(cctx, svc.Base, true, svc.Token); err != nil {
			report[stage] = "请求失败"
			return
		}
		report[stage] = "通过"

		stage = "片单"
		listing, err := s.dramaListItemsInternal(cctx, svc.Base, provider, "", 1, "", "", true, svc.Token, false, "", nowSec)
		if err != nil {
			report[stage] = "请求失败"
			return
		}
		items, _ := listing["items"].([]map[string]any)
		report[stage] = fmt.Sprintf("%d 条", len(items))
		if len(items) == 0 {
			return
		}
		row := items[0]
		posterURL := stringOrEmpty(row["poster"])
		report["封面（服务端）"] = "无封面"
		if posterURL != "" {
			u := posterURL
			if strings.HasPrefix(u, "/api/drama-cover?") {
				_, tVal, _ := strings.Cut(u, "t=")
				if info, verr := s.VerifyWatchToken(PurposeCapyCover, tVal, nowSec); verr == nil {
					u = stringOrEmpty(info["u"])
				} else {
					report["封面（服务端）"] = "请求失败"
					u = ""
				}
			}
			if u != "" {
				ch, _ := row["cover_headers"].(map[string]string)
				resp, oerr := dramaOpenMedia(cctx, u, proxyURL, svc.Base, "", ch, 5*time.Second)
				if oerr != nil {
					report["封面（服务端）"] = "请求失败"
				} else {
					ct := resp.Header.Get("Content-Type")
					if resp.StatusCode < 400 && strings.HasPrefix(ct, "image/") {
						report["封面（服务端）"] = "通过"
					} else {
						report["封面（服务端）"] = fmt.Sprintf("HTTP %d，非图片", resp.StatusCode)
					}
					_ = resp.Body.Close()
				}
			}
		}

		stage = "详情"
		data, err := dramaDetailInternal(cctx, svc.Base, provider, stringOrEmpty(row["id"]), svc.Token)
		if err != nil {
			report[stage] = "请求失败"
			return
		}
		report[stage] = fmt.Sprintf("%d 集", len(data.Episodes))
		if data.Episodes[0].Resolve != "" {
			report["解析方式"] = "二次解析优先"
		} else {
			report["解析方式"] = "直接地址"
		}

		stage = "播放探测"
		playURL, isHLS, err := dramaSelectStream(cctx, svc.Base, provider, stringOrEmpty(row["id"]), data.Episodes[0].N, svc.Token, proxyURL, false, "")
		if err != nil {
			report[stage] = "请求失败"
			return
		}
		if isHLS {
			report[stage] = "HLS"
		} else {
			report[stage] = "直连媒体流"
			return
		}

		referer := ""
		for depth := 0; depth < 5; depth++ {
			if depth == 0 {
				stage = "主列表"
			} else {
				stage = fmt.Sprintf("子列表或首片 %d", depth)
			}
			hdrs := map[string]string{}
			if referer != "" {
				hdrs["Referer"] = referer
			}
			resp, oerr := dramaOpenMedia(cctx, playURL, proxyURL, svc.Base, svc.Token, hdrs, 12*time.Second)
			if oerr != nil {
				report[stage] = "请求失败"
				return
			}
			if resp.StatusCode >= 400 {
				report[stage] = fmt.Sprintf("HTTP %d", resp.StatusCode)
				_ = resp.Body.Close()
				return
			}
			head := make([]byte, 1024)
			n, _ := io.ReadFull(resp.Body, head)
			head = head[:n]
			trimmed := bytes.TrimLeft(head, "\xef\xbb\xbf \r\n\t")
			if !bytes.HasPrefix(trimmed, []byte("#EXTM3U")) {
				_ = resp.Body.Close()
				if depth > 0 && len(head) > 0 && len(trimmed) > 0 && trimmed[0] != '<' && trimmed[0] != '{' {
					report[stage] = "首片有数据"
				} else {
					report[stage] = "内容异常"
				}
				return
			}
			rest, rerr := dramaReadLimited(resp.Body, dramaMaxPlaylist)
			finalURL := respFinalURL(resp, playURL)
			_ = resp.Body.Close()
			if rerr != nil {
				report[stage] = "请求失败"
				return
			}
			text := strings.TrimPrefix(string(append(head, rest...)), "\xef\xbb\xbf")
			nextPath := ""
			for _, ln := range strings.Split(text, "\n") {
				sLn := strings.TrimSpace(ln)
				if sLn != "" && !strings.HasPrefix(sLn, "#") {
					nextPath = sLn
					break
				}
			}
			if nextPath == "" {
				report[stage] = "空列表"
				return
			}
			report[stage] = "列表通过"
			referer = dramaOrigin(finalURL)
			fu, _ := url.Parse(finalURL)
			nu, _ := fu.Parse(nextPath)
			playURL = nu.String()
		}
		report["首片"] = "超出诊断层数"
	}()
	if cctx.Err() == context.DeadlineExceeded {
		report["诊断"] = "超时"
	}
	return map[string]any{"stages": report}, nil
}
