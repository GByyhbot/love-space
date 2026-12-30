package service

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	aiProxyMaxBody = 24 * 1024 * 1024
	amapMaxBody    = 4_000_000
	defaultAmapURL = "https://restapi.amap.com"
)

var (
	nonPublicPrefixes = mustParseNetPrefixes([]string{
		"0.0.0.0/8",
		"10.0.0.0/8",
		"100.64.0.0/10",
		"127.0.0.0/8",
		"169.254.0.0/16",
		"172.16.0.0/12",
		"192.0.0.0/24",
		"192.0.2.0/24",
		"192.168.0.0/16",
		"198.18.0.0/15",
		"198.51.100.0/24",
		"203.0.113.0/24",
		"224.0.0.0/4",
		"240.0.0.0/4",
		"255.255.255.255/32",
		"::/128",
		"::1/128",
		"100::/64",
		"2001:db8::/32",
		"fc00::/7",
		"fe80::/10",
		"ff00::/8",
	})

	cityCodeRe        = regexp.MustCompile(`^[0-9]{6}$`)
	thinkBlockRe      = regexp.MustCompile(`(?is)^<think>.*?</think>`)
	singleCodeBlockRe = regexp.MustCompile("(?is)```(?:json)?\\s*(.*?)```")
	oneTwoDigitsRe    = regexp.MustCompile(`^[0-9]{1,2}$`)
	singleDigitTimeRe = regexp.MustCompile(`^[0-9]:[0-9]{2}$`)
	validClockHHMMRe  = regexp.MustCompile(`^(?:[01]\d|2[0-3]):[0-5]\d$`)

	tripRoadModes = map[string]string{
		"步行": "walking",
		"骑行": "bicycling",
		"自驾": "driving",
		"打车": "driving",
	}

	aiStopModes = map[string]bool{
		"步行": true, "骑行": true, "自驾": true, "打车": true, "公交": true,
		"地铁": true, "高铁": true, "火车": true, "飞机": true, "轮船": true,
	}
)

