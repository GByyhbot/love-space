package service

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	hppDefaultManifestURL = "https://raw.githubusercontent.com/poisonhs/HGhub-Plugin/main/manifest/manifest.json"
	hppDefaultSubID       = "hghub-default"
	hppDefaultSubName     = "HGhub-Plugin"

	hppStreamTTL        = 6 * 3600
	hppPartTTL          = 6 * 3600
	hppMaxFetchBytes    = 8 * 1024 * 1024
	hppMaxPlaylistBytes = 2 * 1024 * 1024
	hppHTTPCacheMax     = 64
	hppCookieJarsMax    = 32
)

type hppHTTPCacheEntry struct {
	Exp      float64
	StaleExp float64
	Resp     map[string]any
}

type hppCookieItem struct {
	Value string
	Path  string
	Exp   float64
	HasExp bool
}

var (
	hppURIAttrRe = regexp.MustCompile(`URI="([^"]+)"`)

	hppMu         sync.Mutex
	hppHTTPCache  = map[string]hppHTTPCacheEntry{}
	hppCookieJars = map[string]map[string]hppCookieItem{}
	hppHealthMap  = map[string]dramaHealthEntry{}
	hppSem        = make(chan struct{}, 4)

	hppRunnerCmdMu sync.RWMutex
	hppRunnerCmdFn func() ([]string, error)
)

// SetHPPRunnerCmd overrides the sandbox command used to execute hpp_runner.mjs (for tests).
func SetHPPRunnerCmd(fn func() ([]string, error)) func() {
	hppRunnerCmdMu.Lock()
	prev := hppRunnerCmdFn
	hppRunnerCmdFn = fn
	hppRunnerCmdMu.Unlock()
	return func() {
		hppRunnerCmdMu.Lock()
		hppRunnerCmdFn = prev
		hppRunnerCmdMu.Unlock()
	}
}

// ResetHPPCaches clears in-memory HPP caches, cookie jars, and health state (for tests).
func ResetHPPCaches() {
	hppMu.Lock()
	defer hppMu.Unlock()
	hppHTTPCache = map[string]hppHTTPCacheEntry{}
	hppCookieJars = map[string]map[string]hppCookieItem{}
	hppHealthMap = map[string]dramaHealthEntry{}
}

func (s *Service) hppPluginsDir() (string, error) {
	d := filepath.Join(s.cfg.DataDir, "watch-plugins")
	if err := os.MkdirAll(d, 0o755); err != nil {
		return "", err
	}
	return d, nil
}

func (s *Service) hppPluginFilePath(pluginID string) (string, error) {
	if !watchHPPPluginIDRe.MatchString(pluginID) || strings.Contains(pluginID, "..") {
		return "", &DomainError{Status: 400, Detail: "插件 ID 不合法"}
	}
	dir, err := s.hppPluginsDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, pluginID+".js"), nil
}

func (s *Service) hppRunnerCmd() ([]string, error) {
	hppRunnerCmdMu.RLock()
	custom := hppRunnerCmdFn
	hppRunnerCmdMu.RUnlock()
	if custom != nil {
		return custom()
	}
	denoBin, err := exec.LookPath("deno")
	if err != nil {
		return nil, &DomainError{Status: 503, Detail: "服务端缺少 Deno，无法安全运行插件"}
	}
	runner := strings.TrimSpace(os.Getenv("HPP_RUNNER_PATH"))
	if runner == "" {
		for _, cand := range []string{
			filepath.Join("app", "hpp_runner.mjs"),
			filepath.Join(s.cfg.DataDir, "..", "app", "hpp_runner.mjs"),
			"hpp_runner.mjs",
		} {
			if _, statErr := os.Stat(cand); statErr == nil {
				runner = cand
				break
			}
		}
	}
	if runner == "" {
		return nil, &DomainError{Status: 503, Detail: "服务端缺少 hpp_runner.mjs，无法安全运行插件"}
	}
	return []string{
		denoBin, "run", "--no-prompt", "--no-npm", "--no-config",
		"--no-lock", "--cached-only", "--no-remote",
		"--v8-flags=--max-old-space-size=128", runner,
	}, nil
}

func hppRunnerEnv() []string {
	env := []string{
		"DENO_DIR=" + filepath.Join(os.TempDir(), "love-hpp"),
		"DENO_NO_UPDATE_CHECK=1",
		"NO_COLOR=1",
	}
	for _, k := range []string{"PATH", "SYSTEMROOT", "WINDIR", "TEMP", "TMP"} {
		if v := os.Getenv(k); v != "" {
			env = append(env, k+"="+v)
		}
	}
	return env
}

func hppNoteHealth(pluginID string, ok bool, errMsg string, started time.Time) {
	msg := ""
	if !ok {
		msg = truncStr(errMsg, 160)
	}
	ms := 0
	if !started.IsZero() {
		ms = int(time.Since(started).Milliseconds())
	}
	hppMu.Lock()
	hppHealthMap[pluginID] = dramaHealthEntry{OK: ok, Error: msg, At: time.Now().Unix(), MS: ms}
	hppMu.Unlock()
}

func hppHealthOf(pluginID string) map[string]any {
	hppMu.Lock()
	h, ok := hppHealthMap[pluginID]
	hppMu.Unlock()
	if !ok {
		return map[string]any{}
	}
	return map[string]any{"ok": h.OK, "error": h.Error, "at": h.At, "ms": h.MS}
}

func hppShortHex(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// ── Config & Subscription Management ──

func defaultHPPConfig() map[string]any {
	return map[string]any{
		"subscriptions": []any{
			map[string]any{
				"id":         hppDefaultSubID,
				"name":       hppDefaultSubName,
				"url":        hppDefaultManifestURL,
				"updated_at": 0,
				"error":      "",
			},
		},
		"plugins": map[string]any{},
	}
}

// LoadHPPConfig mirrors app/hpp_host.py:load_hpp_config.
func (s *Service) LoadHPPConfig(ctx context.Context) map[string]any {
	raw := s.loadSettingMap(ctx, WatchHPPSettingKey)
	if raw == nil {
		cfg := defaultHPPConfig()
		_ = s.SaveHPPConfig(ctx, cfg)
		return cfg
	}
	subs, ok := raw["subscriptions"].([]any)
	if !ok {
		subs = []any{}
	}
	plugins, ok := raw["plugins"].(map[string]any)
	if !ok {
		plugins = map[string]any{}
	}
	return map[string]any{"subscriptions": subs, "plugins": plugins}
}

// SaveHPPConfig mirrors app/hpp_host.py:save_hpp_config.
func (s *Service) SaveHPPConfig(ctx context.Context, cfg map[string]any) error {
	enc, err := json.Marshal(cfg)
	if err != nil {
		return err
	}
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, err := conn.ExecContext(ctx,
			"INSERT INTO settings(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
			WatchHPPSettingKey, string(enc),
		)
		return err
	})
}

// HPPCatalogPayload mirrors app/hpp_host.py:hpp_catalog_payload.
func (s *Service) HPPCatalogPayload(ctx context.Context) map[string]any {
	hppCfg := s.LoadHPPConfig(ctx)
	proxyCfg := s.LoadWatchProxyConfig(ctx)
	pluginsMap, _ := hppCfg["plugins"].(map[string]any)
	type pair struct {
		pid  string
		name string
		info map[string]any
	}
	list := make([]pair, 0, len(pluginsMap))
	for pid, raw := range pluginsMap {
		info, _ := raw.(map[string]any)
		if info == nil {
			info = map[string]any{}
		}
		name := stringOrEmpty(info["name"])
		if name == "" {
			name = pid
		}
		list = append(list, pair{pid: pid, name: name, info: info})
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].name < list[j].name
	})
	pluginsOut := make([]map[string]any, 0, len(list))
	for _, it := range list {
		_, resolvedProxy, cfgMode := EffectiveWatchProxyDecision(proxyCfg, it.pid, "")
		enabled := true
		if ev, has := it.info["enabled"]; has {
			enabled = toBoolAny(ev)
		}
		caps := it.info["caps"]
		if caps == nil {
			caps = []any{}
		}
		upd := int64(toFloatAny(it.info["updated_at"]))
		pluginsOut = append(pluginsOut, map[string]any{
			"id":              it.pid,
			"name":            it.name,
			"version":         stringOrEmpty(it.info["version"]),
			"description":     stringOrEmpty(it.info["description"]),
			"sub_id":          stringOrEmpty(it.info["sub_id"]),
			"enabled":         enabled,
			"mature":          toBoolAny(it.info["mature"]),
			"caps":            caps,
			"proxy_mode":      cfgMode,
			"resolved_proxy":  resolvedProxy,
			"vpn_recommended": IsVPNRecommended(it.pid, ""),
			"health":          hppHealthOf(it.pid),
			"updated_at":      upd,
		})
	}
	subs, _ := hppCfg["subscriptions"].([]any)
	if subs == nil {
		subs = []any{}
	}
	return map[string]any{
		"subscriptions": subs,
		"plugins":       pluginsOut,
	}
}

// HPPServerCatalog mirrors GET /api/watch/hpp/catalog.
func (s *Service) HPPServerCatalog(ctx context.Context) map[string]any {
	full := s.HPPCatalogPayload(ctx)
	rawPlugins, _ := full["plugins"].([]map[string]any)
	out := make([]map[string]any, 0, len(rawPlugins))
	for _, p := range rawPlugins {
		if !toBoolAny(p["enabled"]) {
			continue
		}
		row := map[string]any{}
		for _, k := range []string{"id", "name", "version", "description", "mature", "caps"} {
			if v, has := p[k]; has {
				row[k] = v
			}
		}
		out = append(out, row)
	}
	return map[string]any{"plugins": out}
}

