package service

import (
	"fmt"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

var (
	widgetKnownCaps = map[string]bool{
		"browse": true, "home": true, "search": true, "detail": true, "playback": true,
	}
	widgetNetworkModes = map[string]string{
		"direct":           "服务器直连",
		"mobile":           "手机端直连",
		"proxy_suggested":  "建议海外代理",
		"proxy_configured": "海外代理已配置",
	}
	widgetNetworkShort = map[string]string{
		"direct":           "直连",
		"mobile":           "手机直连",
		"proxy_suggested":  "需代理",
		"proxy_configured": "已配代理",
	}
	widgetNetworkRoles = map[string]string{
		"required_metadata":      "服务端必须取到内容",
		"reference_connectivity": "服务端仅作参考",
	}
	widgetCheckKeys       = []string{"basic", "server", "client", "playback"}
	widgetCheckStates     = map[string]bool{"passed": true, "warning": true, "failed": true, "not_checked": true}
	widgetNetworkStatuses = map[string]bool{"passed": true, "warning": true, "failed": true}

	widgetProviderCapRe = regexp.MustCompile(`^provider:([A-Za-z0-9_-]{1,32})@\d+$`)
	widgetSecretRe      = regexp.MustCompile(`(?i)[a-zA-Z][a-zA-Z0-9+.\-]*://\S+|\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b|\b(?:[a-z0-9\-]+\.)+[a-z]{2,6}\b|\b[\w.%+\-]+@[\w.\-]+\.\w{2,}\b|\b(?:password|passwd|pwd|token|secret|auth|proxy)\s*[=:]\s*\S+`)
	widgetMultiSpaceRe  = regexp.MustCompile(`\s{2,}`)

	widgetURLKeys     = []string{"streamUrl", "videoUrl", "video_url", "url", "path", "link", "mediaUrl"}
	widgetResolveKeys = []string{"resolveUrl", "resolve_url", "resolve"}
	widgetNumKeys     = []string{"episodeNumber", "episode_number", "episode", "ep"}
	widgetTitleKeys   = []string{"title", "name"}
)

func widgetText(value any, limit int, def string) string {
	if value == nil {
		return def
	}
	var s string
	switch v := value.(type) {
	case map[string]any, []any, []string, map[string]string:
		return def
	case string:
		s = v
	case bool:
		if v {
			s = "True"
		} else {
			s = "False"
		}
	case int:
		s = strconv.Itoa(v)
	case int64:
		s = strconv.FormatInt(v, 10)
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return def
		}
		if v == math.Trunc(v) {
			s = strconv.FormatInt(int64(v), 10)
		} else {
			s = strconv.FormatFloat(v, 'f', -1, 64)
		}
	default:
		s = fmt.Sprint(v)
	}
	s = strings.TrimSpace(s)
	if s == "" {
		return def
	}
	if limit > 0 {
		return truncStr(s, limit)
	}
	return s
}

func widgetInt(value any, def *int) *int {
	if value == nil {
		return def
	}
	if _, isBool := value.(bool); isBool {
		return def
	}
	switch v := value.(type) {
	case int:
		n := v
		return &n
	case int64:
		n := int(v)
		return &n
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return def
		}
		n := int(v)
		return &n
	default:
		f, err := strconv.ParseFloat(strings.TrimSpace(fmt.Sprint(v)), 64)
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return def
		}
		n := int(f)
		return &n
	}
}

func widgetIntVal(value any, def int) int {
	p := widgetInt(value, &def)
	if p == nil {
		return def
	}
	return *p
}

func widgetPick(src map[string]any, limit int, def string, keys ...string) string {
	if src == nil {
		return def
	}
	for _, k := range keys {
		if v, exists := src[k]; exists {
			if got := widgetText(v, limit, ""); got != "" {
				return got
			}
		}
	}
	return def
}

func widgetNormCaps(raw any) []string {
	list, ok := raw.([]any)
	if !ok {
		return []string{}
	}
	out := make([]string, 0, len(list))
	seen := map[string]bool{}
	for _, item := range list {
		capName := strings.ToLower(widgetText(item, 24, ""))
		if capName != "" && widgetKnownCaps[capName] && !seen[capName] {
			seen[capName] = true
			out = append(out, capName)
		}
	}
	return out
}

func widgetCategory(raw any) map[string]any {
	m, ok := raw.(map[string]any)
	if !ok || m == nil {
		return nil
	}
	cid := widgetText(m["id"], 40, "")
	if cid == "" {
		return nil
	}
	title := widgetText(m["title"], 20, "")
	if title == "" {
		title = widgetText(m["name"], 20, cid)
	}
	return map[string]any{"id": cid, "title": title}
}