func mustParseNetPrefixes(list []string) []netip.Prefix {
	out := make([]netip.Prefix, 0, len(list))
	for _, s := range list {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}

func isPublicIP(addr netip.Addr) bool {
	if !addr.IsValid() {
		return false
	}
	addr = addr.Unmap()
	if !addr.IsGlobalUnicast() || addr.IsLoopback() || addr.IsPrivate() ||
		addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() ||
		addr.IsMulticast() || addr.IsUnspecified() || addr.IsInterfaceLocalMulticast() {
		return false
	}
	for _, p := range nonPublicPrefixes {
		if p.Contains(addr) {
			return false
		}
	}
	return true
}

func lookupPublicHost(ctx context.Context, host string) ([]netip.Addr, error) {
	if ip, err := netip.ParseAddr(host); err == nil {
		if !isPublicIP(ip) {
			return nil, &DomainError{Status: 403, Detail: "目标地址指向内网，已拒绝"}
		}
		return []netip.Addr{ip.Unmap()}, nil
	}
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil || len(ips) == 0 {
		return nil, &DomainError{Status: 400, Detail: "目标地址无法解析"}
	}
	for _, ip := range ips {
		if !isPublicIP(ip) {
			return nil, &DomainError{Status: 403, Detail: "目标地址指向内网，已拒绝"}
		}
	}
	return ips, nil
}

// ValidateAIProxyTarget checks x-target-url against strict public-IP SSRF rules.
func ValidateAIProxyTarget(ctx context.Context, raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return "", &DomainError{Status: 400, Detail: "缺少 x-target-url"}
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil {
		return "", &DomainError{Status: 400, Detail: "目标地址无效"}
	}
	scheme := strings.ToLower(u.Scheme)
	host := u.Hostname()
	if (scheme != "http" && scheme != "https") || host == "" {
		return "", &DomainError{Status: 400, Detail: "目标地址无效"}
	}
	if portStr := u.Port(); portStr != "" {
		p, perr := strconv.Atoi(portStr)
		if perr != nil || p < 1 || p > 65535 {
			return "", &DomainError{Status: 400, Detail: "目标地址无效"}
		}
	}
	if allowEnv := strings.TrimSpace(os.Getenv("AI_PROXY_ALLOW_HOSTS")); allowEnv != "" {
		allowed := false
		lh := strings.ToLower(host)
		for _, item := range strings.Split(allowEnv, ",") {
			if strings.TrimSpace(strings.ToLower(item)) == lh {
				allowed = true
				break
			}
		}
		if !allowed {
			return "", &DomainError{Status: 403, Detail: "目标地址不在允许列表内"}
		}
	}
	if _, err := lookupPublicHost(ctx, host); err != nil {
		return "", err
	}
	return raw, nil
}

// ProxyAI implements POST /api/proxy (app/main.py:ai_proxy).
func (s *Service) ProxyAI(ctx context.Context, rawTarget string, body []byte, passHeaders map[string]string) (int, string, []byte, error) {
	target, err := ValidateAIProxyTarget(ctx, rawTarget)
	if err != nil {
		return 0, "", nil, err
	}
	if len(body) > aiProxyMaxBody {
		return 0, "", nil, &DomainError{Status: 413, Detail: "参考图过大，请减少张数或压缩后再试"}
	}

	dialer := &net.Dialer{Timeout: 15 * time.Second}
	tr := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dctx context.Context, network, address string) (net.Conn, error) {
			if strings.TrimSpace(os.Getenv("AI_PROXY")) != "" {
				return dialer.DialContext(dctx, network, address)
			}
			host, port, serr := net.SplitHostPort(address)
			if serr != nil {
				return nil, serr
			}
			ips, lerr := lookupPublicHost(dctx, host)
			if lerr != nil {
				return nil, lerr
			}
			var lastErr error
			for _, ip := range ips {
				conn, derr := dialer.DialContext(dctx, network, net.JoinHostPort(ip.String(), port))
				if derr == nil {
					return conn, nil
				}
				lastErr = derr
			}
			return nil, lastErr
		},
	}
	if proxyRaw := strings.TrimSpace(os.Getenv("AI_PROXY")); proxyRaw != "" {
		pu, perr := url.Parse(proxyRaw)
		if perr == nil && (pu.Scheme == "http" || pu.Scheme == "https") {
			tr.Proxy = http.ProxyURL(pu)
		}
	}

	client := &http.Client{
		Transport: tr,
		Timeout:   300 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(body))
	if err != nil {
		return 0, "", nil, &DomainError{Status: 400, Detail: "目标地址无效"}
	}
	for k, v := range passHeaders {
		if v != "" {
			req.Header.Set(k, v)
		}
	}
	resp, err := client.Do(req)
	if err != nil {
		msg := fmt.Sprintf(`{"error":{"message":"上游不可达（%T），请检查网络或 AI_PROXY 设置"}}`, err)
		return http.StatusBadGateway, "application/json", []byte(msg), nil
	}
	defer resp.Body.Close()
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024*1024))
	if err != nil {
		msg := fmt.Sprintf(`{"error":{"message":"上游不可达（%T），请检查网络或 AI_PROXY 设置"}}`, err)
		return http.StatusBadGateway, "application/json", []byte(msg), nil
	}
	media := strings.TrimSpace(strings.SplitN(resp.Header.Get("Content-Type"), ";", 2)[0])
	if media == "" {
		media = "application/json"
	}
	return resp.StatusCode, media, respBody, nil
}

// ── Trip external services (app/journey_maps.py & app/trips.py) ─────────────

type TripPoint struct {
	Lng float64 `json:"lng"`
	Lat float64 `json:"lat"`
}

func (p TripPoint) pair() string {
	return fmt.Sprintf("%.6f,%.6f", p.Lng, p.Lat)
}

func validTripPoint(p TripPoint) bool {
	return !math.IsNaN(p.Lng) && !math.IsInf(p.Lng, 0) && p.Lng >= -180 && p.Lng <= 180 &&
		!math.IsNaN(p.Lat) && !math.IsInf(p.Lat, 0) && p.Lat >= -90 && p.Lat <= 90
}

func amapBaseURL() string {
	if base := strings.TrimSpace(os.Getenv("AMAP_API_BASE")); base != "" {
		return strings.TrimRight(base, "/")
	}
	return defaultAmapURL
}