// AddHPPSubscription mirrors app/hpp_host.py:add_subscription.
func (s *Service) AddHPPSubscription(ctx context.Context, rawURL, name string) (map[string]any, error) {
	cleanURL, err := AssertWatchPublicURL(rawURL)
	if err != nil {
		return nil, err
	}
	hppCfg := s.LoadHPPConfig(ctx)
	subs, _ := hppCfg["subscriptions"].([]any)
	for _, subAny := range subs {
		if sm, ok := subAny.(map[string]any); ok && stringOrEmpty(sm["url"]) == cleanURL {
			return sm, nil
		}
	}
	subName := truncStr(strings.TrimSpace(name), 60)
	if subName == "" {
		if pu, err := url.Parse(cleanURL); err == nil && pu.Hostname() != "" {
			subName = pu.Hostname()
		} else {
			subName = "自定义源"
		}
	}
	entry := map[string]any{
		"id":         "sub-" + hppShortHex(4),
		"name":       subName,
		"url":        cleanURL,
		"updated_at": 0,
		"error":      "",
	}
	subs = append(subs, entry)
	hppCfg["subscriptions"] = subs
	if err := s.SaveHPPConfig(ctx, hppCfg); err != nil {
		return nil, err
	}
	return entry, nil
}

// RemoveHPPSubscription mirrors app/hpp_host.py:remove_subscription.
func (s *Service) RemoveHPPSubscription(ctx context.Context, subID string) error {
	if subID == hppDefaultSubID {
		return &DomainError{Status: 400, Detail: "默认 HGhub-Plugin 订阅源不可删除"}
	}
	hppCfg := s.LoadHPPConfig(ctx)
	subs, _ := hppCfg["subscriptions"].([]any)
	kept := make([]any, 0, len(subs))
	for _, subAny := range subs {
		if sm, ok := subAny.(map[string]any); ok && stringOrEmpty(sm["id"]) == subID {
			continue
		}
		kept = append(kept, subAny)
	}
	if len(kept) == len(subs) {
		return &DomainError{Status: 404, Detail: "订阅源不存在"}
	}
	hppCfg["subscriptions"] = kept
	plugins, _ := hppCfg["plugins"].(map[string]any)
	for pid, pAny := range plugins {
		if pm, ok := pAny.(map[string]any); ok && stringOrEmpty(pm["sub_id"]) == subID {
			delete(plugins, pid)
			if fp, err := s.hppPluginFilePath(pid); err == nil {
				_ = os.Remove(fp)
			}
		}
	}
	hppCfg["plugins"] = plugins
	return s.SaveHPPConfig(ctx, hppCfg)
}

// UpdateHPPPluginConfig mirrors app/hpp_host.py:update_plugin_config.
func (s *Service) UpdateHPPPluginConfig(ctx context.Context, pluginID string, enabled *bool, proxyMode *string) (map[string]any, error) {
	hppCfg := s.LoadHPPConfig(ctx)
	plugins, _ := hppCfg["plugins"].(map[string]any)
	pinfo, ok := plugins[pluginID].(map[string]any)
	if !ok || pinfo == nil {
		return nil, &DomainError{Status: 404, Detail: "插件不存在"}
	}
	if enabled != nil {
		pinfo["enabled"] = *enabled
		plugins[pluginID] = pinfo
		hppCfg["plugins"] = plugins
		if err := s.SaveHPPConfig(ctx, hppCfg); err != nil {
			return nil, err
		}
	}
	if proxyMode != nil {
		if _, err := s.SaveWatchProxyConfig(ctx, map[string]any{
			"plugin_proxy": map[string]any{pluginID: *proxyMode},
		}); err != nil {
			return nil, err
		}
	}
	return pinfo, nil
}

// ── Sandbox Runner & JSON-RPC Bridge ──

func (s *Service) hppRunMeta(ctx context.Context, code string) (map[string]any, error) {
	cmdArgs, err := s.hppRunnerCmd()
	if err != nil {
		return nil, err
	}
	select {
	case hppSem <- struct{}{}:
		defer func() { <-hppSem }()
	case <-ctx.Done():
		return nil, &DomainError{Status: 504, Detail: "插件元数据解析超时"}
	}

	tctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(tctx, cmdArgs[0], cmdArgs[1:]...)
	cmd.Env = hppRunnerEnv()
	payload, _ := json.Marshal(map[string]any{"cmd": "meta", "code": code})
	cmd.Stdin = bytes.NewReader(append(payload, '\n'))
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err = cmd.Run()
	if tctx.Err() == context.DeadlineExceeded {
		return nil, &DomainError{Status: 504, Detail: "插件元数据解析超时"}
	}
	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	if len(lines) == 0 || strings.TrimSpace(lines[len(lines)-1]) == "" {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" && err != nil {
			msg = err.Error()
		}
		if msg == "" {
			msg = "插件元数据解析失败"
		}
		return nil, &DomainError{Status: 502, Detail: msg}
	}
	var res map[string]any
	if json.Unmarshal([]byte(lines[len(lines)-1]), &res) != nil || res == nil {
		return nil, &DomainError{Status: 502, Detail: "插件元数据输出异常"}
	}
	if !toBoolAny(res["ok"]) {
		errObj := asMap(res["error"])
		msg := stringOrEmpty(errObj["message"])
		if msg == "" {
			msg = "插件格式不符合 HPP 1.0"
		}
		return nil, &DomainError{Status: 422, Detail: msg}
	}
	if rMap, ok := res["result"].(map[string]any); ok {
		return rMap, nil
	}
	return map[string]any{}, nil
}

func hppCookiesFor(pluginID, rawURL string) string {
	pu, err := url.Parse(rawURL)
	if err != nil {
		return ""
	}
	host := strings.ToLower(pu.Hostname())
	path := pu.Path
	if path == "" {
		path = "/"
	}
	now := dramaNowFloat()
	hppMu.Lock()
	defer hppMu.Unlock()
	jar := hppCookieJars[pluginID]
	if len(jar) == 0 {
		return ""
	}
	var pairs []string
	for k, item := range jar {
		if item.HasExp && item.Exp < now {
			delete(jar, k)
			continue
		}
		dom, name, _ := strings.Cut(k, "\x00")
		if (host == dom || strings.HasSuffix(host, "."+dom)) && strings.HasPrefix(path, item.Path) {
			pairs = append(pairs, name+"="+item.Value)
		}
	}
	return strings.Join(pairs, "; ")
}

func hppStoreSetCookies(pluginID, rawURL string, hdrs http.Header) []string {
	rawList := hdrs.Values("Set-Cookie")
	if len(rawList) == 0 {
		return []string{}
	}
	pu, err := url.Parse(rawURL)
	if err != nil {
		return rawList
	}
	host := strings.ToLower(pu.Hostname())
	now := dramaNowFloat()
	hppMu.Lock()
	defer hppMu.Unlock()
	jar, exists := hppCookieJars[pluginID]
	if !exists {
		if len(hppCookieJars) >= hppCookieJarsMax {
			for k := range hppCookieJars {
				delete(hppCookieJars, k)
				break
			}
		}
		jar = map[string]hppCookieItem{}
		hppCookieJars[pluginID] = jar
	}
	for _, line := range rawList {
		parts := strings.Split(line, ";")
		if len(parts) == 0 {
			continue
		}
		first := strings.TrimSpace(parts[0])
		name, val, ok := strings.Cut(first, "=")
		if !ok {
			continue
		}
		dom, cpath := host, "/"
		hasExp := false
		var exp float64
		for _, attr := range parts[1:] {
			ak, av, _ := strings.Cut(strings.TrimSpace(attr), "=")
			switch strings.ToLower(strings.TrimSpace(ak)) {
			case "domain":
				if v := strings.TrimLeft(strings.ToLower(strings.TrimSpace(av)), "."); v != "" {
					dom = v
				}
			case "path":
				if v := strings.TrimSpace(av); v != "" {
					cpath = v
				}
			case "max-age":
				var sec float64
				if _, err := fmt.Sscanf(strings.TrimSpace(av), "%f", &sec); err == nil {
					hasExp = true
					exp = now + sec
				}
			}
		}
		jar[dom+"\x00"+strings.TrimSpace(name)] = hppCookieItem{Value: strings.TrimSpace(val), Path: cpath, Exp: exp, HasExp: hasExp}
	}
	return rawList
}