func widgetCategories(raw any) []map[string]any {
	list, ok := raw.([]any)
	if !ok {
		return []map[string]any{}
	}
	out := make([]map[string]any, 0, len(list))
	seen := map[string]bool{}
	for _, item := range list {
		cat := widgetCategory(item)
		if cat == nil {
			continue
		}
		cid := cat["id"].(string)
		if !seen[cid] {
			seen[cid] = true
			out = append(out, cat)
		}
	}
	return out
}

func widgetProvider(raw any) map[string]any {
	m, ok := raw.(map[string]any)
	if !ok || m == nil {
		return nil
	}
	pid := widgetText(m["id"], 0, "")
	if pid == "" || !dramaProviderRe.MatchString(pid) {
		return nil
	}
	title := widgetText(m["title"], 24, "")
	if title == "" {
		title = widgetText(m["name"], 24, pid)
	}
	desc := widgetText(m["description"], 80, "")
	if desc == "" {
		desc = widgetText(m["desc"], 80, "")
	}
	icon := widgetText(m["icon"], 300, "")
	if icon == "" {
		icon = widgetText(m["iconUrl"], 300, "")
	}
	rawCaps := m["capabilities"]
	if rawCaps == nil {
		rawCaps = m["caps"]
	}
	return map[string]any{
		"id":         pid,
		"title":      title,
		"version":    widgetText(m["version"], 16, ""),
		"desc":       desc,
		"icon":       icon,
		"caps":       widgetNormCaps(rawCaps),
		"categories": widgetCategories(m["categories"]),
	}
}

func widgetProviders(payload map[string]any) []map[string]any {
	if payload == nil {
		return []map[string]any{}
	}
	list, _ := payload["providers"].([]any)
	out := make([]map[string]any, 0, len(list))
	seen := map[string]bool{}
	for _, item := range list {
		one := widgetProvider(item)
		if one == nil {
			continue
		}
		pid := one["id"].(string)
		if !seen[pid] {
			seen[pid] = true
			out = append(out, one)
		}
	}
	return out
}

func widgetCapContract(caps []string) string {
	for _, one := range caps {
		if m := widgetProviderCapRe.FindStringSubmatch(widgetText(one, 64, "")); len(m) == 2 {
			return m[1]
		}
	}
	return ""
}

func widgetComponent(raw any) map[string]any {
	m, ok := raw.(map[string]any)
	if !ok || m == nil {
		return nil
	}
	cid := widgetText(m["id"], 0, "")
	if cid == "" || !dramaProviderRe.MatchString(cid) {
		return nil
	}
	caps := []string{}
	seenCap := map[string]bool{}
	if rawCaps, ok := m["backendCapabilities"].([]any); ok {
		for _, c := range rawCaps {
			cs := widgetText(c, 64, "")
			if cs != "" && !seenCap[cs] {
				seenCap[cs] = true
				caps = append(caps, cs)
			}
		}
	}
	artifacts, _ := m["artifacts"].(map[string]any)
	local, _ := m["local"].(map[string]any)
	title := widgetText(m["title"], 24, "")
	if title == "" {
		title = widgetText(m["name"], 24, "")
	}
	if title == "" && local != nil {
		title = widgetText(local["title"], 24, "")
	}
	if title == "" {
		title = cid
	}
	desc := widgetText(m["description"], 80, "")
	if desc == "" {
		desc = widgetText(m["desc"], 80, "")
	}
	return map[string]any{
		"id":          cid,
		"title":       title,
		"version":     widgetText(m["version"], 16, ""),
		"desc":        desc,
		"backend":     widgetText(m["backendType"], 16, ""),
		"caps":        caps,
		"provider":    widgetCapContract(caps),
		"provider_so": artifacts != nil && toBoolAny(artifacts["provider"]),
	}
}

func widgetComponents(payload map[string]any) []map[string]any {
	if payload == nil {
		return []map[string]any{}
	}
	rows, _ := payload["components"].([]any)
	out := make([]map[string]any, 0, len(rows))
	seen := map[string]bool{}
	for _, item := range rows {
		one := widgetComponent(item)
		if one == nil {
			continue
		}
		cid := one["id"].(string)
		if !seen[cid] {
			seen[cid] = true
			out = append(out, one)
		}
	}
	return out
}