func amapGetJSON(ctx context.Context, path string, params url.Values, missingMsg, failMsg string) (map[string]any, error) {
	key := strings.TrimSpace(os.Getenv("AMAP_WEB_KEY"))
	if key == "" {
		return nil, &DomainError{Status: 503, Detail: missingMsg}
	}
	q := url.Values{}
	q.Set("key", key)
	for k, vs := range params {
		for _, v := range vs {
			q.Add(k, v)
		}
	}
	fullURL := amapBaseURL() + "/" + strings.TrimLeft(path, "/") + "?" + q.Encode()
	reqCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, fullURL, nil)
	if err != nil {
		return nil, &DomainError{Status: 502, Detail: failMsg}
	}
	client := &http.Client{
		Timeout: 12 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, &DomainError{Status: 502, Detail: failMsg}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, &DomainError{Status: 502, Detail: failMsg}
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, amapMaxBody+1))
	if err != nil || len(raw) > amapMaxBody {
		return nil, &DomainError{Status: 502, Detail: failMsg}
	}
	var data map[string]any
	if err := json.Unmarshal(raw, &data); err != nil || data == nil {
		return nil, &DomainError{Status: 502, Detail: failMsg}
	}
	if fmt.Sprint(data["status"]) != "1" {
		return nil, &DomainError{Status: 502, Detail: failMsg}
	}
	return data, nil
}

// TripRoad implements POST /api/trips/road.
func (s *Service) TripRoad(ctx context.Context, clientIP string, nowSec float64, origin, dest TripPoint, mode string) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "trip-road", clientIP, 60, 300, nowSec); err != nil {
		return nil, err
	}
	amapMode, ok := tripRoadModes[mode]
	if !ok || !validTripPoint(origin) || !validTripPoint(dest) {
		return nil, errValidation("输入有误，请检查后重试")
	}
	params := url.Values{}
	params.Set("origin", origin.pair())
	params.Set("destination", dest.pair())
	params.Set("show_fields", "cost,polyline")
	data, err := amapGetJSON(ctx, "v5/direction/"+amapMode, params, "尚未配置高德 Web 服务", "高德服务暂时不可用，请检查权限或稍后重试")
	if err != nil {
		return nil, err
	}
	badRoad := &DomainError{Status: 502, Detail: "该路段没有完整的道路结果，请调整坐标或出行方式"}
	route, _ := data["route"].(map[string]any)
	paths, _ := route["paths"].([]any)
	if len(paths) == 0 {
		return nil, badRoad
	}
	first, _ := paths[0].(map[string]any)
	cost, _ := first["cost"].(map[string]any)
	metersF, ok1 := pyNumber(first["distance"])
	if !ok1 {
		if sv, ok := first["distance"].(string); ok {
			if parsed, perr := strconv.ParseFloat(sv, 64); perr == nil {
				metersF, ok1 = parsed, true
			}
		}
	}
	secondsF, ok2 := pyNumber(cost["duration"])
	if !ok2 {
		if sv, ok := cost["duration"].(string); ok {
			if parsed, perr := strconv.ParseFloat(sv, 64); perr == nil {
				secondsF, ok2 = parsed, true
			}
		}
	}
	meters, seconds := int(metersF), int(secondsF)
	if !ok1 || !ok2 || meters <= 0 || meters > 50_000_000 || seconds <= 0 || seconds > 604800 {
		return nil, badRoad
	}
	steps, _ := first["steps"].([]any)
	points := make([]TripPoint, 0, len(steps)*4)
	for _, st := range steps {
		sm, ok := st.(map[string]any)
		if !ok {
			return nil, badRoad
		}
		poly, ok := sm["polyline"].(string)
		if !ok {
			return nil, badRoad
		}
		for _, pair := range strings.Split(strings.TrimRight(poly, ";"), ";") {
			parts := strings.Split(pair, ",")
			if len(parts) != 2 {
				return nil, badRoad
			}
			lng, e1 := strconv.ParseFloat(parts[0], 64)
			lat, e2 := strconv.ParseFloat(parts[1], 64)
			if e1 != nil || e2 != nil {
				return nil, badRoad
			}
			pt := TripPoint{Lng: lng, Lat: lat}
			if !validTripPoint(pt) {
				return nil, badRoad
			}
			if len(points) == 0 || points[len(points)-1] != pt {
				points = append(points, pt)
			}
			if len(points) > 50000 {
				return nil, badRoad
			}
		}
	}
	if len(points) < 2 {
		return nil, badRoad
	}
	return map[string]any{
		"meters":  meters,
		"seconds": seconds,
		"points":  points,
	}, nil
}