func hppHandleHTTPFetch(ctx context.Context, pluginID string, meta map[string]any, proxyURL string, reqMap map[string]any) (map[string]any, error) {
	rawURL, err := AssertWatchPublicURL(stringOrEmpty(reqMap["url"]))
	if err != nil {
		return nil, err
	}
	if qm, ok := reqMap["query"].(map[string]any); ok && len(qm) > 0 {
		pu, perr := url.Parse(rawURL)
		if perr == nil {
			q := pu.Query()
			for k, v := range qm {
				if v != nil {
					q.Add(k, fmt.Sprint(v))
				}
			}
			pu.RawQuery = q.Encode()
			rawURL = pu.String()
		}
	}
	method := strings.ToUpper(stringOrEmpty(reqMap["method"]))
	if method == "" {
		method = http.MethodGet
	}
	switch method {
	case "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE":
	default:
		return nil, &DomainError{Status: 400, Detail: fmt.Sprintf("不支持的 HTTP 方法 %s", method)}
	}
	headers := map[string]string{"User-Agent": DefaultWatchUA}
	if dh, ok := meta["defaultHeaders"].(map[string]any); ok {
		for k, v := range dh {
			if v != nil {
				headers[k] = fmt.Sprint(v)
			}
		}
	}
	if rh, ok := reqMap["headers"].(map[string]any); ok {
		for k, v := range rh {
			if v != nil {
				headers[k] = fmt.Sprint(v)
			}
		}
	}
	credentials := stringOrEmpty(reqMap["credentials"])
	if credentials == "" {
		credentials = "include"
	}
	if credentials != "omit" {
		hasCookie := false
		for k := range headers {
			if strings.EqualFold(k, "cookie") {
				hasCookie = true
				break
			}
		}
		if !hasCookie {
			if ck := hppCookiesFor(pluginID, rawURL); ck != "" {
				headers["Cookie"] = ck
			}
		}
	}

	cacheCfg := asMap(reqMap["cache"])
	ttlSec := toFloatAny(cacheCfg["ttlSec"])
	staleSec := toFloatAny(cacheCfg["staleIfErrorSec"])
	respType := stringOrEmpty(reqMap["responseType"])
	if respType == "" {
		respType = "text"
	}
	cacheKey := fmt.Sprintf("%s\x00%s\x00%s\x00%s\x00%s", pluginID, method, rawURL, respType, proxyURL)
	now := dramaNowFloat()
	if (method == "GET" || method == "HEAD") && ttlSec > 0 {
		hppMu.Lock()
		hit, ok := hppHTTPCache[cacheKey]
		hppMu.Unlock()
		if ok && hit.Exp > now {
			cp := make(map[string]any, len(hit.Resp))
			for k, v := range hit.Resp {
				cp[k] = v
			}
			cp["fromCache"] = true
			return cp, nil
		}
	}

	var bodyBytes []byte
	if method != "GET" && method != "HEAD" {
		if b64 := stringOrEmpty(reqMap["body_b64"]); b64 != "" {
			bodyBytes, _ = base64.StdEncoding.DecodeString(b64)
		} else if bm, ok := reqMap["body"].(map[string]any); ok {
			if jVal, has := bm["json"]; has {
				bodyBytes, _ = json.Marshal(jVal)
				hasCT := false
				for k := range headers {
					if strings.EqualFold(k, "content-type") {
						hasCT = true
						break
					}
				}
				if !hasCT {
					headers["Content-Type"] = "application/json"
				}
			} else if fMap, has := bm["form"].(map[string]any); has {
				vals := url.Values{}
				for k, v := range fMap {
					vals.Set(k, fmt.Sprint(v))
				}
				bodyBytes = []byte(vals.Encode())
				hasCT := false
				for k := range headers {
					if strings.EqualFold(k, "content-type") {
						hasCT = true
						break
					}
				}
				if !hasCT {
					headers["Content-Type"] = "application/x-www-form-urlencoded"
				}
			}
		} else if reqMap["body"] != nil {
			bodyBytes = []byte(fmt.Sprint(reqMap["body"]))
		}
	}

	timeoutMs := int(toFloatAny(reqMap["timeoutMs"]))
	if timeoutMs <= 0 {
		timeoutMs = 15000
	}
	if timeoutMs < 1000 {
		timeoutMs = 1000
	}
	if timeoutMs > 30000 {
		timeoutMs = 30000
	}
	follow := stringOrEmpty(reqMap["redirect"]) != "manual" && method != "POST" && method != "PUT" && method != "PATCH" && method != "DELETE"
	maxBytes := int64(toFloatAny(reqMap["maxBytes"]))
	if maxBytes <= 0 {
		maxBytes = 2 * 1024 * 1024
	}
	if maxBytes < 1024 {
		maxBytes = 1024
	}
	if maxBytes > hppMaxFetchBytes {
		maxBytes = hppMaxFetchBytes
	}
	retries := int(toFloatAny(reqMap["retry"]))
	if retries < 0 {
		retries = 0
	}
	if retries > 2 {
		retries = 2
	}

	var resp *http.Response
	var rawResp []byte
	var lastErr error
	for attempt := 0; attempt <= retries; attempt++ {
		client, cerr := watchHTTPClient(proxyURL, time.Duration(timeoutMs)*time.Millisecond, follow)
		if cerr != nil {
			lastErr = cerr
			break
		}
		if !follow {
			client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
				return http.ErrUseLastResponse
			}
		}
		var br io.Reader
		if bodyBytes != nil {
			br = bytes.NewReader(bodyBytes)
		}
		req, rerr := http.NewRequestWithContext(ctx, method, rawURL, br)
		if rerr != nil {
			lastErr = &DomainError{Status: 502, Detail: "网络请求失败"}
			break
		}
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		r, derr := client.Do(req)
		if derr != nil {
			if ctx.Err() == context.DeadlineExceeded {
				lastErr = &DomainError{Status: 504, Detail: "请求超时: " + derr.Error()}
			} else {
				lastErr = &DomainError{Status: 502, Detail: "网络请求失败: " + derr.Error()}
			}
			if attempt < retries {
				time.Sleep(time.Duration(250*(attempt+1)) * time.Millisecond)
			}
			continue
		}
		data, readErr := io.ReadAll(io.LimitReader(r.Body, maxBytes+1))
		_ = r.Body.Close()
		if readErr != nil {
			lastErr = &DomainError{Status: 502, Detail: "网络请求失败: " + readErr.Error()}
			continue
		}
		if int64(len(data)) > maxBytes {
			return nil, &DomainError{Status: 502, Detail: "上游响应体超出大小上限"}
		}
		resp = r
		rawResp = data
		break
	}
	if resp == nil {
		if staleSec > 0 {
			hppMu.Lock()
			hit, ok := hppHTTPCache[cacheKey]
			hppMu.Unlock()
			if ok && hit.StaleExp > now {
				cp := make(map[string]any, len(hit.Resp))
				for k, v := range hit.Resp {
					cp[k] = v
				}
				cp["fromCache"] = true
				return cp, nil
			}
		}
		if lastErr == nil {
			lastErr = &DomainError{Status: 502, Detail: "网络请求失败"}
		}
		return nil, lastErr
	}

	finalURL := respFinalURL(resp, rawURL)
	setCookies := []string{}
	if credentials != "omit" {
		setCookies = hppStoreSetCookies(pluginID, finalURL, resp.Header)
	}
	respHdrs := map[string]string{}
	for k, vals := range resp.Header {
		if len(vals) > 0 {
			respHdrs[strings.ToLower(k)] = strings.Join(vals, ", ")
		}
	}
	out := map[string]any{
		"status":     resp.StatusCode,
		"ok":         resp.StatusCode >= 200 && resp.StatusCode < 300,
		"url":        finalURL,
		"headers":    respHdrs,
		"setCookies": setCookies,
		"fromCache":  false,
	}
	if respType == "bytes" {
		out["data_b64"] = base64.StdEncoding.EncodeToString(rawResp)
	} else {
		text := string(rawResp)
		if respType == "json" {
			var parsed any
			if err := json.Unmarshal([]byte(text), &parsed); err != nil {
				return nil, &DomainError{Status: 502, Detail: "上游返回不是合法 JSON: " + err.Error()}
			}
			out["data"] = parsed
		} else {
			out["data"] = text
		}
	}
	if (method == "GET" || method == "HEAD") && ttlSec > 0 && toBoolAny(out["ok"]) && len(setCookies) == 0 {
		hppMu.Lock()
		if _, exists := hppHTTPCache[cacheKey]; !exists && len(hppHTTPCache) >= hppHTTPCacheMax {
			for k := range hppHTTPCache {
				delete(hppHTTPCache, k)
				break
			}
		}
		hppHTTPCache[cacheKey] = hppHTTPCacheEntry{Exp: now + ttlSec, StaleExp: now + ttlSec + staleSec, Resp: out}
		hppMu.Unlock()
	}
	return out, nil
}

func (s *Service) hppStorageOp(ctx context.Context, pluginID, op, key string, value any, ttlSec float64) any {
	now := dramaNowFloat()
	switch op {
	case "get":
		var valStr string
		var exp sql.NullFloat64
		err := s.store.MainDB().QueryRowContext(ctx,
			"SELECT value, expires_at FROM watch_plugin_kv WHERE plugin_id=? AND key=?",
			pluginID, key,
		).Scan(&valStr, &exp)
		if err != nil {
			return nil
		}
		if exp.Valid && exp.Float64 < now {
			_ = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
				_, _ = conn.ExecContext(ctx, "DELETE FROM watch_plugin_kv WHERE plugin_id=? AND key=?", pluginID, key)
				return nil
			})
			return nil
		}
		var decoded any
		if json.Unmarshal([]byte(valStr), &decoded) != nil {
			return nil
		}
		return decoded
	case "set":
		enc, _ := json.Marshal(value)
		var exp any
		if ttlSec > 0 {
			exp = now + ttlSec
		}
		err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			_, err := conn.ExecContext(ctx,
				"INSERT INTO watch_plugin_kv(plugin_id, key, value, expires_at) VALUES (?,?,?,?) "+
					"ON CONFLICT(plugin_id, key) DO UPDATE SET value=excluded.value, expires_at=excluded.expires_at",
				pluginID, key, string(enc), exp,
			)
			return err
		})
		return err == nil
	case "delete":
		err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			_, err := conn.ExecContext(ctx, "DELETE FROM watch_plugin_kv WHERE plugin_id=? AND key=?", pluginID, key)
			return err
		})
		return err == nil
	}
	return nil
}

func hppRPCErrorStatus(code string) int {
	switch code {
	case "INVALID_ARGUMENT", "UNSUPPORTED":
		return 400
	case "NOT_FOUND":
		return 404
	case "TIMEOUT":
		return 504
	case "AUTH_REQUIRED", "AUTH_INVALID":
		return 401
	case "RATE_LIMITED":
		return 429
	case "CONTENT_LOCKED":
		return 422
	default:
		return 502
	}
}