func widgetScrub(value any, limit int) string {
	out := widgetText(value, 0, "")
	if out == "" {
		return ""
	}
	out = widgetSecretRe.ReplaceAllString(out, "***")
	out = strings.TrimSpace(widgetMultiSpaceRe.ReplaceAllString(out, " "))
	if limit > 0 {
		return truncStr(out, limit)
	}
	return out
}

func widgetNetwork(raw map[string]any) map[string]any {
	if raw == nil {
		return map[string]any{}
	}
	mode := strings.ToLower(widgetText(raw["network_mode"], 32, ""))
	label, known := widgetNetworkModes[mode]
	checks := map[string]string{}
	if rc, ok := raw["checks"].(map[string]any); ok {
		for _, k := range widgetCheckKeys {
			one := rc[k]
			var state string
			if om, ok := one.(map[string]any); ok {
				state = strings.ToLower(widgetText(om["status"], 16, ""))
			} else {
				state = strings.ToLower(widgetText(one, 16, ""))
			}
			if widgetCheckStates[state] {
				checks[k] = state
			}
		}
	}
	role := strings.ToLower(widgetText(raw["server_check_role"], 32, ""))
	if _, ok := widgetNetworkRoles[role]; !ok {
		role = ""
	}
	status := strings.ToLower(widgetText(raw["status"], 16, ""))
	if !widgetNetworkStatuses[status] {
		status = ""
	}
	outMode := ""
	outShort := ""
	unknown := ""
	if known {
		outMode = mode
		outShort = widgetNetworkShort[mode]
	} else {
		label = widgetScrub(raw["network_text"], 16)
		if mode != "" {
			unknown = widgetScrub(mode, 24)
		}
	}
	if label == "" && len(checks) == 0 && status == "" && unknown == "" {
		return map[string]any{}
	}
	return map[string]any{
		"mode":    outMode,
		"label":   label,
		"short":   outShort,
		"unknown": unknown,
		"status":  status,
		"role":    role,
		"checks":  checks,
		"hint":    widgetScrub(raw["impact_hint"], 120),
		"stale":   toBoolAny(raw["historical"]),
	}
}

func widgetNets(payload map[string]any) map[string]map[string]any {
	out := map[string]map[string]any{}
	if payload == nil {
		return out
	}
	results, ok := payload["results"].(map[string]any)
	if !ok {
		return out
	}
	for pid, rawAny := range results {
		pid = widgetText(pid, 32, "")
		if pid == "" || !dramaProviderRe.MatchString(pid) {
			continue
		}
		if rawMap, ok := rawAny.(map[string]any); ok {
			if one := widgetNetwork(rawMap); len(one) > 0 {
				out[pid] = one
			}
		}
	}
	return out
}

func isASCIIPrintable(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] > 0x7e {
			return false
		}
	}
	return true
}

func titleHeaderKey(k string) string {
	parts := strings.Split(strings.ToLower(k), "-")
	for i, p := range parts {
		if len(p) > 0 {
			parts[i] = strings.ToUpper(p[:1]) + p[1:]
		}
	}
	return strings.Join(parts, "-")
}

func widgetPosterRef(raw map[string]any) (string, map[string]string) {
	if raw == nil {
		return "", map[string]string{}
	}
	value := ""
	var ref map[string]any
	for _, k := range []string{"posterUrl", "poster_url", "poster", "posterPath", "coverUrl", "cover"} {
		entry := raw[k]
		if em, ok := entry.(map[string]any); ok {
			ref = em
			value = widgetText(em["url"], 4096, "")
		} else {
			ref = nil
			value = widgetText(entry, 4096, "")
		}
		if value != "" {
			break
		}
	}
	headers := map[string]string{}
	var layers []any
	layers = append(layers, raw["coverHeaders"], raw["posterHeaders"])
	if ref != nil {
		layers = append(layers, ref["headers"])
	}
	for _, l := range layers {
		lm, ok := l.(map[string]any)
		if !ok {
			continue
		}
		for k, v := range lm {
			kl := strings.ToLower(k)
			if kl != "referer" && kl != "origin" && kl != "user-agent" {
				continue
			}
			vs, ok := v.(string)
			if ok && isASCIIPrintable(vs) {
				if len(vs) > 512 {
					vs = vs[:512]
				}
				headers[titleHeaderKey(k)] = vs
			}
		}
	}
	return value, headers
}