// TripWeather implements POST /api/trips/weather.
func (s *Service) TripWeather(ctx context.Context, clientIP string, nowSec float64, city string) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "trip-weather", clientIP, 30, 300, nowSec); err != nil {
		return nil, err
	}
	if !cityCodeRe.MatchString(city) {
		return nil, errValidation("输入有误，请检查后重试")
	}
	params := url.Values{}
	params.Set("city", city)
	params.Set("extensions", "all")
	data, err := amapGetJSON(ctx, "v3/weather/weatherInfo", params, "尚未配置高德 Web 服务", "高德服务暂时不可用，请检查权限或稍后重试")
	if err != nil {
		return nil, err
	}
	badWeather := &DomainError{Status: 502, Detail: "暂无该地区天气预报"}
	forecasts, _ := data["forecasts"].([]any)
	if len(forecasts) == 0 {
		return nil, badWeather
	}
	area, _ := forecasts[0].(map[string]any)
	casts, _ := area["casts"].([]any)
	if len(casts) == 0 {
		return nil, badWeather
	}
	days := make([]map[string]string, 0, 4)
	for i, c := range casts {
		if i >= 4 {
			break
		}
		cm, ok := c.(map[string]any)
		if !ok {
			return nil, badWeather
		}
		item := make(map[string]string, 5)
		for _, k := range []string{"date", "dayweather", "nightweather", "daytemp", "nighttemp"} {
			v, exists := cm[k]
			if !exists {
				return nil, badWeather
			}
			item[k] = truncateRunes(fmt.Sprint(v), 30)
		}
		days = append(days, item)
	}
	if len(days) == 0 {
		return nil, badWeather
	}
	return map[string]any{
		"city": truncateRunes(fmt.Sprint(area["city"]), 60),
		"days": days,
	}, nil
}

// TripPlaces implements POST /api/trips/places.
func (s *Service) TripPlaces(ctx context.Context, clientIP string, nowSec float64, keyword string) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "trip-places", clientIP, 60, 300, nowSec); err != nil {
		return nil, err
	}
	n := utf8.RuneCountInString(keyword)
	if n < 1 || n > 80 {
		return nil, errValidation("输入有误，请检查后重试")
	}
	params := url.Values{}
	params.Set("keywords", keyword)
	params.Set("offset", "8")
	params.Set("page", "1")
	data, err := amapGetJSON(ctx, "v3/place/text", params, "尚未配置高德 Web 服务，可手动输入经纬度", "地点搜索暂时不可用，请检查高德服务或手动输入坐标")
	if err != nil {
		return nil, err
	}
	badPlaces := &DomainError{Status: 502, Detail: "地点搜索暂时不可用，请检查高德服务或手动输入坐标"}
	pois, ok := data["pois"].([]any)
	if !ok {
		return nil, badPlaces
	}
	options := make([]map[string]any, 0, 8)
	for i, p := range pois {
		if i >= 8 {
			break
		}
		pm, ok := p.(map[string]any)
		if !ok {
			return nil, badPlaces
		}
		locStr := stringOrEmpty(pm["location"])
		if locStr == "" {
			continue
		}
		parts := strings.Split(locStr, ",")
		if len(parts) != 2 {
			return nil, badPlaces
		}
		lng, e1 := strconv.ParseFloat(parts[0], 64)
		lat, e2 := strconv.ParseFloat(parts[1], 64)
		if e1 != nil || e2 != nil {
			return nil, badPlaces
		}
		if lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180 {
			name, ok := pm["name"].(string)
			if !ok {
				return nil, badPlaces
			}
			addr := stringOrEmpty(pm["cityname"]) + stringOrEmpty(pm["adname"]) + stringOrEmpty(pm["address"])
			options = append(options, map[string]any{
				"name":    name,
				"adcode":  stringOrEmpty(pm["adcode"]),
				"address": addr,
				"lat":     lat,
				"lng":     lng,
			})
		}
	}
	return map[string]any{"places": options}, nil
}

// TravelPromptInput mirrors app/trips.py:TravelPrompt.
type TravelPromptInput struct {
	Destination  string   `json:"destination"`
	Days         int      `json:"days"`
	Preference   string   `json:"preference"`
	Stage        *string  `json:"stage,omitempty"`
	TotalDays    int      `json:"total_days"`
	Offset       int      `json:"offset"`
	Route        string   `json:"route"`
	PreviousStop string   `json:"previous_stop"`
	Visited      []string `json:"visited"`
	Departure    string   `json:"departure"`
}