func (s *Service) hppCallPlugin(ctx context.Context, pluginID, method string, params map[string]any, requireEnabled bool, timeout time.Duration) (any, error) {
	if timeout <= 0 {
		timeout = 25 * time.Second
	}
	hppCfg := s.LoadHPPConfig(ctx)
	plugins, _ := hppCfg["plugins"].(map[string]any)
	pinfo, ok := plugins[pluginID].(map[string]any)
	if !ok || pinfo == nil {
		return nil, &DomainError{Status: 404, Detail: "插件不存在：" + pluginID}
	}
	enabled := true
	if ev, has := pinfo["enabled"]; has {
		enabled = toBoolAny(ev)
	}
	if requireEnabled && !enabled {
		name := stringOrEmpty(pinfo["name"])
		if name == "" {
			name = pluginID
		}
		return nil, &DomainError{Status: 403, Detail: fmt.Sprintf("插件「%s」已停用", name)}
	}
	codePath, err := s.hppPluginFilePath(pluginID)
	if err != nil {
		return nil, err
	}
	codeBytes, err := os.ReadFile(codePath)
	if err != nil {
		return nil, &DomainError{Status: 404, Detail: "插件文件尚未下载，请先同步订阅"}
	}
	cmdArgs, err := s.hppRunnerCmd()
	if err != nil {
		return nil, err
	}
	proxyCfg := s.LoadWatchProxyConfig(ctx)
	proxyURL, _, _ := EffectiveWatchProxyDecision(proxyCfg, pluginID, "")
	meta := asMap(pinfo["meta"])
	if meta == nil {
		dh := pinfo["default_headers"]
		if dh == nil {
			dh = map[string]any{}
		}
		meta = map[string]any{"defaultHeaders": dh}
	}
	userSettings := pinfo["user_settings"]
	if userSettings == nil {
		userSettings = map[string]any{}
	}
	if params == nil {
		params = map[string]any{}
	}

	started := time.Now()
	select {
	case hppSem <- struct{}{}:
		defer func() { <-hppSem }()
	case <-ctx.Done():
		return nil, &DomainError{Status: 504, Detail: "插件执行超时"}
	}

	tctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(tctx, cmdArgs[0], cmdArgs[1:]...)
	cmd.Env = hppRunnerEnv()
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return nil, &DomainError{Status: 502, Detail: err.Error()}
	}
	defer func() {
		_ = stdin.Close()
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		_ = cmd.Wait()
	}()

	initBytes, _ := json.Marshal(map[string]any{
		"cmd":       "call",
		"code":      string(codeBytes),
		"method":    method,
		"params":    params,
		"settings":  userSettings,
		"timeoutMs": int(timeout.Milliseconds()),
	})
	if _, err := stdin.Write(append(initBytes, '\n')); err != nil {
		return nil, &DomainError{Status: 502, Detail: "插件进程意外退出"}
	}

	reader := bufio.NewReaderSize(stdout, 4*1024*1024)
	for {
		line, rerr := reader.ReadBytes('\n')
		if rerr != nil {
			if tctx.Err() == context.DeadlineExceeded {
				hppNoteHealth(pluginID, false, "插件调用超时", started)
				return nil, &DomainError{Status: 504, Detail: "插件执行超时"}
			}
			if len(bytes.TrimSpace(line)) == 0 {
				msg := strings.TrimSpace(stderr.String())
				if msg == "" {
					msg = "插件进程意外退出"
				}
				hppNoteHealth(pluginID, false, msg, started)
				return nil, &DomainError{Status: 502, Detail: msg}
			}
		}
		var msg map[string]any
		if json.Unmarshal(line, &msg) != nil || msg == nil {
			continue
		}
		if toBoolAny(msg["done"]) {
			if toBoolAny(msg["ok"]) {
				hppNoteHealth(pluginID, true, "", started)
				return msg["result"], nil
			}
			errObj := asMap(msg["error"])
			codeStr := stringOrEmpty(errObj["code"])
			if codeStr == "" {
				codeStr = "UPSTREAM_ERROR"
			}
			eMsg := stringOrEmpty(errObj["message"])
			if eMsg == "" {
				eMsg = codeStr
			}
			hppNoteHealth(pluginID, false, eMsg, started)
			return nil, &DomainError{Status: hppRPCErrorStatus(codeStr), Detail: eMsg}
		}
		rpc := stringOrEmpty(msg["rpc"])
		rid := msg["id"]
		if rpc == "log" {
			continue
		}
		var respMsg map[string]any
		switch rpc {
		case "http.fetch":
			res, ferr := hppHandleHTTPFetch(tctx, pluginID, meta, proxyURL, asMap(msg["req"]))
			if ferr != nil {
				respMsg = map[string]any{"rpc_res": rid, "ok": false, "error": map[string]any{"code": "NETWORK", "message": ferr.Error()}}
			} else {
				respMsg = map[string]any{"rpc_res": rid, "ok": true, "result": res}
			}
		case "storage.get":
			respMsg = map[string]any{"rpc_res": rid, "ok": true, "result": s.hppStorageOp(tctx, pluginID, "get", stringOrEmpty(msg["key"]), nil, 0)}
		case "storage.set":
			respMsg = map[string]any{"rpc_res": rid, "ok": true, "result": s.hppStorageOp(tctx, pluginID, "set", stringOrEmpty(msg["key"]), msg["value"], toFloatAny(msg["ttlSec"]))}
		case "storage.delete":
			respMsg = map[string]any{"rpc_res": rid, "ok": true, "result": s.hppStorageOp(tctx, pluginID, "delete", stringOrEmpty(msg["key"]), nil, 0)}
		default:
			respMsg = map[string]any{"rpc_res": rid, "ok": false, "error": map[string]any{"code": "UNSUPPORTED", "message": "Unknown RPC " + rpc}}
		}
		rb, _ := json.Marshal(respMsg)
		if _, werr := stdin.Write(append(rb, '\n')); werr != nil {
			hppNoteHealth(pluginID, false, "插件管道写入失败", started)
			return nil, &DomainError{Status: 502, Detail: "插件进程意外退出"}
		}
	}
}

// ── Subscription Sync ──