func widgetItem(raw any) map[string]any {
	m, ok := raw.(map[string]any)
	if !ok || m == nil {
		return nil
	}
	iid := widgetPick(m, 160, "", "id", "mediaId")
	if iid == "" || strings.Contains(iid, "..") || !dramaItemIDRe.MatchString(iid) {
		return nil
	}
	title := widgetPick(m, 120, "", "title", "name")
	if title == "" {
		return nil
	}
	mediaType := strings.ToLower(widgetPick(m, 16, "", "mediaType", "media_type"))
	if mediaType != "movie" && mediaType != "tv" && mediaType != "series" && mediaType != "show" {
		mediaType = ""
	}
	poster, _ := widgetPosterRef(m)
	var rating any
	switch rv := m["rating"].(type) {
	case float64, int, int64:
		rating = rv
	}
	return map[string]any{
		"id":        iid,
		"title":     title,
		"poster":    poster,
		"remark":    widgetPick(m, 16, "", "remark", "note"),
		"desc":      widgetPick(m, 400, "", "description", "overview", "desc"),
		"mediaType": mediaType,
		"year":      widgetPick(m, 4, "", "year"),
		"rating":    rating,
	}
}

func widgetItems(rawList []any) []map[string]any {
	out := make([]map[string]any, 0, len(rawList))
	for _, raw := range rawList {
		if one := widgetItem(raw); one != nil {
			out = append(out, one)
		}
	}
	return out
}

func widgetPageMeta(payload map[string]any, fallbackPage int) map[string]any {
	page := widgetIntVal(payload["page"], fallbackPage)
	if page == 0 {
		page = fallbackPage
	}
	pageCount := widgetIntVal(payload["pageCount"], 0)
	if pageCount < 0 {
		pageCount = 0
	}
	total := widgetIntVal(payload["total"], 0)
	if total < 0 {
		total = 0
	}
	return map[string]any{
		"page":      page,
		"pageCount": pageCount,
		"total":     total,
	}
}

func widgetMediaCandidates(raw map[string]any) []string {
	if raw == nil {
		return nil
	}
	urls := make([]string, 0, 8)
	for _, k := range append(append([]string{}, widgetURLKeys...), "playUrl", "play_url") {
		if u := widgetPick(raw, 8192, "", k); u != "" {
			urls = append(urls, u)
		}
	}
	var srcRaw any = raw["playSources"]
	if srcRaw == nil {
		srcRaw = raw["play_sources"]
	}
	if srcList, ok := srcRaw.([]any); ok {
		var rows []map[string]any
		for _, v := range srcList {
			if vm, ok := v.(map[string]any); ok {
				rows = append(rows, vm)
			}
		}
		sort.SliceStable(rows, func(i, j int) bool {
			di := toBoolAny(rows[i]["isDefault"]) || toBoolAny(rows[i]["is_default"])
			dj := toBoolAny(rows[j]["isDefault"]) || toBoolAny(rows[j]["is_default"])
			return di && !dj
		})
		for _, row := range rows {
			if u := widgetPick(row, 8192, "", widgetURLKeys...); u != "" {
				urls = append(urls, u)
			}
		}
	}
	seen := map[string]bool{}
	out := make([]string, 0, 5)
	for _, u := range urls {
		if u != "" && !seen[u] {
			seen[u] = true
			out = append(out, u)
			if len(out) >= 5 {
				break
			}
		}
	}
	return out
}

type widgetEpisode struct {
	N          int
	Title      string
	URL        string
	Candidates []string
	Resolve    string
	Season     int
}

func widgetParseEpisode(raw any, ordinal, season int) (widgetEpisode, bool) {
	m, ok := raw.(map[string]any)
	if !ok || m == nil {
		return widgetEpisode{}, false
	}
	urls := widgetMediaCandidates(m)
	u := ""
	if len(urls) > 0 {
		u = urls[0]
	}
	resolve := widgetPick(m, 8192, "", widgetResolveKeys...)
	if u == "" && resolve == "" {
		return widgetEpisode{}, false
	}
	num := widgetIntVal(widgetPick(m, 0, "", widgetNumKeys...), ordinal)
	if num < 1 || num > dramaEpisodeMax {
		num = ordinal
	}
	return widgetEpisode{
		N:          num,
		Title:      widgetPick(m, 40, fmt.Sprintf("第%d集", num), widgetTitleKeys...),
		URL:        u,
		Candidates: urls,
		Resolve:    resolve,
		Season:     season,
	}, true
}