func tripEndpoint(rawURL string) (string, error) {
	if strings.ContainsAny(rawURL, " \t\r\n") {
		return "", &DomainError{Status: 503, Detail: "请检查 TRIP_AI_URL，需填写有效的 HTTPS 接口地址"}
	}
	u, err := url.Parse(rawURL)
	allowHTTP := os.Getenv("TRIP_AI_ALLOW_HTTP") == "1"
	schemeOK := strings.ToLower(u.Scheme) == "https" || (allowHTTP && strings.ToLower(u.Scheme) == "http")
	if err != nil || !schemeOK || u.Hostname() == "" || u.User != nil || u.Fragment != "" || u.Port() == "0" {
		return "", &DomainError{Status: 503, Detail: "请检查 TRIP_AI_URL，需填写有效的 HTTPS 接口地址"}
	}
	p := strings.TrimRight(u.Path, "/")
	if p == "" || strings.HasSuffix(p, "/v1") {
		if p == "" {
			p = "/v1"
		}
		u.Path = p + "/chat/completions"
		return u.String(), nil
	}
	if strings.HasSuffix(p, "/responses") || strings.HasSuffix(p, "/messages") {
		return "", &DomainError{Status: 503, Detail: "旅记 AI 需要 Chat Completions 接口，请检查 TRIP_AI_URL"}
	}
	return rawURL, nil
}

func tripUpstreamError(status int, code string) error {
	var msg string
	switch {
	case code == "insufficient_quota" || code == "insufficient_balance" || status == 402:
		msg = "AI 服务额度不足，请检查账户余额和配额"
	case status == 401 || status == 403 || code == "invalid_api_key" || code == "authentication_error":
		msg = "AI 服务拒绝授权，请检查密钥和模型访问权限"
	case code == "model_not_found" || code == "invalid_model":
		msg = "AI 模型不可用，请检查 TRIP_AI_MODEL 和模型权限"
	case status == 429:
		msg = "AI 服务请求受限，请稍后再试或检查配额"
	case status == 408 || status == 504:
		return &DomainError{Status: 504, Detail: "AI 服务响应超时，请减少规划天数后再试"}
	case status == 404 || status == 405 || (status >= 300 && status < 400):
		msg = "AI 接口地址或模型不匹配，请检查 Chat Completions 路径和模型名"
	case status == 400 || status == 422:
		msg = "AI 服务拒绝请求，请检查模型名称和 Chat Completions 兼容性"
	default:
		msg = "AI 服务暂时不可用，请稍后再试"
	}
	if status >= 300 {
		msg += fmt.Sprintf("（上游 %d）", status)
	}
	return &DomainError{Status: 502, Detail: msg}
}

func parseTripJSONBody(raw string) (any, error) {
	s := strings.TrimLeft(raw, "\ufeff \r\n\t")
	s = thinkBlockRe.ReplaceAllString(s, "")
	s = strings.TrimSpace(s)
	if !strings.HasPrefix(s, "{") && !strings.HasPrefix(s, "[") && strings.Count(s, "```") == 2 {
		if m := singleCodeBlockRe.FindStringSubmatch(s); len(m) >= 2 {
			s = m[1]
		}
	}
	var out any
	if err := json.Unmarshal([]byte(s), &out); err != nil {
		return nil, &DomainError{Status: 502, Detail: "AI 行程格式有误，请重试或减少规划天数"}
	}
	return out, nil
}

func boundedIntVal(v any, upper, def int) int {
	switch x := v.(type) {
	case float64:
		if x == math.Trunc(x) && x >= 0 && x <= float64(upper) {
			return int(x)
		}
	case int:
		if x >= 0 && x <= upper {
			return x
		}
	}
	return def
}

func boundedOptIntPtr(v any, upper int) *int {
	if v == nil {
		return nil
	}
	switch x := v.(type) {
	case float64:
		if x == math.Trunc(x) && x >= 0 && x <= float64(upper) {
			n := int(x)
			return &n
		}
	case int:
		if x >= 0 && x <= upper {
			n := x
			return &n
		}
	}
	return nil
}