// SyncHPPSubscription mirrors app/hpp_host.py:sync_subscription.
func (s *Service) SyncHPPSubscription(ctx context.Context, subID string) (map[string]any, error) {
	hppCfg := s.LoadHPPConfig(ctx)
	proxyCfg := s.LoadWatchProxyConfig(ctx)
	subProxy := ""
	if toBoolAny(proxyCfg["manifest_use_proxy"]) {
		subProxy = strings.TrimSpace(stringOrEmpty(proxyCfg["effective_proxy_url"]))
	}
	rawSubs, _ := hppCfg["subscriptions"].([]any)
	var targets []map[string]any
	for _, sa := range rawSubs {
		if sm, ok := sa.(map[string]any); ok {
			if subID == "" || stringOrEmpty(sm["id"]) == subID {
				cp := make(map[string]any, len(sm))
				for k, v := range sm {
					cp[k] = v
				}
				targets = append(targets, cp)
			}
		}
	}
	if len(targets) == 0 {
		return nil, &DomainError{Status: 404, Detail: "找不到对应的订阅源"}
	}

	pluginsMap := map[string]any{}
	if pm, ok := hppCfg["plugins"].(map[string]any); ok {
		for k, v := range pm {
			pluginsMap[k] = v
		}
	}
	var mapMu sync.Mutex
	syncedCount := 0
	var errorsList []string

	for _, sub := range targets {
		subURL := strings.TrimSpace(stringOrEmpty(sub["url"]))
		if _, err := AssertWatchPublicURL(subURL); err != nil {
			sub["error"] = truncStr(err.Error(), 180)
			errorsList = append(errorsList, fmt.Sprintf("%s: %s", stringOrEmpty(sub["name"]), err.Error()))
			continue
		}
		client, err := watchHTTPClient(subProxy, 20*time.Second, true)
		if err != nil {
			sub["error"] = truncStr(err.Error(), 180)
			errorsList = append(errorsList, err.Error())
			continue
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, subURL, nil)
		req.Header.Set("User-Agent", DefaultWatchUA)
		req.Header.Set("Accept", "application/json, text/javascript, */*")
		resp, err := client.Do(req)
		if err != nil {
			sub["error"] = truncStr(err.Error(), 180)
			errorsList = append(errorsList, err.Error())
			continue
		}
		bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
		_ = resp.Body.Close()
		if resp.StatusCode >= 400 {
			msg := fmt.Sprintf("拉取订阅失败：HTTP %d", resp.StatusCode)
			sub["error"] = msg
			errorsList = append(errorsList, msg)
			continue
		}
		text := string(bodyBytes)
		isSingleJS := strings.HasSuffix(strings.ToLower(subURL), ".js") || !strings.HasPrefix(strings.TrimSpace(text), "{")
		type entry struct {
			id, name, version, desc, url string
		}
		var entries []entry
		if isSingleJS {
			entries = []entry{{url: subURL, name: stringOrEmpty(sub["name"])}}
		} else {
			var manifest map[string]any
			if err := json.Unmarshal([]byte(text), &manifest); err != nil {
				sub["error"] = truncStr(err.Error(), 180)
				errorsList = append(errorsList, err.Error())
				continue
			}
			if mn := truncStr(stringOrEmpty(manifest["name"]), 60); mn != "" {
				sub["name"] = mn
			}
			baseU, _ := url.Parse(subURL)
			if plist, ok := manifest["plugins"].([]any); ok {
				for _, pa := range plist {
					pm := asMap(pa)
					if pm == nil || stringOrEmpty(pm["url"]) == "" {
						continue
					}
					uStr := stringOrEmpty(pm["url"])
					if baseU != nil {
						if ru, rerr := baseU.Parse(uStr); rerr == nil {
							uStr = ru.String()
						}
					}
					entries = append(entries, entry{
						id:      strings.TrimSpace(stringOrEmpty(pm["id"])),
						name:    strings.TrimSpace(stringOrEmpty(pm["name"])),
						version: strings.TrimSpace(stringOrEmpty(pm["version"])),
						desc:    strings.TrimSpace(stringOrEmpty(pm["description"])),
						url:     uStr,
					})
				}
			}
		}

		sem := make(chan struct{}, 6)
		var wg sync.WaitGroup
		var subErrs []string
		okCnt := 0
		for _, e := range entries {
			wg.Add(1)
			go func(ent entry) {
				defer wg.Done()
				sem <- struct{}{}
				defer func() { <-sem }()
				u, aerr := AssertWatchPublicURL(ent.url)
				if aerr != nil {
					mapMu.Lock()
					subErrs = append(subErrs, aerr.Error())
					mapMu.Unlock()
					return
				}
				pc, cerr := watchHTTPClient(subProxy, 20*time.Second, true)
				if cerr != nil {
					mapMu.Lock()
					subErrs = append(subErrs, cerr.Error())
					mapMu.Unlock()
					return
				}
				pr, _ := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
				pr.Header.Set("User-Agent", DefaultWatchUA)
				resp2, derr := pc.Do(pr)
				if derr != nil {
					mapMu.Lock()
					subErrs = append(subErrs, derr.Error())
					mapMu.Unlock()
					return
				}
				codeBytes, _ := io.ReadAll(io.LimitReader(resp2.Body, 4*1024*1024))
				_ = resp2.Body.Close()
				if resp2.StatusCode >= 400 {
					mapMu.Lock()
					subErrs = append(subErrs, fmt.Sprintf("%s: HTTP %d", ent.id, resp2.StatusCode))
					mapMu.Unlock()
					return
				}
				parsed, merr := s.hppRunMeta(ctx, string(codeBytes))
				if merr != nil {
					mapMu.Lock()
					subErrs = append(subErrs, merr.Error())
					mapMu.Unlock()
					return
				}
				meta := asMap(parsed["meta"])
				pid := strings.TrimSpace(stringOrEmpty(meta["id"]))
				if pid == "" {
					pid = ent.id
				}
				if !watchHPPPluginIDRe.MatchString(pid) {
					mapMu.Lock()
					subErrs = append(subErrs, "插件 ID 非法: "+pid)
					mapMu.Unlock()
					return
				}
				dest, perr := s.hppPluginFilePath(pid)
				if perr != nil {
					mapMu.Lock()
					subErrs = append(subErrs, perr.Error())
					mapMu.Unlock()
					return
				}
				if werr := os.WriteFile(dest, codeBytes, 0o644); werr != nil {
					mapMu.Lock()
					subErrs = append(subErrs, werr.Error())
					mapMu.Unlock()
					return
				}
				name := stringOrEmpty(meta["name"])
				if name == "" {
					name = ent.name
				}
				if name == "" {
					name = pid
				}
				ver := stringOrEmpty(meta["version"])
				if ver == "" {
					ver = ent.version
				}
				if ver == "" {
					ver = "1.0.0"
				}
				desc := stringOrEmpty(meta["description"])
				if desc == "" {
					desc = ent.desc
				}
				dh := asMap(meta["defaultHeaders"])
				if dh == nil {
					dh = map[string]any{}
				}
				eps := meta["endpoints"]
				if eps == nil {
					eps = []any{}
				}
				caps := parsed["caps"]
				if caps == nil {
					caps = []any{}
				}
				mapMu.Lock()
				prev := asMap(pluginsMap[pid])
				enabled := true
				if prev != nil {
					if ev, has := prev["enabled"]; has {
						enabled = toBoolAny(ev)
					}
				}
				userSettings := map[string]any{}
				if prev != nil {
					if us := asMap(prev["user_settings"]); us != nil {
						userSettings = us
					}
				}
				pluginsMap[pid] = map[string]any{
					"id":              pid,
					"name":            truncStr(name, 60),
					"version":         truncStr(ver, 24),
					"description":     truncStr(desc, 400),
					"url":             u,
					"sub_id":          sub["id"],
					"enabled":         enabled,
					"mature":          toBoolAny(meta["mature"]),
					"caps":            caps,
					"default_headers": dh,
					"meta": map[string]any{
						"defaultHeaders": dh,
						"endpoints":      eps,
						"settings":       meta["settings"],
					},
					"user_settings": userSettings,
					"updated_at":    time.Now().Unix(),
				}
				okCnt++
				mapMu.Unlock()
			}(e)
		}
		wg.Wait()
		syncedCount += okCnt
		sub["updated_at"] = time.Now().Unix()
		if len(subErrs) > 0 {
			limit := 3
			if len(subErrs) < limit {
				limit = len(subErrs)
			}
			sub["error"] = strings.Join(subErrs[:limit], "; ")
			if okCnt == 0 {
				errorsList = append(errorsList, subErrs[:limit]...)
			}
		} else {
			sub["error"] = ""
		}
	}

	// Merge preserving any enabled toggles made during sync
	latest := s.LoadHPPConfig(ctx)
	latestPlugins, _ := latest["plugins"].(map[string]any)
	mergedPlugins := map[string]any{}
	for k, v := range latestPlugins {
		mergedPlugins[k] = v
	}
	for k, v := range pluginsMap {
		mergedPlugins[k] = v
	}
	for pid, oldAny := range latestPlugins {
		oldP := asMap(oldAny)
		if oldP != nil {
			if ev, has := oldP["enabled"]; has {
				if mp := asMap(mergedPlugins[pid]); mp != nil {
					mp["enabled"] = ev
				}
			}
		}
	}
	byID := map[string]map[string]any{}
	for _, t := range targets {
		byID[stringOrEmpty(t["id"])] = t
	}
	latestSubs, _ := latest["subscriptions"].([]any)
	updatedSubs := make([]any, 0, len(latestSubs))
	for _, sa := range latestSubs {
		if sm := asMap(sa); sm != nil {
			if rep, ok := byID[stringOrEmpty(sm["id"])]; ok {
				updatedSubs = append(updatedSubs, rep)
				continue
			}
		}
		updatedSubs = append(updatedSubs, sa)
	}
	_ = s.SaveHPPConfig(ctx, map[string]any{"subscriptions": updatedSubs, "plugins": mergedPlugins})
	if errorsList == nil {
		errorsList = []string{}
	}
	return map[string]any{
		"ok":            len(errorsList) == 0 || syncedCount > 0,
		"synced":        syncedCount,
		"total_plugins": len(mergedPlugins),
		"errors":        errorsList,
	}, nil
}

// ── Content Normalization & Plugin API ──

func mapAnyToStringMap(v any) map[string]string {
	m := asMap(v)
	out := map[string]string{}
	for k, val := range m {
		if val != nil {
			out[k] = fmt.Sprint(val)
		}
	}
	return out
}

func (s *Service) hppNormalizeItem(raw any, pluginID string, useProxy bool, defaultHeaders map[string]string, nowSec float64) map[string]any {
	m := asMap(raw)
	if m == nil {
		return nil
	}
	id := strings.TrimSpace(stringOrEmpty(m["id"]))
	title := strings.TrimSpace(stringOrEmpty(m["title"]))
	if id == "" || title == "" {
		return nil
	}
	typ := stringOrEmpty(m["type"])
	if typ == "" {
		typ = "other"
	}
	epCount := m["episodeCount"]
	if epCount == nil {
		epCount = m["totalEpisodes"]
	}
	tags := []string{}
	if tl, ok := m["tags"].([]any); ok {
		for _, t := range tl {
			if ts := truncStr(stringOrEmpty(t), 30); ts != "" {
				tags = append(tags, ts)
				if len(tags) >= 10 {
					break
				}
			}
		}
	}
	return map[string]any{
		"id":           truncStr(id, 256),
		"title":        truncStr(title, 200),
		"type":         typ,
		"cover":        s.SignWatchImageRef(m["cover"], pluginID, useProxy, defaultHeaders, nowSec),
		"backdrop":     s.SignWatchImageRef(m["backdrop"], pluginID, useProxy, defaultHeaders, nowSec),
		"description":  truncStr(stringOrEmpty(m["description"]), 500),
		"badge":        truncStr(stringOrEmpty(m["badge"]), 12),
		"score":        m["score"],
		"year":         m["year"],
		"status":       stringOrEmpty(m["status"]),
		"episodeCount": epCount,
		"tags":         tags,
	}
}

func (s *Service) hppPluginMeta(ctx context.Context, pluginID string) (map[string]string, bool) {
	hppCfg := s.LoadHPPConfig(ctx)
	plugins, _ := hppCfg["plugins"].(map[string]any)
	pinfo := asMap(plugins[pluginID])
	dh := mapAnyToStringMap(pinfo["default_headers"])
	_, useProxy, _ := EffectiveWatchProxyDecision(s.LoadWatchProxyConfig(ctx), pluginID, "")
	return dh, useProxy
}