func widgetEpisodes(payload map[string]any) []widgetEpisode {
	if payload == nil {
		return nil
	}
	var out []widgetEpisode
	seen := map[[2]int]bool{}
	take := func(raw any, ordinal, season int) {
		ep, ok := widgetParseEpisode(raw, ordinal, season)
		if !ok {
			return
		}
		key := [2]int{ep.Season, ep.N}
		if seen[key] {
			return
		}
		seen[key] = true
		out = append(out, ep)
	}

	var seasons []any
	for _, k := range []string{"seasons", "seasonItems", "season_items"} {
		if l, ok := payload[k].([]any); ok {
			seasons = l
			break
		}
	}
	for idx, sRaw := range seasons {
		sm, ok := sRaw.(map[string]any)
		if !ok || sm == nil {
			continue
		}
		sNum := widgetIntVal(widgetPick(sm, 0, "", "seasonNumber", "season_number", "season"), idx+1)
		if sNum == 0 {
			sNum = idx + 1
		}
		var eps []any
		for _, k := range []string{"episodes", "episodeItems", "episode_items"} {
			if l, ok := sm[k].([]any); ok {
				eps = l
				break
			}
		}
		for ord, raw := range eps {
			take(raw, ord+1, sNum)
		}
	}

	if len(out) == 0 {
		for _, k := range []string{"episodeItems", "episode_items", "episodes"} {
			if flat, ok := payload[k].([]any); ok && len(flat) > 0 {
				for ord, raw := range flat {
					sNum := 1
					if rm, ok := raw.(map[string]any); ok {
						sNum = widgetIntVal(widgetPick(rm, 0, "", "seasonNumber", "season_number", "season"), 1)
						if sNum == 0 {
							sNum = 1
						}
					}
					take(raw, ord+1, sNum)
				}
				break
			}
		}
	}

	if len(out) == 0 {
		urls := widgetMediaCandidates(payload)
		u := ""
		if len(urls) > 0 {
			u = urls[0]
		}
		resolve := widgetPick(payload, 8192, "", widgetResolveKeys...)
		if u != "" || resolve != "" {
			num := widgetIntVal(widgetPick(payload, 0, "", widgetNumKeys...), 1)
			if num < 1 {
				num = 1
			}
			if num > dramaEpisodeMax {
				num = dramaEpisodeMax
			}
			sNum := widgetIntVal(widgetPick(payload, 0, "", "currentSeason", "current_season"), 1)
			if sNum == 0 {
				sNum = 1
			}
			out = append(out, widgetEpisode{
				N:          num,
				Title:      widgetPick(payload, 40, "正片", "currentEpisodeName", "episodeTitle"),
				URL:        u,
				Candidates: urls,
				Resolve:    resolve,
				Season:     sNum,
			})
		}
	}

	sort.Slice(out, func(i, j int) bool {
		if out[i].Season != out[j].Season {
			return out[i].Season < out[j].Season
		}
		return out[i].N < out[j].N
	})
	if len(out) > dramaEpisodeMax {
		out = out[:dramaEpisodeMax]
	}
	return out
}

type widgetDetailData struct {
	ID          string
	Title       string
	Poster      string
	PosterRef   string
	PosterHdrs  map[string]string
	Description string
	MediaType   string
	Episodes    []widgetEpisode
}

func widgetDetail(itemID string, payload map[string]any) *widgetDetailData {
	if payload == nil {
		return nil
	}
	eps := widgetEpisodes(payload)
	if len(eps) == 0 {
		return nil
	}
	mt := strings.ToLower(widgetPick(payload, 16, "", "mediaType", "media_type"))
	if mt == "" {
		mt = "tv"
	}
	pr, ph := widgetPosterRef(payload)
	return &widgetDetailData{
		ID:          widgetText(itemID, 160, ""),
		Title:       widgetPick(payload, 120, "未命名", "title", "name"),
		Poster:      pr,
		PosterRef:   pr,
		PosterHdrs:  ph,
		Description: widgetPick(payload, 600, "", "description", "overview"),
		MediaType:   mt,
		Episodes:    eps,
	}
}

func widgetPublicDetail(data *widgetDetailData) map[string]any {
	eps := make([]map[string]any, 0, len(data.Episodes))
	for _, e := range data.Episodes {
		eps = append(eps, map[string]any{"n": e.N, "title": e.Title})
	}
	return map[string]any{
		"id":          data.ID,
		"title":       data.Title,
		"poster":      data.Poster,
		"description": data.Description,
		"mediaType":   data.MediaType,
		"episodes":    eps,
	}
}