func parseTripOutline(raw string, totalDays int) (map[string]any, error) {
	payload, err := parseTripJSONBody(raw)
	if err != nil {
		return nil, err
	}
	bad := &DomainError{Status: 502, Detail: "AI 总路线不完整，请重试生成路线"}
	pm, ok := payload.(map[string]any)
	if !ok {
		return nil, bad
	}
	routeRaw, ok := pm["route"].([]any)
	want := (totalDays + 6) / 7
	if !ok || len(routeRaw) != want {
		return nil, bad
	}
	out := make([]string, 0, want)
	for _, r := range routeRaw {
		s, ok := r.(string)
		if !ok {
			return nil, bad
		}
		s = strings.TrimSpace(s)
		rc := utf8.RuneCountInString(s)
		if rc < 1 || rc > 100 {
			return nil, bad
		}
		out = append(out, s)
	}
	return map[string]any{"route": out}, nil
}

func parseTripStops(raw string, days int) (map[string]any, error) {
	bad := &DomainError{Status: 502, Detail: "AI 行程格式有误，请重试或减少规划天数"}
	payload, err := parseTripJSONBody(raw)
	if err != nil {
		return nil, err
	}
	var rows []any
	if pm, ok := payload.(map[string]any); ok {
		rr, ok := pm["stops"].([]any)
		if !ok {
			return nil, bad
		}
		rows = rr
	} else if rr, ok := payload.([]any); ok {
		rows = rr
	} else {
		return nil, bad
	}
	if len(rows) < 1 || len(rows) > 6*days {
		return nil, bad
	}

	type parsedStop struct {
		day  int
		time string
		data map[string]any
	}
	stops := make([]parsedStop, 0, len(rows))
	presentDays := make(map[int]bool, days)
	for _, item := range rows {
		rm, ok := item.(map[string]any)
		if !ok {
			return nil, bad
		}
		var day int
		switch dv := rm["day"].(type) {
		case float64:
			if dv != math.Trunc(dv) {
				return nil, bad
			}
			day = int(dv)
		case string:
			ds := strings.TrimSpace(dv)
			if !oneTwoDigitsRe.MatchString(ds) {
				return nil, bad
			}
			day, _ = strconv.Atoi(ds)
		default:
			return nil, bad
		}
		if day < 1 || day > days {
			return nil, bad
		}
		tStr, ok := rm["time"].(string)
		if !ok {
			return nil, bad
		}
		tStr = strings.ReplaceAll(strings.TrimSpace(tStr), "：", ":")
		if singleDigitTimeRe.MatchString(tStr) {
			tStr = "0" + tStr
		}
		if !validClockHHMMRe.MatchString(tStr) {
			return nil, bad
		}
		nameStr, ok := rm["name"].(string)
		if !ok {
			return nil, bad
		}
		nameStr = strings.TrimSpace(nameStr)
		if nc := utf8.RuneCountInString(nameStr); nc < 1 || nc > 80 {
			return nil, bad
		}
		noteStr := ""
		if nv, exists := rm["note"]; exists && nv != nil {
			ns, ok := nv.(string)
			if !ok {
				return nil, bad
			}
			noteStr = strings.TrimSpace(ns)
			if utf8.RuneCountInString(noteStr) > 1000 {
				return nil, bad
			}
		}
		mode := stringOrEmpty(rm["mode"])
		if !aiStopModes[mode] {
			mode = "默认"
		}
		stay := boundedIntVal(rm["stay"], 1440, 0)
		est := boundedOptIntPtr(rm["estimate_cents"], 10_000_000_000)
		minutes := boundedIntVal(rm["minutes"], 10080, 0)

		var estVal any
		if est != nil {
			estVal = *est
		}
		entry := map[string]any{
			"uid":   store.NewUUIDHex(),
			"type":  "stop",
			"name":  nameStr,
			"day":   day,
			"time":  tStr,
			"note":  noteStr,
			"done":  false,
			"photo": "",
			"lat":   nil,
			"lng":   nil,
			"cents": 0,
			"visit": map[string]any{
				"kind":        "地点",
				"stay":        stay,
				"estimate":    estVal,
				"per_person":  false,
				"locked":      false,
				"source":      "AI",
				"booking":     "无",
				"nights":      0,
				"deadline":    "",
				"code":        "",
				"alternative": "",
			},
			"leg": map[string]any{
				"mode":     mode,
				"minutes":  minutes,
				"buffer":   0,
				"estimate": nil,
				"km":       0,
			},
		}
		presentDays[day] = true
		stops = append(stops, parsedStop{day: day, time: tStr, data: entry})
	}
	var missing []string
	for d := 1; d <= days; d++ {
		if !presentDays[d] {
			missing = append(missing, strconv.Itoa(d))
		}
	}
	if len(missing) > 0 {
		return nil, &DomainError{Status: 502, Detail: fmt.Sprintf("AI 未安排第 %s 天，请减少天数分段生成", strings.Join(missing, "、"))}
	}
	sort.SliceStable(stops, func(i, j int) bool {
		if stops[i].day != stops[j].day {
			return stops[i].day < stops[j].day
		}
		return stops[i].time < stops[j].time
	})
	out := make([]map[string]any, len(stops))
	for i, s := range stops {
		out[i] = s.data
	}
	return map[string]any{"stops": out}, nil
}