func (s *Service) GetHPPHome(ctx context.Context, pluginID string, nowSec float64) (map[string]any, error) {
	dh, useProxy := s.hppPluginMeta(ctx, pluginID)
	res, err := s.hppCallPlugin(ctx, pluginID, "home.getSections", map[string]any{}, true, 25*time.Second)
	if err != nil {
		return nil, err
	}
	var rawSecs []any
	if rm := asMap(res); rm != nil {
		rawSecs, _ = rm["items"].([]any)
	} else if rl, ok := res.([]any); ok {
		rawSecs = rl
	}
	sections := []map[string]any{}
	for _, sa := range rawSecs {
		sm := asMap(sa)
		if sm == nil {
			continue
		}
		var items []map[string]any
		if il, ok := sm["items"].([]any); ok {
			for _, x := range il {
				if it := s.hppNormalizeItem(x, pluginID, useProxy, dh, nowSec); it != nil {
					items = append(items, it)
				}
			}
		}
		if len(items) > 0 {
			title := stringOrEmpty(sm["title"])
			if title == "" {
				title = "推荐"
			}
			sections = append(sections, map[string]any{
				"id":    stringOrEmpty(sm["id"]),
				"title": truncStr(title, 60),
				"more":  toBoolAny(sm["more"]),
				"items": items,
			})
		}
	}
	return map[string]any{"sections": sections}, nil
}

func (s *Service) GetHPPCategories(ctx context.Context, pluginID string) (map[string]any, error) {
	res, err := s.hppCallPlugin(ctx, pluginID, "catalog.getCategories", map[string]any{}, true, 25*time.Second)
	if err != nil {
		return nil, err
	}
	var rawCats []any
	if rm := asMap(res); rm != nil {
		rawCats, _ = rm["items"].([]any)
	} else if rl, ok := res.([]any); ok {
		rawCats = rl
	}
	cats := []map[string]any{}
	for _, ca := range rawCats {
		cm := asMap(ca)
		if cm == nil {
			continue
		}
		cid := strings.TrimSpace(stringOrEmpty(cm["id"]))
		if cid == "" {
			continue
		}
		children := []map[string]any{}
		if cl, ok := cm["children"].([]any); ok {
			for _, cha := range cl {
				ch := asMap(cha)
				if ch != nil && stringOrEmpty(ch["id"]) != "" {
					lbl := stringOrEmpty(ch["label"])
					if lbl == "" {
						lbl = stringOrEmpty(ch["title"])
					}
					if lbl == "" {
						lbl = stringOrEmpty(ch["id"])
					}
					children = append(children, map[string]any{"id": stringOrEmpty(ch["id"]), "label": truncStr(lbl, 40)})
				}
			}
		}
		lbl := stringOrEmpty(cm["label"])
		if lbl == "" {
			lbl = stringOrEmpty(cm["title"])
		}
		if lbl == "" {
			lbl = cid
		}
		cats = append(cats, map[string]any{"id": cid, "label": truncStr(lbl, 40), "children": children})
	}
	return map[string]any{"categories": cats}, nil
}

func (s *Service) ListHPPItems(ctx context.Context, pluginID, category, section, cursor string, nowSec float64) (map[string]any, error) {
	dh, useProxy := s.hppPluginMeta(ctx, pluginID)
	var cur any
	if cursor != "" {
		cur = cursor
	}
	var res any
	var err error
	if section != "" {
		res, err = s.hppCallPlugin(ctx, pluginID, "home.listSection", map[string]any{"sectionId": section, "cursor": cur}, true, 25*time.Second)
	} else {
		var cat any
		if category != "" {
			cat = category
		}
		res, err = s.hppCallPlugin(ctx, pluginID, "catalog.list", map[string]any{"categoryId": cat, "cursor": cur}, true, 25*time.Second)
	}
	if err != nil {
		return nil, err
	}
	rm := asMap(res)
	items := []map[string]any{}
	if rawList, ok := rm["items"].([]any); ok {
		for _, x := range rawList {
			if it := s.hppNormalizeItem(x, pluginID, useProxy, dh, nowSec); it != nil {
				items = append(items, it)
			}
		}
	}
	return map[string]any{"items": items, "next": rm["next"]}, nil
}

func (s *Service) SearchHPPItems(ctx context.Context, pluginID, query, cursor string, nowSec float64) (map[string]any, error) {
	q := strings.TrimSpace(query)
	if q == "" {
		return map[string]any{"items": []any{}, "next": nil}, nil
	}
	dh, useProxy := s.hppPluginMeta(ctx, pluginID)
	var cur any
	if cursor != "" {
		cur = cursor
	}
	res, err := s.hppCallPlugin(ctx, pluginID, "search.search", map[string]any{"query": q, "cursor": cur}, true, 25*time.Second)
	if err != nil {
		return nil, err
	}
	rm := asMap(res)
	items := []map[string]any{}
	if rawList, ok := rm["items"].([]any); ok {
		for _, x := range rawList {
			if it := s.hppNormalizeItem(x, pluginID, useProxy, dh, nowSec); it != nil {
				items = append(items, it)
			}
		}
	}
	return map[string]any{"items": items, "next": rm["next"]}, nil
}

func (s *Service) GetHPPDetail(ctx context.Context, pluginID, mediaID string, nowSec float64) (map[string]any, error) {
	mid := strings.TrimSpace(mediaID)
	if mid == "" {
		return nil, &DomainError{Status: 400, Detail: "缺少作品编号"}
	}
	dh, useProxy := s.hppPluginMeta(ctx, pluginID)
	res, err := s.hppCallPlugin(ctx, pluginID, "media.getDetail", map[string]any{"id": mid, "mediaId": mid}, true, 25*time.Second)
	if err != nil {
		return nil, err
	}
	rm := asMap(res)
	if rm == nil {
		return nil, &DomainError{Status: 502, Detail: "详情结构无效"}
	}
	playlists := []map[string]any{}
	if pls, ok := rm["playlists"].([]any); ok {
		for _, pa := range pls {
			pl := asMap(pa)
			if pl == nil {
				continue
			}
			eps := []map[string]any{}
			if el, ok := pl["episodes"].([]any); ok {
				for idx, ea := range el {
					ep := asMap(ea)
					if ep == nil || stringOrEmpty(ep["id"]) == "" {
						continue
					}
					epIdx := int(toFloatAny(ep["index"]))
					if epIdx == 0 {
						epIdx = idx + 1
					}
					lbl := stringOrEmpty(ep["label"])
					if lbl == "" {
						lbl = stringOrEmpty(ep["title"])
					}
					if lbl == "" {
						lbl = fmt.Sprintf("第%d集", idx+1)
					}
					eps = append(eps, map[string]any{
						"id":            stringOrEmpty(ep["id"]),
						"index":         epIdx,
						"label":         truncStr(lbl, 60),
						"episodeNumber": ep["episodeNumber"],
					})
				}
			}
			if len(eps) > 0 {
				plID := stringOrEmpty(pl["id"])
				if plID == "" {
					plID = fmt.Sprintf("p%d", len(playlists))
				}
				plLbl := stringOrEmpty(pl["label"])
				if plLbl == "" {
					plLbl = fmt.Sprintf("线路 %d", len(playlists)+1)
				}
				kind := stringOrEmpty(pl["kind"])
				if kind == "" {
					kind = "main"
				}
				playlists = append(playlists, map[string]any{
					"id":       plID,
					"label":    truncStr(plLbl, 40),
					"kind":     kind,
					"episodes": eps,
				})
			}
		}
	}
	tags := []string{}
	if tl, ok := rm["tags"].([]any); ok {
		for _, t := range tl {
			if ts := truncStr(stringOrEmpty(t), 30); ts != "" {
				tags = append(tags, ts)
				if len(tags) >= 20 {
					break
				}
			}
		}
	}
	outID := stringOrEmpty(rm["id"])
	if outID == "" {
		outID = mid
	}
	typ := stringOrEmpty(rm["type"])
	if typ == "" {
		typ = "other"
	}
	return map[string]any{
		"id":          outID,
		"title":       truncStr(stringOrEmpty(rm["title"]), 200),
		"type":        typ,
		"cover":       s.SignWatchImageRef(rm["cover"], pluginID, useProxy, dh, nowSec),
		"backdrop":    s.SignWatchImageRef(rm["backdrop"], pluginID, useProxy, dh, nowSec),
		"description": truncStr(stringOrEmpty(rm["description"]), 5000),
		"tags":        tags,
		"score":       rm["score"],
		"year":        rm["year"],
		"playlists":   playlists,
	}, nil
}

func (s *Service) ResolveHPPPlayback(ctx context.Context, pluginID, mediaID, playlistID, episodeID, serverID, reason string, nowSec float64) (map[string]any, error) {
	mid := strings.TrimSpace(mediaID)
	if mid == "" {
		return nil, &DomainError{Status: 400, Detail: "缺少作品编号"}
	}
	dh, useProxy := s.hppPluginMeta(ctx, pluginID)
	optStr := func(v string) any {
		if v == "" {
			return nil
		}
		return v
	}
	res, err := s.hppCallPlugin(ctx, pluginID, "media.resolvePlayback", map[string]any{
		"mediaId":    mid,
		"id":         mid,
		"playlistId": optStr(playlistID),
		"episodeId":  optStr(episodeID),
		"serverId":   optStr(serverID),
		"reason":     optStr(reason),
	}, true, 30*time.Second)
	if err != nil {
		return nil, err
	}
	rm := asMap(res)
	if rm == nil {
		return nil, &DomainError{Status: 502, Detail: "播放解析结果无效"}
	}
	streams := []map[string]any{}
	if sl, ok := rm["streams"].([]any); ok {
		for _, sa := range sl {
			sm := asMap(sa)
			if sm == nil {
				continue
			}
			u := strings.TrimSpace(stringOrEmpty(sm["url"]))
			if u == "" {
				continue
			}
			kind := stringOrEmpty(sm["kind"])
			if kind == "" {
				kind = "media"
			}
			if kind == "external" {
				lbl := stringOrEmpty(sm["label"])
				if lbl == "" {
					lbl = "外部打开"
				}
				streams = append(streams, map[string]any{
					"kind":         "external",
					"external_url": u,
					"label":        truncStr(lbl, 60),
					"format":       stringOrEmpty(sm["format"]),
				})
				continue
			}
			if kind != "media" {
				continue
			}
			fmtStr := stringOrEmpty(sm["format"])
			if fmtStr == "" {
				if strings.Contains(strings.ToLower(u), ".m3u8") {
					fmtStr = "hls"
				} else {
					fmtStr = "progressive"
				}
			}
			merged := MergeMediaHeaders(dh, mapAnyToStringMap(sm["headers"]), u, u)
			tr := asMap(sm["transforms"])
			if tr == nil {
				tr = map[string]any{}
			}
			tok, terr := s.SignWatchToken(PurposeWatchStream, map[string]any{
				"u":   u,
				"o":   u,
				"f":   fmtStr,
				"h":   merged,
				"tr":  tr,
				"p":   useProxy,
				"pid": pluginID,
			}, hppStreamTTL, nowSec)
			if terr != nil {
				continue
			}
			lbl := stringOrEmpty(sm["label"])
			if lbl == "" {
				lbl = "默认画质"
			}
			streams = append(streams, map[string]any{
				"kind":      "media",
				"format":    fmtStr,
				"label":     truncStr(lbl, 60),
				"height":    sm["height"],
				"server_id": stringOrEmpty(sm["serverId"]),
				"proxy_url": "/api/watch/stream?t=" + tok,
			})
		}
	}
	servers := []map[string]any{}
	if svl, ok := rm["servers"].([]any); ok {
		for _, sva := range svl {
			sv := asMap(sva)
			if sv != nil && stringOrEmpty(sv["id"]) != "" {
				lbl := stringOrEmpty(sv["label"])
				if lbl == "" {
					lbl = stringOrEmpty(sv["id"])
				}
				servers = append(servers, map[string]any{"id": stringOrEmpty(sv["id"]), "label": truncStr(lbl, 40)})
			}
		}
	}
	return map[string]any{"streams": streams, "servers": servers}, nil
}

// ── Watch Sources & Aggregate Search ──

// GetWatchSources mirrors GET /api/watch/sources.
func (s *Service) GetWatchSources(ctx context.Context, refresh bool) (map[string]any, error) {
	proxyCfg := PublicWatchProxyConfig(s.LoadWatchProxyConfig(ctx))
	hppData := s.HPPCatalogPayload(ctx)
	plugins, _ := hppData["plugins"].([]map[string]any)
	subs, _ := hppData["subscriptions"].([]any)
	if len(plugins) == 0 && len(subs) > 0 {
		sctx, cancel := context.WithTimeout(ctx, 25*time.Second)
		_, _ = s.SyncHPPSubscription(sctx, "")
		cancel()
		hppData = s.HPPCatalogPayload(ctx)
	}
	capyData, err := s.GetDramaCatalog(ctx, refresh)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"proxy": proxyCfg,
		"hpp":   hppData,
		"capy":  capyData,
	}, nil
}

// WatchAggregateSearch mirrors GET /api/watch/search.
func (s *Service) WatchAggregateSearch(ctx context.Context, query, source string, nowSec float64) (map[string]any, error) {
	q := strings.TrimSpace(query)
	if q == "" {
		return map[string]any{"groups": []any{}}, nil
	}
	hppCfg := s.LoadHPPConfig(ctx)
	capyCat, _ := s.GetDramaCatalog(ctx, false)
	capyCfg := loadDramaConfigMap(s.loadSettingMap(ctx, DramaSourcesSettingKey))
	proxyCfg := s.LoadWatchProxyConfig(ctx)

	type taskFn func() map[string]any
	var tasks []taskFn

	hppPlugins, _ := hppCfg["plugins"].(map[string]any)
	for pid, pAny := range hppPlugins {
		pinfo := asMap(pAny)
		if pinfo == nil {
			continue
		}
		if ev, has := pinfo["enabled"]; has && !toBoolAny(ev) {
			continue
		}
		hasSearch := false
		if caps, ok := pinfo["caps"].([]any); ok {
			for _, c := range caps {
				if fmt.Sprint(c) == "search" {
					hasSearch = true
					break
				}
			}
		}
		if !hasSearch || (source != "" && source != pid) {
			continue
		}
		pname := stringOrEmpty(pinfo["name"])
		if pname == "" {
			pname = pid
		}
		pidCopy, nameCopy := pid, pname
		tasks = append(tasks, func() map[string]any {
			tctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()
			res, err := s.SearchHPPItems(tctx, pidCopy, q, "", nowSec)
			if err != nil {
				return map[string]any{"source_type": "hpp", "key": pidCopy, "name": nameCopy, "plugin_id": pidCopy, "items": []any{}, "error": truncStr(err.Error(), 120)}
			}
			items, _ := res["items"].([]map[string]any)
			if len(items) > 20 {
				items = items[:20]
			}
			return map[string]any{"source_type": "hpp", "key": pidCopy, "name": nameCopy, "plugin_id": pidCopy, "items": items, "error": ""}
		})
	}

	svcByID := map[string]dramaService{}
	for _, sv := range capyCfg.Services {
		svcByID[sv.ID] = sv
	}
	if svcsOut, ok := capyCat["services"].([]map[string]any); ok {
		for _, so := range svcsOut {
			svcRaw, ok := svcByID[stringOrEmpty(so["id"])]
			if !ok || !toBoolAny(so["online"]) {
				continue
			}
			provs, _ := so["providers"].([]map[string]any)
			for _, prov := range provs {
				if !toBoolAny(prov["usable"]) || !toBoolAny(prov["enabled"]) {
					continue
				}
				pkey := stringOrEmpty(prov["key"])
				if source != "" && source != pkey {
					continue
				}
				provID := stringOrEmpty(prov["id"])
				provName := stringOrEmpty(prov["name"])
				if provName == "" {
					provName = stringOrEmpty(prov["title"])
				}
				dispName := fmt.Sprintf("%s · %s", svcRaw.Name, provName)
				svcCopy := svcRaw
				tasks = append(tasks, func() map[string]any {
					_, useP, _ := EffectiveWatchProxyDecision(proxyCfg, pkey, provID)
					tctx, cancel := context.WithTimeout(ctx, 10*time.Second)
					defer cancel()
					res, err := s.dramaListItemsInternal(tctx, svcCopy.Base, provID, "", 1, q, "", false, svcCopy.Token, useP, pkey, nowSec)
					if err != nil {
						return map[string]any{"source_type": "capy", "key": pkey, "name": dispName, "drama_src": svcCopy.ID, "drama_provider": provID, "items": []any{}, "error": truncStr(err.Error(), 120)}
					}
					items, _ := res["items"].([]map[string]any)
					if len(items) > 20 {
						items = items[:20]
					}
					return map[string]any{"source_type": "capy", "key": pkey, "name": dispName, "drama_src": svcCopy.ID, "drama_provider": provID, "items": items, "error": ""}
				})
			}
		}
	}

	results := make([]map[string]any, len(tasks))
	sem := make(chan struct{}, 6)
	var wg sync.WaitGroup
	for i, fn := range tasks {
		wg.Add(1)
		go func(idx int, f taskFn) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			results[idx] = f()
		}(i, fn)
	}
	wg.Wait()

	nonEmpty := []map[string]any{}
	for _, g := range results {
		if items, ok := g["items"].([]map[string]any); ok && len(items) > 0 {
			nonEmpty = append(nonEmpty, g)
		}
	}
	return map[string]any{"groups": nonEmpty}, nil
}

// ── Watch HLS Rewriting & Stream/Part Proxy ──

func (s *Service) hppSignPartURL(absURL, originURL string, headers map[string]string, useProxy bool, transforms map[string]any, isSub bool, trKey string, nowSec float64) (string, error) {
	trs := transforms
	if trs == nil {
		trs = map[string]any{}
	}
	tok, err := s.SignWatchToken(PurposeWatchPart, map[string]any{
		"u":   absURL,
		"o":   originURL,
		"h":   MergeMediaHeaders(headers, nil, absURL, originURL),
		"p":   useProxy,
		"sub": isSub,
		"tr":  trs[trKey],
		"trs": trs,
	}, hppPartTTL, nowSec)
	if err != nil {
		return "", err
	}
	return "/api/watch/part?t=" + tok, nil
}