// TripPlan implements POST /api/trips/plan.
func (s *Service) TripPlan(ctx context.Context, clientIP string, nowSec float64, in TravelPromptInput) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "trip-plan", clientIP, 6, 300, nowSec); err != nil {
		return nil, err
	}
	// Validate TravelPrompt bounds
	dn := utf8.RuneCountInString(in.Destination)
	if dn < 1 || dn > 80 || in.Days < 1 || in.Days > 7 ||
		utf8.RuneCountInString(in.Preference) > 1600 ||
		in.TotalDays < 1 || in.TotalDays > 366 || in.Offset < 0 || in.Offset > 365 ||
		utf8.RuneCountInString(in.Route) > 6000 || utf8.RuneCountInString(in.PreviousStop) > 80 ||
		len(in.Visited) > 100 || utf8.RuneCountInString(in.Departure) > 10 {
		return nil, errValidation("输入有误，请检查后重试")
	}
	for _, v := range in.Visited {
		if utf8.RuneCountInString(v) > 80 {
			return nil, errValidation("输入有误，请检查后重试")
		}
	}
	stage := ""
	if in.Stage != nil {
		stage = *in.Stage
		if stage != "outline" && stage != "segment" {
			return nil, errValidation("输入有误，请检查后重试")
		}
	}

	key := strings.TrimSpace(os.Getenv("TRIP_AI_KEY"))
	rawURL := strings.TrimSpace(os.Getenv("TRIP_AI_URL"))
	modelName := strings.TrimSpace(os.Getenv("TRIP_AI_MODEL"))
	if key == "" || rawURL == "" || modelName == "" {
		return nil, &DomainError{Status: 503, Detail: "请先在服务端配置旅记 AI 地址、模型和密钥"}
	}
	endpoint, err := tripEndpoint(rawURL)
	if err != nil {
		return nil, err
	}
	if strings.HasPrefix(strings.ToLower(key), "bearer ") {
		key = strings.TrimSpace(key[7:])
	}
	for _, r := range key {
		if r < 0x21 || r > 0x7e {
			return nil, &DomainError{Status: 503, Detail: "请检查旅记 AI 密钥是否包含多余字符"}
		}
	}

	instruction := "你是双人旅行规划师。仅按用户提供的目的地、天数和偏好设计顺路的日程，" +
		"每天2至4站，地点写城市和具体名称，备注给出实用建议，勿编造预订、票价。" +
		"可选字段 mode 为到达该站交通方式，minutes 为路程分钟，stay 为停留分钟，" +
		"estimate_cents 仅在有可靠依据时给出地点双人总费用估值（人民币分整数），未知省略。" +
		"避开用户已固定的时段，不重复安排已有预订。" +
		`只返回 JSON 对象，格式 {"stops":[{"day":1,"time":"09:00","name":"地名","note":"建议"}]}。` +
		"day 是从1开始的整数，覆盖每一天，时间为24小时制 HH:mm，名称最多80字，备注最多200字。"
	if stage == "outline" {
		count := (in.TotalDays + 6) / 7
		instruction = "为两个人设计连贯、不折返的整体路线，根据总天数 total_days 和双方偏好分配城市及区域。" +
			fmt.Sprintf("从出发日开始每7天一段，最后一段可不足7天，严格输出 %d 段，每段用100字内概述起终点与沿途区域。", count) +
			`只返回 JSON，格式 {"route":["第一段路线","第二段路线"]}。`
	} else if stage == "segment" {
		wantDays := in.TotalDays - in.Offset
		if wantDays > 7 {
			wantDays = 7
		}
		if in.Offset%7 != 0 || in.Days != wantDays || strings.TrimSpace(in.Route) == "" {
			return nil, errValidation("规划范围超出旅行日期")
		}
		instruction += fmt.Sprintf(
			"整趟旅行%d天，按 route 中的顺序执行第%d段，对应全程第%d至%d天。输出 day 仍从 1 到 %d。从 previous_stop 附近接续，避免重复 visited 中的地点。",
			in.TotalDays, in.Offset/7+1, in.Offset+1, in.Offset+in.Days, in.Days,
		)
	}

	var prompt map[string]any
	if stage != "" {
		visited := in.Visited
		if visited == nil {
			visited = []string{}
		}
		prompt = map[string]any{
			"destination":   in.Destination,
			"preference":    in.Preference,
			"stage":         stage,
			"total_days":    in.TotalDays,
			"offset":        in.Offset,
			"route":         in.Route,
			"previous_stop": in.PreviousStop,
			"visited":       visited,
			"departure":     in.Departure,
		}
		if stage != "outline" {
			prompt["days"] = in.Days
		}
	} else {
		prompt = map[string]any{
			"destination": in.Destination,
			"days":        in.Days,
			"preference":  in.Preference,
		}
	}
	userJSON, _ := marshalCompactNoEscape(prompt)
	reqPayload, _ := json.Marshal(map[string]any{
		"model": modelName,
		"messages": []map[string]string{
			{"role": "system", "content": instruction},
			{"role": "user", "content": userJSON},
		},
	})

	reqCtx, cancel := context.WithTimeout(ctx, 48*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, endpoint, bytes.NewReader(reqPayload))
	if err != nil {
		return nil, &DomainError{Status: 503, Detail: "请检查旅记 AI 接口地址"}
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	client := &http.Client{
		Timeout: 45 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) || os.IsTimeout(err) {
			return nil, &DomainError{Status: 504, Detail: "等待 AI 服务超时，请减少规划天数后再试"}
		}
		return nil, &DomainError{Status: 502, Detail: "服务器无法连接 AI 服务，请检查网络、域名和 HTTPS 证书"}
	}
	defer resp.Body.Close()
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 8*1024*1024))
	if err != nil {
		return nil, &DomainError{Status: 502, Detail: "AI 返回结构不匹配，请确认接口支持 Chat Completions"}
	}
	var data map[string]any
	if jerr := json.Unmarshal(respBytes, &data); jerr != nil {
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, tripUpstreamError(resp.StatusCode, "")
		}
		return nil, &DomainError{Status: 502, Detail: "AI 接口未返回 JSON，请检查是否填成了网页地址"}
	}
	if errObj, hasErr := data["error"]; (hasErr && errObj != nil) || resp.StatusCode < 200 || resp.StatusCode >= 300 {
		code := ""
		if em, ok := errObj.(map[string]any); ok {
			code = stringOrEmpty(em["code"])
			if code == "" {
				code = stringOrEmpty(em["type"])
			}
		}
		return nil, tripUpstreamError(resp.StatusCode, code)
	}
	choices, _ := data["choices"].([]any)
	if len(choices) == 0 {
		return nil, &DomainError{Status: 502, Detail: "AI 返回结构不匹配，请确认接口支持 Chat Completions"}
	}
	first, _ := choices[0].(map[string]any)
	reason := stringOrEmpty(first["finish_reason"])
	if reason == "length" {
		return nil, &DomainError{Status: 502, Detail: "AI 输出达到长度上限，请减少规划天数或缩短偏好"}
	}
	msg, _ := first["message"].(map[string]any)
	if reason == "content_filter" || isTruthy(msg["refusal"]) {
		return nil, &DomainError{Status: 502, Detail: "模型未接受本次规划，请调整目的地或旅行偏好"}
	}
	var rawContent string
	switch cv := msg["content"].(type) {
	case string:
		rawContent = cv
	case []any:
		var b strings.Builder
		for _, part := range cv {
			if pm, ok := part.(map[string]any); ok && stringOrEmpty(pm["type"]) == "text" {
				b.WriteString(stringOrEmpty(pm["text"]))
			}
		}
		rawContent = b.String()
	default:
		return nil, &DomainError{Status: 502, Detail: "AI 返回结构不匹配，请确认接口支持 Chat Completions"}
	}
	if strings.TrimSpace(rawContent) == "" {
		return nil, &DomainError{Status: 502, Detail: "模型未返回行程正文，请检查模型输出设置"}
	}
	if stage == "outline" {
		return parseTripOutline(rawContent, in.TotalDays)
	}
	return parseTripStops(rawContent, in.Days)
}