// RewriteHPPPlaylist mirrors app/hpp_host.py:rewrite_hls_playlist.
func (s *Service) RewriteHPPPlaylist(text, baseURL, originURL string, headers map[string]string, useProxy bool, transforms map[string]any, nowSec float64) (string, error) {
	baseU, err := url.Parse(baseURL)
	if err != nil {
		return "", &DomainError{Status: 502, Detail: "播放列表地址无效"}
	}
	lines := strings.Split(text, "\n")
	out := make([]string, 0, len(lines))
	expectSub := false
	for _, raw := range lines {
		line := strings.TrimSuffix(raw, "\r")
		stripped := strings.TrimSpace(line)
		if stripped == "" {
			out = append(out, line)
			continue
		}
		if strings.HasPrefix(stripped, "#") {
			if strings.HasPrefix(stripped, "#EXT-X-STREAM-INF") {
				expectSub = true
			}
			if strings.Contains(stripped, `URI="`) {
				isKey := strings.HasPrefix(stripped, "#EXT-X-KEY")
				isSub := strings.HasPrefix(stripped, "#EXT-X-MEDIA") || strings.HasPrefix(stripped, "#EXT-X-I-FRAME-STREAM-INF")
				var subErr error
				line = hppURIAttrRe.ReplaceAllStringFunc(line, func(m string) string {
					if subErr != nil {
						return m
					}
					sm := hppURIAttrRe.FindStringSubmatch(m)
					if len(sm) != 2 {
						return m
					}
					ru, perr := baseU.Parse(sm[1])
					if perr != nil {
						subErr = &DomainError{Status: 400, Detail: "目标地址格式不安全"}
						return m
					}
					absU, aerr := AssertWatchPublicURL(ru.String())
					if aerr != nil {
						subErr = aerr
						return m
					}
					trK := "segment"
					if isKey {
						trK = "key"
					} else if isSub {
						trK = "playlist"
					}
					link, lerr := s.hppSignPartURL(absU, originURL, headers, useProxy, transforms, isSub, trK, nowSec)
					if lerr != nil {
						subErr = lerr
						return m
					}
					return `URI="` + link + `"`
				})
				if subErr != nil {
					return "", subErr
				}
			}
			out = append(out, line)
		} else {
			ru, perr := baseU.Parse(stripped)
			if perr != nil {
				return "", &DomainError{Status: 400, Detail: "目标地址格式不安全"}
			}
			absU, aerr := AssertWatchPublicURL(ru.String())
			if aerr != nil {
				return "", aerr
			}
			trK := "segment"
			if expectSub {
				trK = "playlist"
			}
			link, lerr := s.hppSignPartURL(absU, originURL, headers, useProxy, transforms, expectSub, trK, nowSec)
			if lerr != nil {
				return "", lerr
			}
			out = append(out, link)
			expectSub = false
		}
	}
	return strings.Join(out, "\n") + "\n", nil
}

// WatchProxyResult represents the response returned by ServeWatchStream / ServeWatchPart.
type WatchProxyResult struct {
	Kind     string // "hls" | "bytes" | "relay"
	Status   int
	Headers  map[string]string
	Body     []byte
	Upstream *http.Response
}

// ServeWatchStream mirrors app/hpp_host.py:serve_stream.
func (s *Service) ServeWatchStream(ctx context.Context, token, rangeHeader string, nowSec float64) (*WatchProxyResult, error) {
	info, err := s.VerifyWatchToken(PurposeWatchStream, token, nowSec)
	if err != nil {
		return nil, err
	}
	targetURL, err := AssertWatchPublicURL(stringOrEmpty(info["u"]))
	if err != nil {
		return nil, err
	}
	originURL := stringOrEmpty(info["o"])
	if originURL == "" {
		originURL = targetURL
	}
	headers := MergeMediaHeaders(mapAnyToStringMap(info["h"]), nil, targetURL, originURL)
	useProxy := toBoolAny(info["p"])
	proxyURL := ""
	if useProxy {
		proxyURL = strings.TrimSpace(stringOrEmpty(s.LoadWatchProxyConfig(ctx)["effective_proxy_url"]))
	}
	fmtStr := strings.ToLower(stringOrEmpty(info["f"]))
	trs := asMap(info["tr"])
	if trs == nil {
		trs = map[string]any{}
	}

	if fmtStr == "hls" || strings.Contains(strings.ToLower(targetURL), ".m3u8") {
		client, cerr := watchHTTPClient(proxyURL, 20*time.Second, true)
		if cerr != nil {
			return nil, cerr
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, derr := client.Do(req)
		if derr != nil {
			return nil, &DomainError{Status: 502, Detail: "媒体地址不可用，请检查来源和网络配置"}
		}
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, hppMaxPlaylistBytes))
		finalURL := respFinalURL(resp, targetURL)
		_ = resp.Body.Close()
		if resp.StatusCode >= 400 {
			return nil, &DomainError{Status: 502, Detail: fmt.Sprintf("播放清单加载失败：HTTP %d", resp.StatusCode)}
		}
		plain, aerr := applyWatchAESTransform(raw, trs["playlist"])
		if aerr != nil {
			return nil, aerr
		}
		text := string(plain)
		if strings.Contains(text, "#EXTM3U") || fmtStr == "hls" {
			rw, rwErr := s.RewriteHPPPlaylist(text, finalURL, originURL, headers, useProxy, trs, nowSec)
			if rwErr != nil {
				return nil, rwErr
			}
			return &WatchProxyResult{
				Kind:   "hls",
				Status: http.StatusOK,
				Headers: map[string]string{
					"Cache-Control": "private, max-age=0, must-revalidate",
					"X-Love-Stream": "hls",
					"Content-Type":  "application/vnd.apple.mpegurl",
				},
				Body: []byte(rw),
			}, nil
		}
	}

	client, cerr := watchHTTPClient(proxyURL, 30*time.Second, true)
	if cerr != nil {
		return nil, cerr
	}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	if rangeHeader != "" {
		req.Header.Set("Range", rangeHeader)
	}
	upstream, derr := client.Do(req)
	if derr != nil {
		return nil, &DomainError{Status: 502, Detail: "片源连接失败: " + derr.Error()}
	}
	if upstream.StatusCode >= 400 {
		code := upstream.StatusCode
		_ = upstream.Body.Close()
		return nil, &DomainError{Status: 502, Detail: fmt.Sprintf("片源返回 %d", code)}
	}
	hdrs := map[string]string{"Cache-Control": "private, max-age=0, must-revalidate"}
	for _, k := range []string{"Content-Range", "Accept-Ranges", "Content-Length", "Content-Type"} {
		if v := upstream.Header.Get(k); v != "" {
			hdrs[k] = v
		}
	}
	if hdrs["Content-Type"] == "" {
		hdrs["Content-Type"] = "video/mp4"
	}
	return &WatchProxyResult{Kind: "relay", Status: upstream.StatusCode, Headers: hdrs, Upstream: upstream}, nil
}

// ServeWatchPart mirrors app/hpp_host.py:serve_part.
func (s *Service) ServeWatchPart(ctx context.Context, token, rangeHeader string, nowSec float64) (*WatchProxyResult, error) {
	info, err := s.VerifyWatchToken(PurposeWatchPart, token, nowSec)
	if err != nil {
		return nil, err
	}
	targetURL, err := AssertWatchPublicURL(stringOrEmpty(info["u"]))
	if err != nil {
		return nil, err
	}
	originURL := stringOrEmpty(info["o"])
	if originURL == "" {
		originURL = targetURL
	}
	headers := MergeMediaHeaders(mapAnyToStringMap(info["h"]), nil, targetURL, originURL)
	useProxy := toBoolAny(info["p"])
	proxyURL := ""
	if useProxy {
		proxyURL = strings.TrimSpace(stringOrEmpty(s.LoadWatchProxyConfig(ctx)["effective_proxy_url"]))
	}
	isSub := toBoolAny(info["sub"])
	tr := info["tr"]
	trs := asMap(info["trs"])
	if trs == nil {
		trs = map[string]any{}
	}

	if isSub || tr != nil {
		client, cerr := watchHTTPClient(proxyURL, 20*time.Second, true)
		if cerr != nil {
			return nil, cerr
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, derr := client.Do(req)
		if derr != nil {
			return nil, &DomainError{Status: 502, Detail: "媒体地址不可用，请检查来源和网络配置"}
		}
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, hppMaxFetchBytes))
		finalURL := respFinalURL(resp, targetURL)
		ct := resp.Header.Get("Content-Type")
		_ = resp.Body.Close()
		if resp.StatusCode >= 400 {
			return nil, &DomainError{Status: 502, Detail: fmt.Sprintf("分片加载失败：HTTP %d", resp.StatusCode)}
		}
		plain, aerr := applyWatchAESTransform(raw, tr)
		if aerr != nil {
			return nil, aerr
		}
		if isSub && bytes.HasPrefix(bytes.TrimLeft(plain, " \t\r\n"), []byte("#EXTM3U")) {
			rw, rwErr := s.RewriteHPPPlaylist(string(plain), finalURL, originURL, headers, useProxy, trs, nowSec)
			if rwErr != nil {
				return nil, rwErr
			}
			return &WatchProxyResult{
				Kind:   "hls",
				Status: http.StatusOK,
				Headers: map[string]string{
					"Cache-Control": "private, max-age=0, must-revalidate",
					"Content-Type":  "application/vnd.apple.mpegurl",
				},
				Body: []byte(rw),
			}, nil
		}
		if ct == "" {
			ct = "application/octet-stream"
		}
		return &WatchProxyResult{
			Kind:   "bytes",
			Status: http.StatusOK,
			Headers: map[string]string{
				"Cache-Control": "private, max-age=3600",
				"Content-Type":  ct,
			},
			Body: plain,
		}, nil
	}

	client, cerr := watchHTTPClient(proxyURL, 30*time.Second, true)
	if cerr != nil {
		return nil, cerr
	}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	if rangeHeader != "" {
		req.Header.Set("Range", rangeHeader)
	}
	upstream, derr := client.Do(req)
	if derr != nil {
		return nil, &DomainError{Status: 502, Detail: "分片连接失败: " + derr.Error()}
	}
	if upstream.StatusCode >= 400 {
		code := upstream.StatusCode
		_ = upstream.Body.Close()
		return nil, &DomainError{Status: 502, Detail: fmt.Sprintf("分片返回 %d", code)}
	}
	hdrs := map[string]string{"Cache-Control": "private, max-age=3600"}
	for _, k := range []string{"Content-Range", "Accept-Ranges", "Content-Length", "Content-Type"} {
		if v := upstream.Header.Get(k); v != "" {
			hdrs[k] = v
		}
	}
	if hdrs["Content-Type"] == "" {
		hdrs["Content-Type"] = "application/octet-stream"
	}
	return &WatchProxyResult{Kind: "relay", Status: upstream.StatusCode, Headers: hdrs, Upstream: upstream}, nil
}
