package service

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	musicTrialMaxBytes = 950 * 1024
	musicMaxDLBytes    = 50 * 1024 * 1024
	musicGDStudioURL   = "https://music-api.gdstudio.xyz/api.php"
	musicITunesURL     = "https://itunes.apple.com/search"
	musicNeteasePCURL  = "https://music.163.com/api/cloudsearch/pc"
	musicNeteaseWebURL = "https://music.163.com/api/search/get/web"
	musicLRCLIBURL     = "https://lrclib.net/api/search"
	musicKuwoSearchURL = "https://search.kuwo.cn/r.s"
	musicKugouSrchURL  = "https://mobilecdn.kugou.com/api/v3/search/song"
)

var (
	musicCacheMu     sync.Mutex
	musicSearchCache = make(map[string]musicSearchCacheEntry)
	musicLyricsCache = make(map[string]musicLyricsCacheEntry)

	musicOuterIDRe   = regexp.MustCompile(`[?&]id=(\d+)`)
	musicHTMLTagRe   = regexp.MustCompile(`<[^>]+>`)
	musicDigitsRe    = regexp.MustCompile(`^[0-9]{1,20}$`)
	musicHex32Re     = regexp.MustCompile(`^[0-9a-fA-F]{32}$`)
	musicUnblockSrcs = []string{"kuwo", "joox", "kugou", "migu"}
)

type musicSearchCacheEntry struct {
	at       float64
	items    []map[string]any
	provider string
}

type musicLyricsCacheEntry struct {
	at  float64
	val map[string]any
}

func clearMusicCaches() {
	musicCacheMu.Lock()
	clear(musicSearchCache)
	clear(musicLyricsCache)
	musicCacheMu.Unlock()
}

func musicConfiguredOrigins(cfg map[string]any) map[string]bool {
	origins := make(map[string]bool)
	for _, raw := range []string{
		os.Getenv("MUSIC_API_BASE"),
		os.Getenv("MUSIC_GO_API_BASE"),
		os.Getenv("MUSIC_KUGOU_API_BASE"),
		stringOrEmpty(cfg["api_base"]),
	} {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		if u, err := url.Parse(raw); err == nil && u.Hostname() != "" {
			host := strings.ToLower(u.Hostname())
			port := u.Port()
			if port == "" {
				if strings.EqualFold(u.Scheme, "https") {
					port = "443"
				} else {
					port = "80"
				}
			}
			origins[net.JoinHostPort(host, port)] = true
		}
	}
	return origins
}

func (s *Service) newMusicHTTPClient(cfg map[string]any, timeout time.Duration, validateRedirect bool) *http.Client {
	allowedPriv := musicConfiguredOrigins(cfg)
	dialer := &net.Dialer{Timeout: 8 * time.Second}
	tr := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(dctx context.Context, network, address string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(address)
			if err != nil {
				return nil, err
			}
			lh := strings.ToLower(host)
			if allowedPriv[net.JoinHostPort(lh, port)] {
				return dialer.DialContext(dctx, network, address)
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
	cl := &http.Client{Transport: tr, Timeout: timeout}
	if validateRedirect {
		cl.CheckRedirect = func(req *http.Request, via []*http.Request) error {
			if len(via) >= 6 {
				return errors.New("too many redirects")
			}
			if s.musicURLAllowed(cfg, req.URL.String(), 2048, true) == "" {
				return errors.New("redirect host not allowed")
			}
			return nil
		}
	} else {
		cl.CheckRedirect = func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		}
	}
	return cl
}

func sniffMusicAudio(head []byte, contentType string) (string, string, bool) {
	ct := strings.ToLower(contentType)
	if strings.Contains(ct, "text/html") || strings.Contains(ct, "application/json") {
		return "", "", false
	}
	switch {
	case bytes.HasPrefix(head, []byte("fLaC")):
		return "audio/flac", ".flac", true
	case bytes.HasPrefix(head, []byte("ID3")):
		return "audio/mpeg", ".mp3", true
	case len(head) >= 2 && head[0] == 0xFF && (head[1]&0xE0) == 0xE0:
		if (head[1] & 0xF6) == 0xF0 {
			return "audio/aac", ".aac", true
		}
		return "audio/mpeg", ".mp3", true
	case len(head) >= 8 && string(head[4:8]) == "ftyp":
		return "audio/mp4", ".m4a", true
	case bytes.HasPrefix(head, []byte("OggS")):
		return "audio/ogg", ".ogg", true
	case len(head) >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "WAVE":
		return "audio/wav", ".wav", true
	case bytes.HasPrefix(head, []byte{0x1a, 0x45, 0xdf, 0xa3}):
		return "audio/webm", ".webm", true
	}
	return "", "", false
}

func sniffRasterImage(head []byte) string {
	switch {
	case bytes.HasPrefix(head, []byte{0xFF, 0xD8, 0xFF}):
		return "image/jpeg"
	case bytes.HasPrefix(head, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'}):
		return "image/png"
	case bytes.HasPrefix(head, []byte("GIF87a")) || bytes.HasPrefix(head, []byte("GIF89a")):
		return "image/gif"
	case len(head) >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "WEBP":
		return "image/webp"
	}
	return ""
}

func cleanHTMLText(v any) string {
	return strings.TrimSpace(html.UnescapeString(musicHTMLTagRe.ReplaceAllString(stringOrEmpty(v), "")))
}

func (s *Service) musicGetJSON(ctx context.Context, client *http.Client, rawURL string, hdrs map[string]string) (any, int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, 0, err
	}
	for k, v := range hdrs {
		req.Header.Set(k, v)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	if err != nil {
		return nil, resp.StatusCode, err
	}
	var out any
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, resp.StatusCode, err
	}
	return out, resp.StatusCode, nil
}

func (s *Service) normalizeNeteaseSong(cfg map[string]any, row map[string]any) map[string]any {
	if row == nil {
		return nil
	}
	sid := strings.TrimSpace(fmt.Sprint(row["id"]))
	if sid == "" || sid == "<nil>" || !musicDigitsRe.MatchString(sid) {
		return nil
	}
	title := truncateRunes(strings.TrimSpace(stringOrEmpty(row["name"])), 120)
	if title == "" {
		return nil
	}
	var artists []string
	if arr, ok := row["ar"].([]any); ok {
		for _, a := range arr {
			if am, ok := a.(map[string]any); ok {
				if n := strings.TrimSpace(stringOrEmpty(am["name"])); n != "" {
					artists = append(artists, n)
				}
			}
		}
	} else if arr, ok := row["artists"].([]any); ok {
		for _, a := range arr {
			if am, ok := a.(map[string]any); ok {
				if n := strings.TrimSpace(stringOrEmpty(am["name"])); n != "" {
					artists = append(artists, n)
				}
			}
		}
	}
	artist := truncateRunes(strings.Join(artists, " / "), 200)
	album := ""
	art := ""
	if al, ok := row["al"].(map[string]any); ok {
		album = stringOrEmpty(al["name"])
		art = stringOrEmpty(al["picUrl"])
	} else if al, ok := row["album"].(map[string]any); ok {
		album = stringOrEmpty(al["name"])
		art = stringOrEmpty(al["picUrl"])
	}
	if art != "" && !strings.Contains(art, "?") {
		art += "?param=300y300"
	}
	durMs := 0.0
	if f, ok := pyNumber(row["dt"]); ok {
		durMs = f
	} else if f, ok := pyNumber(row["duration"]); ok {
		durMs = f
	}
	dur := int(durMs / 1000.0)
	if dur < 0 {
		dur = 0
	}
	if dur > 3600 {
		dur = 3600
	}
	fee := 0
	if f, ok := pyNumber(row["fee"]); ok {
		fee = int(f)
	}
	return map[string]any{
		"provider": "netease",
		"id":       sid,
		"title":    title,
		"artist":   artist,
		"album":    truncateRunes(strings.TrimSpace(album), 200),
		"art":      s.musicURLAllowed(cfg, art, 700, false),
		"preview":  "https://music.163.com/song/media/outer/url?id=" + sid + ".mp3",
		"dur":      dur,
		"vip":      fee == 1 || fee == 4,
	}
}

func (s *Service) searchSelfHostedMusic(ctx context.Context, client *http.Client, cfg map[string]any, term string, limit int, base, prov string) ([]map[string]any, error) {
	if strings.Contains(strings.ToLower(base), "meting") {
		q := url.Values{"server": {"netease"}, "type": {"search"}, "s": {term}}
		raw, st, err := s.musicGetJSON(ctx, client, base+"?"+q.Encode(), musicNeteaseHeaders)
		if err != nil || st >= 400 {
			return nil, errors.New("meting search failed")
		}
		arr, _ := raw.([]any)
		out := make([]map[string]any, 0, limit)
		for _, it := range arr {
			m, ok := it.(map[string]any)
			if !ok {
				continue
			}
			title := truncateRunes(strings.TrimSpace(stringOrEmpty(m["name"])), 120)
			if title == "" {
				continue
			}
			out = append(out, map[string]any{
				"provider": "meting",
				"id":       truncateRunes(strings.TrimSpace(stringOrEmpty(m["id"])), 64),
				"title":    title,
				"artist":   truncateRunes(strings.TrimSpace(stringOrEmpty(m["artist"])), 200),
				"album":    truncateRunes(strings.TrimSpace(stringOrEmpty(m["album"])), 200),
				"art":      s.musicURLAllowed(cfg, stringOrEmpty(m["pic"]), 700, false),
				"preview":  s.musicURLAllowed(cfg, stringOrEmpty(m["url"]), 700, false),
				"dur":      0,
				"vip":      false,
			})
			if len(out) >= limit {
				break
			}
		}
		return out, nil
	}

	hdrs := map[string]string{}
	for k, v := range musicNeteaseHeaders {
		hdrs[k] = v
	}
	if ck := s.getNeteaseCookie(cfg); ck != "" {
		hdrs["Cookie"] = ck
	}
	q := url.Values{"keywords": {term}, "type": {"1"}, "limit": {strconv.Itoa(limit)}}
	raw, st, err := s.musicGetJSON(ctx, client, base+"/cloudsearch?"+q.Encode(), hdrs)
	if err != nil || st >= 400 {
		return nil, errors.New("self-hosted search failed")
	}
	rm, _ := raw.(map[string]any)
	res, _ := rm["result"].(map[string]any)
	songs, _ := res["songs"].([]any)
	out := make([]map[string]any, 0, limit)
	for _, it := range songs {
		if sm, ok := it.(map[string]any); ok {
			if norm := s.normalizeNeteaseSong(cfg, sm); norm != nil {
				norm["provider"] = prov
				out = append(out, norm)
				if len(out) >= limit {
					break
				}
			}
		}
	}
	return out, nil
}

func (s *Service) searchNeteaseDirect(ctx context.Context, client *http.Client, cfg map[string]any, term string, limit int) ([]map[string]any, error) {
	q := url.Values{"s": {term}, "type": {"1"}, "limit": {strconv.Itoa(limit)}, "offset": {"0"}}
	for _, ep := range []string{musicNeteasePCURL, musicNeteaseWebURL} {
		raw, st, err := s.musicGetJSON(ctx, client, ep+"?"+q.Encode(), musicNeteaseHeaders)
		if err != nil || st >= 400 {
			continue
		}
		rm, _ := raw.(map[string]any)
		res, _ := rm["result"].(map[string]any)
		songs, _ := res["songs"].([]any)
		var out []map[string]any
		for _, it := range songs {
			if sm, ok := it.(map[string]any); ok {
				if norm := s.normalizeNeteaseSong(cfg, sm); norm != nil {
					out = append(out, norm)
					if len(out) >= limit {
						break
					}
				}
			}
		}
		if len(out) > 0 {
			return out, nil
		}
	}
	return nil, errors.New("netease direct search failed")
}

func (s *Service) searchGDStudio(ctx context.Context, client *http.Client, cfg map[string]any, term string, limit int) ([]map[string]any, error) {
	q := url.Values{"types": {"search"}, "source": {"netease"}, "name": {term}, "count": {strconv.Itoa(limit)}, "pages": {"1"}}
	raw, st, err := s.musicGetJSON(ctx, client, musicGDStudioURL+"?"+q.Encode(), musicNeteaseHeaders)
	if err != nil || st >= 400 {
		return nil, errors.New("gdstudio search failed")
	}
	arr, _ := raw.([]any)
	out := make([]map[string]any, 0, limit)
	for _, it := range arr {
		m, ok := it.(map[string]any)
		if !ok {
			continue
		}
		sid := strings.TrimSpace(fmt.Sprint(m["id"]))
		title := truncateRunes(strings.TrimSpace(stringOrEmpty(m["name"])), 120)
		if sid == "" || title == "" {
			continue
		}
		artist := ""
		if aArr, ok := m["artist"].([]any); ok {
			parts := make([]string, 0, len(aArr))
			for _, a := range aArr {
				parts = append(parts, fmt.Sprint(a))
			}
			artist = strings.Join(parts, " / ")
		} else {
			artist = stringOrEmpty(m["artist"])
		}
		out = append(out, map[string]any{
			"provider": "gdstudio",
			"id":       sid,
			"title":    title,
			"artist":   truncateRunes(artist, 200),
			"album":    truncateRunes(strings.TrimSpace(stringOrEmpty(m["album"])), 200),
			"art":      "",
			"preview":  "https://music.163.com/song/media/outer/url?id=" + sid + ".mp3",
			"dur":      0,
			"vip":      false,
		})
		if len(out) >= limit {
			break
		}
	}
	return out, nil
}

func (s *Service) searchITunes(ctx context.Context, client *http.Client, cfg map[string]any, term string, limit int) ([]map[string]any, error) {
	q := url.Values{"term": {term}, "media": {"music"}, "entity": {"song"}, "country": {"CN"}, "limit": {strconv.Itoa(limit)}}
	raw, st, err := s.musicGetJSON(ctx, client, musicITunesURL+"?"+q.Encode(), map[string]string{"User-Agent": musicNeteaseHeaders["User-Agent"]})
	if err != nil || st >= 400 {
		return nil, errors.New("itunes search failed")
	}
	rm, _ := raw.(map[string]any)
	arr, _ := rm["results"].([]any)
	out := make([]map[string]any, 0, limit)
	for _, it := range arr {
		m, ok := it.(map[string]any)
		if !ok {
			continue
		}
		title := truncateRunes(strings.TrimSpace(stringOrEmpty(m["trackName"])), 120)
		if title == "" {
			continue
		}
		durMs, _ := pyNumber(m["trackTimeMillis"])
		art := strings.ReplaceAll(stringOrEmpty(m["artworkUrl100"]), "100x100", "300x300")
		out = append(out, map[string]any{
			"provider": "itunes",
			"id":       strings.TrimSpace(fmt.Sprint(m["trackId"])),
			"title":    title,
			"artist":   truncateRunes(strings.TrimSpace(stringOrEmpty(m["artistName"])), 200),
			"album":    truncateRunes(strings.TrimSpace(stringOrEmpty(m["collectionName"])), 200),
			"art":      s.musicURLAllowed(cfg, art, 700, false),
			"preview":  s.musicURLAllowed(cfg, stringOrEmpty(m["previewUrl"]), 700, false),
			"dur":      int(durMs / 1000.0),
			"vip":      false,
		})
		if len(out) >= limit {
			break
		}
	}
	return out, nil
}

func (s *Service) annotateMusicLibraryStatus(ctx context.Context, items []map[string]any) []map[string]any {
	if len(items) == 0 {
		return []map[string]any{}
	}
	cfg := s.loadMusicConfigMap(ctx)
	unlocked := s.getNeteaseCookie(cfg) != "" || musicAPIBase(cfg) != ""
	mediaIDs := make(map[string]bool)
	if mRows, err := s.store.MainDB().QueryContext(ctx, `SELECT id FROM media WHERE mime LIKE 'audio/%'`); err == nil {
		for mRows.Next() {
			var mid string
			if mRows.Scan(&mid) == nil {
				mediaIDs[mid] = true
			}
		}
		_ = mRows.Close()
	}
	existingKeys := make(map[string]bool)
	if rows, err := s.store.MainDB().QueryContext(ctx, `SELECT body FROM records WHERE kind='music' AND deleted IS NULL`); err == nil {
		for rows.Next() {
			var rawBody string
			if rows.Scan(&rawBody) != nil {
				continue
			}
			var b map[string]any
			if json.Unmarshal([]byte(rawBody), &b) != nil {
				continue
			}
			song, _ := b["song"].(map[string]any)
			mid := strings.TrimSpace(stringOrEmpty(song["mid"]))
			if mid == "" {
				if mids := extractExportMediaIDs(b); len(mids) > 0 {
					mid = strings.TrimSpace(mids[0])
				}
			}
			if mid == "" || !mediaIDs[mid] {
				continue
			}
			sk := strings.TrimSpace(stringOrEmpty(song["source_key"]))
			if sk == "" {
				t := stringOrEmpty(song["title"])
				if t == "" {
					t = stringOrEmpty(b["title"])
				}
				a := stringOrEmpty(song["artist"])
				if a == "" {
					a = stringOrEmpty(b["content"])
				}
				sk = songSourceKey(stringOrEmpty(song["provider"]), stringOrEmpty(song["song_id"]), t, a)
			}
			if sk != "" {
				existingKeys[sk] = true
			}
		}
		_ = rows.Close()
	}

	out := make([]map[string]any, len(items))
	for i, it := range items {
		cp := make(map[string]any, len(it)+3)
		for k, v := range it {
			cp[k] = v
		}
		prov := strings.ToLower(strings.TrimSpace(stringOrEmpty(it["provider"])))
		baseProv := prov
		if strings.HasPrefix(prov, "lx:") {
			parts := strings.Split(prov, ":")
			if len(parts) >= 3 {
				baseProv = parts[2]
			}
		}
		sk := songSourceKey(prov, stringOrEmpty(it["id"]), stringOrEmpty(it["title"]), stringOrEmpty(it["artist"]))
		inLib := existingKeys[sk]
		vip := isTruthy(it["vip"])
		cp["in_library"] = inLib
		cp["vip"] = vip
		cp["downloadable"] = inLib || !vip || strings.HasPrefix(prov, "lx:") || (unlocked && baseProv == "netease")
		out[i] = cp
	}
	return out
}

// MusicSearch implements GET /api/music/search.
func (s *Service) MusicSearch(ctx context.Context, q string, limit int, source string) map[string]any {
	cfg := s.loadMusicConfigMap(ctx)
	pub := s.publicMusicConfig(cfg)
	defaultProv := stringOrEmpty(pub["provider"])
	term := truncateRunes(strings.TrimSpace(q), 80)
	if term == "" {
		return map[string]any{"items": []map[string]any{}, "provider": defaultProv}
	}
	if limit < 1 {
		limit = 1
	}
	if limit > 30 {
		limit = 30
	}
	prov := strings.ToLower(strings.TrimSpace(source))
	if prov == "" {
		prov = defaultProv
	}
	if !musicValidProviders[prov] {
		return map[string]any{"provider": prov, "items": []map[string]any{}, "error": "不支持的曲库来源"}
	}
	apiBase := musicAPIBase(cfg)
	auto := source == "" && prov == "netease" && stringOrEmpty(cfg["provider"]) == "" && strings.TrimSpace(os.Getenv("MUSIC_PROVIDER")) == ""
	cacheKey := fmt.Sprintf("%s|%s|%t|%s|%s|%s|%d", stringOrEmpty(cfg["lx_script"]), prov, auto, apiBase, musicGateway(), term, limit)
	nowSec := float64(time.Now().Unix())

	musicCacheMu.Lock()
	if hit, ok := musicSearchCache[cacheKey]; ok && nowSec-hit.at < 600 {
		items, used := hit.items, hit.provider
		musicCacheMu.Unlock()
		return map[string]any{"items": s.annotateMusicLibraryStatus(ctx, items), "provider": used}
	}
	musicCacheMu.Unlock()

	client := s.newMusicHTTPClient(cfg, 10*time.Second, true)
	var items []map[string]any
	usedProv := prov
	var lastErr error

	switch prov {
	case "meting":
		if apiBase == "" {
			return map[string]any{"provider": prov, "items": []map[string]any{}, "error": "请先配置 Meting 接口地址"}
		}
		items, lastErr = s.searchSelfHostedMusic(ctx, client, cfg, term, limit, apiBase, prov)
	case "gdstudio":
		items, lastErr = s.searchGDStudio(ctx, client, cfg, term, limit)
	case "itunes":
		items, lastErr = s.searchITunes(ctx, client, cfg, term, limit)
	case "kugou", "kuwo", "lx":
		if gw := musicGateway(); gw != "" {
			srcs := prov
			if prov == "lx" {
				srcs = "kugou,kuwo"
			}
			qVals := url.Values{"q": {term}, "sources": {srcs}, "type": {"song"}}
			raw, st, err := s.musicGetJSON(ctx, client, gw+"/api/v1/music/search?"+qVals.Encode(), musicNeteaseHeaders)
			if err != nil || st >= 400 {
				lastErr = errors.New("music gateway search failed")
			} else if rm, ok := raw.(map[string]any); ok {
				if dm, ok := rm["data"].(map[string]any); ok {
					if arr, ok := dm["songs"].([]any); ok {
						for _, it := range arr {
							m, ok := it.(map[string]any)
							if !ok || isTruthy(m["is_invalid"]) {
								continue
							}
							durF, _ := pyNumber(m["duration"])
							items = append(items, map[string]any{
								"provider": stringOrEmpty(m["source"]),
								"id":       "go:" + fmt.Sprint(m["id"]),
								"title":    truncateRunes(cleanHTMLText(m["name"]), 120),
								"artist":   truncateRunes(cleanHTMLText(m["artist"]), 200),
								"album":    truncateRunes(cleanHTMLText(m["album"]), 200),
								"art":      s.musicURLAllowed(cfg, stringOrEmpty(m["cover"]), 700, false),
								"preview":  "",
								"dur":      int(durF),
								"vip":      isTruthy(m["is_vip"]),
							})
							if len(items) >= limit {
								break
							}
						}
					}
				}
			}
		} else {
			lastErr = errors.New("请先配置在线音源网关")
		}
	default:
		if apiBase != "" && !strings.Contains(strings.ToLower(apiBase), "meting") {
			if res, err := s.searchSelfHostedMusic(ctx, client, cfg, term, limit, apiBase, prov); err == nil {
				items = res
			} else {
				lastErr = err
			}
		}
		if len(items) == 0 {
			if res, err := s.searchNeteaseDirect(ctx, client, cfg, term, limit); err == nil {
				items = res
			} else {
				lastErr = err
			}
		}
		if auto && len(items) == 0 {
			if res, err := s.searchGDStudio(ctx, client, cfg, term, limit); err == nil && len(res) > 0 {
				items = res
				usedProv = "gdstudio"
			} else if err != nil {
				lastErr = err
			}
		}
		if auto && len(items) == 0 {
			if res, err := s.searchITunes(ctx, client, cfg, term, limit); err == nil && len(res) > 0 {
				items = res
				usedProv = "itunes"
			}
		}
	}

	if len(items) == 0 && lastErr != nil {
		return map[string]any{
			"items":    []map[string]any{},
			"provider": usedProv,
			"error":    "在线音乐暂时连不上，请稍后重试或从歌单里挑一首",
		}
	}
	if items == nil {
		items = []map[string]any{}
	}
	musicCacheMu.Lock()
	if len(musicSearchCache) > 200 {
		clear(musicSearchCache)
	}
	musicSearchCache[cacheKey] = musicSearchCacheEntry{at: nowSec, items: items, provider: usedProv}
	musicCacheMu.Unlock()
	return map[string]any{"items": s.annotateMusicLibraryStatus(ctx, items), "provider": usedProv}
}

// MusicTestConfig implements POST /api/music/test.
func (s *Service) MusicTestConfig(ctx context.Context) map[string]any {
	res := s.MusicSearch(ctx, "晴天", 1, "")
	prov := stringOrEmpty(res["provider"])
	if items, ok := res["items"].([]map[string]any); ok && len(items) > 0 {
		first := items[0]
		sample := strings.Trim(stringOrEmpty(first["title"])+" - "+stringOrEmpty(first["artist"]), " -")
		return map[string]any{"ok": true, "provider": prov, "sample_title": sample}
	}
	errMsg := stringOrEmpty(res["error"])
	if errMsg == "" {
		errMsg = "未搜索到结果，请检查网络或接口配置"
	}
	return map[string]any{"ok": false, "provider": prov, "error": errMsg}
}

func (s *Service) fetchNeteaseLyricByID(ctx context.Context, client *http.Client, cfg map[string]any, sid string) map[string]any {
	if base := musicAPIBase(cfg); base != "" && !strings.Contains(strings.ToLower(base), "meting") {
		hdrs := map[string]string{}
		for k, v := range musicNeteaseHeaders {
			hdrs[k] = v
		}
		if ck := s.getNeteaseCookie(cfg); ck != "" {
			hdrs["Cookie"] = ck
		}
		raw, st, err := s.musicGetJSON(ctx, client, base+"/lyric?id="+url.QueryEscape(sid), hdrs)
		if err == nil && st == 200 {
			if m, ok := raw.(map[string]any); ok {
				lrcM, _ := m["lrc"].(map[string]any)
				tlM, _ := m["tlyric"].(map[string]any)
				if lrc := stringOrEmpty(lrcM["lyric"]); lrc != "" {
					return map[string]any{"lrc": lrc, "translation": stringOrEmpty(tlM["lyric"])}
				}
			}
		}
	}
	q := url.Values{"id": {sid}, "lv": {"-1"}, "tv": {"-1"}}
	raw, st, err := s.musicGetJSON(ctx, client, "https://music.163.com/api/song/lyric?"+q.Encode(), musicNeteaseHeaders)
	if err == nil && st == 200 {
		if m, ok := raw.(map[string]any); ok {
			lrcM, _ := m["lrc"].(map[string]any)
			tlM, _ := m["tlyric"].(map[string]any)
			if lrc := stringOrEmpty(lrcM["lyric"]); lrc != "" {
				return map[string]any{"lrc": lrc, "translation": stringOrEmpty(tlM["lyric"])}
			}
		}
	}
	gq := url.Values{"types": {"lyric"}, "source": {"netease"}, "id": {sid}}
	raw, st, err = s.musicGetJSON(ctx, client, musicGDStudioURL+"?"+gq.Encode(), musicNeteaseHeaders)
	if err == nil && st == 200 {
		if m, ok := raw.(map[string]any); ok {
			if lrc := stringOrEmpty(m["lyric"]); lrc != "" {
				return map[string]any{"lrc": lrc, "translation": stringOrEmpty(m["tlyric"])}
			}
		}
	}
	return nil
}

// MusicLyrics implements GET /api/music/lyrics.
func (s *Service) MusicLyrics(ctx context.Context, provider, songID, title, artist string) (map[string]any, error) {
	sid := strings.TrimSpace(songID)
	cleanTitle := truncateRunes(strings.TrimSpace(title), 120)
	cleanArtist := truncateRunes(strings.TrimSpace(artist), 120)
	prov := strings.ToLower(strings.TrimSpace(provider))
	if strings.HasPrefix(prov, "lx:") {
		parts := strings.Split(prov, ":")
		prov = parts[len(parts)-1]
	}
	validSID := (prov == "netease" || prov == "gdstudio" || prov == "meting" || prov == "") && musicDigitsRe.MatchString(sid)
	viaGo := (prov == "kugou" || prov == "kuwo") && strings.HasPrefix(sid, "go:")
	if !validSID && !viaGo && cleanTitle == "" {
		return map[string]any{"lrc": "", "translation": ""}, nil
	}

	cacheKey := fmt.Sprintf("%s|%s|%s|%s", prov, sid, strings.ToLower(cleanTitle), strings.ToLower(cleanArtist))
	nowSec := float64(time.Now().Unix())
	musicCacheMu.Lock()
	if hit, ok := musicLyricsCache[cacheKey]; ok && nowSec-hit.at < 600 {
		v := hit.val
		musicCacheMu.Unlock()
		return v, nil
	}
	musicCacheMu.Unlock()

	cfg := s.loadMusicConfigMap(ctx)
	client := s.newMusicHTTPClient(cfg, 8*time.Second, true)
	var result map[string]any

	if viaGo {
		if gw := musicGateway(); gw != "" {
			q := url.Values{"source": {prov}, "id": {sid[3:]}}
			if raw, st, err := s.musicGetJSON(ctx, client, gw+"/api/v1/music/lyric?"+q.Encode(), musicNeteaseHeaders); err == nil && st == 200 {
				if m, ok := raw.(map[string]any); ok {
					if dm, ok := m["data"].(map[string]any); ok {
						if lrc := stringOrEmpty(dm["lyric"]); lrc != "" {
							result = map[string]any{"lrc": lrc, "translation": ""}
						}
					}
				}
			}
		}
	}
	if result == nil && validSID {
		result = s.fetchNeteaseLyricByID(ctx, client, cfg, sid)
	}
	if (result == nil || stringOrEmpty(result["lrc"]) == "") && cleanTitle != "" {
		q := url.Values{"track_name": {cleanTitle}}
		if cleanArtist != "" {
			q.Set("artist_name", cleanArtist)
		}
		if raw, st, err := s.musicGetJSON(ctx, client, musicLRCLIBURL+"?"+q.Encode(), map[string]string{"User-Agent": "LoveSpace/1.0"}); err == nil && st == 200 {
			if arr, ok := raw.([]any); ok {
				for _, item := range arr {
					if m, ok := item.(map[string]any); ok {
						if lrc := stringOrEmpty(m["syncedLyrics"]); lrc != "" {
							result = map[string]any{"lrc": lrc, "translation": ""}
							break
						}
					}
				}
			}
		}
	}

	if result == nil {
		if validSID && cleanTitle == "" {
			return nil, &DomainError{Status: 502, Detail: "歌词服务暂时不可用"}
		}
		result = map[string]any{"lrc": "", "translation": ""}
	}
	musicCacheMu.Lock()
	if len(musicLyricsCache) > 200 {
		clear(musicLyricsCache)
	}
	musicLyricsCache[cacheKey] = musicLyricsCacheEntry{at: nowSec, val: result}
	musicCacheMu.Unlock()
	return result, nil
}

func (s *Service) resolveAudioCandidates(ctx context.Context, client *http.Client, cfg map[string]any, prov, sid, fallbackURL, title, artist string, includeUnblock bool) []string {
	var full, fallback []string
	add := func(list *[]string, u string) {
		if u == "" {
			return
		}
		for _, e := range full {
			if e == u {
				return
			}
		}
		for _, e := range fallback {
			if e == u {
				return
			}
		}
		*list = append(*list, u)
	}

	p := strings.ToLower(strings.TrimSpace(prov))
	if p == "" {
		p = stringOrEmpty(s.publicMusicConfig(cfg)["provider"])
	}
	sid = strings.TrimSpace(sid)
	qual := stringOrEmpty(s.publicMusicConfig(cfg)["quality"])

	if p == "kugou" || p == "kuwo" {
		if strings.HasPrefix(sid, "go:") {
			if gw := musicGateway(); gw != "" {
				q := url.Values{"source": {p}, "id": {sid[3:]}, "quality": {qual}}
				if raw, st, err := s.musicGetJSON(ctx, client, gw+"/api/v1/music/url?"+q.Encode(), musicNeteaseHeaders); err == nil && st == 200 {
					if m, ok := raw.(map[string]any); ok {
						if dm, ok := m["data"].(map[string]any); ok {
							if u := s.musicURLAllowed(cfg, stringOrEmpty(dm["url"]), 4096, true); u != "" {
								return []string{u}
							}
						}
					}
				}
			}
		}
		return nil
	}

	apiBase := musicAPIBase(cfg)
	if apiBase != "" && sid != "" && (p == "netease" || p == "") && !strings.Contains(strings.ToLower(apiBase), "meting") {
		hdrs := map[string]string{}
		for k, v := range musicNeteaseHeaders {
			hdrs[k] = v
		}
		if ck := s.getNeteaseCookie(cfg); ck != "" {
			hdrs["Cookie"] = ck
		}
		q := url.Values{"id": {sid}, "level": {qual}}
		if raw, st, err := s.musicGetJSON(ctx, client, apiBase+"/song/url/v1?"+q.Encode(), hdrs); err == nil && st == 200 {
			if m, ok := raw.(map[string]any); ok {
				if arr, ok := m["data"].([]any); ok {
					for _, it := range arr {
						em, ok := it.(map[string]any)
						if !ok || fmt.Sprint(em["id"]) != sid {
							continue
						}
						u := s.musicURLAllowed(cfg, stringOrEmpty(em["url"]), 700, true)
						sz, _ := pyNumber(em["size"])
						isTrial := isTruthy(em["freeTrialInfo"]) || (sz > 0 && sz < musicTrialMaxBytes)
						if u != "" && !isTrial {
							add(&full, u)
						} else if u != "" {
							add(&fallback, u)
						}
						break
					}
				}
			}
		}
	}

	if len(full) == 0 && sid != "" && (p == "netease" || p == "gdstudio" || p == "") {
		q := url.Values{"types": {"url"}, "source": {"netease"}, "id": {sid}, "br": {"320"}}
		if raw, st, err := s.musicGetJSON(ctx, client, musicGDStudioURL+"?"+q.Encode(), musicNeteaseHeaders); err == nil && st == 200 {
			if m, ok := raw.(map[string]any); ok {
				add(&full, s.musicURLAllowed(cfg, stringOrEmpty(m["url"]), 700, true))
			}
		}
	}

	if sid != "" && (p == "netease" || p == "") {
		add(&fallback, "https://music.163.com/song/media/outer/url?id="+sid+".mp3")
	}
	if fallbackURL != "" {
		add(&fallback, s.musicURLAllowed(cfg, fallbackURL, 700, true))
	}
	return append(full, fallback...)
}

// MusicCheck implements GET /api/music/check.
func (s *Service) MusicCheck(ctx context.Context, prov, songID, fallbackURL string) map[string]any {
	cfg := s.loadMusicConfigMap(ctx)
	client := s.newMusicHTTPClient(cfg, 12*time.Second, true)
	cands := s.resolveAudioCandidates(ctx, client, cfg, prov, songID, fallbackURL, "", "", false)
	for _, u := range cands {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			continue
		}
		if strings.Contains(u, "163.com") || strings.Contains(u, "126.net") {
			for k, v := range musicNeteaseHeaders {
				req.Header.Set(k, v)
			}
		} else {
			req.Header.Set("User-Agent", "LoveSpace/1.0")
		}
		resp, err := client.Do(req)
		if err != nil {
			continue
		}
		if resp.StatusCode >= 400 {
			_ = resp.Body.Close()
			continue
		}
		head := make([]byte, 64)
		n, _ := io.ReadFull(resp.Body, head)
		ct := resp.Header.Get("Content-Type")
		_ = resp.Body.Close()
		if mime, _, ok := sniffMusicAudio(head[:n], ct); ok {
			return map[string]any{"downloadable": true, "mime": mime, "reason": "可下载完整音频"}
		}
	}
	return map[string]any{
		"downloadable": false,
		"mime":         "",
		"reason":       "当前线路无法下载（可能为 VIP 专属曲目，请在「音乐设置」配置自建 API 或网易云 Cookie）",
	}
}

// MusicStreamResult wraps an opened upstream audio/image stream.
type MusicStreamResult struct {
	Status  int
	Mime    string
	Headers map[string]string
	First   []byte
	Body    io.ReadCloser
}

// OpenMusicStream implements GET /api/music/stream.
func (s *Service) OpenMusicStream(ctx context.Context, rawU, prov, songID, title, artist, rangeHdr string) (*MusicStreamResult, error) {
	cfg := s.loadMusicConfigMap(ctx)
	safeU := s.musicURLAllowed(cfg, rawU, 700, false)
	sid := truncateRunes(strings.TrimSpace(songID), 64)
	p := strings.ToLower(truncateRunes(strings.TrimSpace(prov), 32))
	if sid == "" && safeU != "" && strings.Contains(safeU, "music.163.com/song/media/outer/url") {
		if m := musicOuterIDRe.FindStringSubmatch(safeU); len(m) >= 2 {
			sid = m[1]
			if p == "" {
				p = "netease"
			}
		}
	}
	if safeU == "" && sid == "" && strings.TrimSpace(title) == "" {
		return nil, &DomainError{Status: 400, Detail: "音频地址不正确"}
	}
	lu := strings.ToLower(safeU)
	isImg := safeU != "" && (strings.Contains(lu, ".jpg") || strings.Contains(lu, ".jpeg") || strings.Contains(lu, ".png") || strings.Contains(lu, ".webp") || strings.Contains(lu, "param="))

	client := s.newMusicHTTPClient(cfg, 20*time.Second, true)
	var cands []string
	if isImg || (sid == "" && strings.TrimSpace(title) == "") {
		if safeU != "" {
			cands = []string{safeU}
		}
	} else {
		cands = s.resolveAudioCandidates(ctx, client, cfg, p, sid, safeU, title, artist, false)
	}

	openCand := func(cand string, skipShort bool) (*MusicStreamResult, bool) {
		if s.musicURLAllowed(cfg, cand, 2048, true) == "" {
			return nil, false
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, cand, nil)
		if err != nil {
			return nil, false
		}
		if strings.Contains(cand, "163.com") || strings.Contains(cand, "126.net") {
			for k, v := range musicNeteaseHeaders {
				req.Header.Set(k, v)
			}
		} else {
			req.Header.Set("User-Agent", musicNeteaseHeaders["User-Agent"])
		}
		if !isImg && rangeHdr != "" {
			req.Header.Set("Range", rangeHdr)
		}
		resp, err := client.Do(req)
		if err != nil {
			return nil, false
		}
		if resp.StatusCode >= 400 {
			_ = resp.Body.Close()
			return nil, false
		}
		ct := strings.ToLower(resp.Header.Get("Content-Type"))
		if !isImg && (strings.Contains(ct, "text/html") || strings.Contains(ct, "application/json")) {
			_ = resp.Body.Close()
			return nil, false
		}
		if !isImg && skipShort && resp.StatusCode == 200 && resp.ContentLength > 0 && resp.ContentLength < musicTrialMaxBytes {
			_ = resp.Body.Close()
			return nil, true
		}
		buf := make([]byte, 32*1024)
		n, rerr := resp.Body.Read(buf)
		if n == 0 && rerr != nil {
			_ = resp.Body.Close()
			return nil, false
		}
		first := buf[:n]
		mime := ct
		if isImg {
			im := sniffRasterImage(first)
			if im == "" {
				_ = resp.Body.Close()
				return nil, false
			}
			mime = im
		} else if resp.StatusCode == 200 {
			am, _, ok := sniffMusicAudio(first, ct)
			if !ok {
				_ = resp.Body.Close()
				return nil, false
			}
			mime = am
		} else if am, _, ok := sniffMusicAudio(first, ct); ok {
			mime = am
		}
		hdrs := map[string]string{"Cache-Control": "private, max-age=3600"}
		if isImg {
			hdrs["Cache-Control"] = "private, max-age=86400"
		}
		for _, hk := range []string{"Content-Length", "Content-Range", "Accept-Ranges"} {
			if v := resp.Header.Get(hk); v != "" {
				hdrs[hk] = v
			}
		}
		st := resp.StatusCode
		if st != 200 && st != 206 {
			st = 200
		}
		return &MusicStreamResult{Status: st, Mime: mime, Headers: hdrs, First: first, Body: resp.Body}, false
	}

	var trialBackup string
	for i, cand := range cands {
		res, isShort := openCand(cand, i < len(cands)-1 || strings.TrimSpace(title) != "")
		if res != nil {
			return res, nil
		}
		if isShort && trialBackup == "" {
			trialBackup = cand
		}
	}
	if trialBackup != "" {
		if res, _ := openCand(trialBackup, false); res != nil {
			return res, nil
		}
	}
	return nil, &DomainError{Status: 502, Detail: "试听线路暂时打不开"}
}

// MusicImportInput mirrors app/music_routes.py:MusicImportInput.
type MusicImportInput struct {
	Title         string
	Artist        string
	Album         string
	Provider      string
	SongID        string
	Src           string
	Art           string
	Dur           int
	AddToPlaylist bool
}

// MusicImportOrAudition implements POST /api/music/import and POST /api/music/audition.
func (s *Service) MusicImportOrAudition(ctx context.Context, user store.UserRow, clientIP string, in MusicImportInput, audition bool, nowSec float64) (map[string]any, error) {
	if audition {
		if err := s.rateLimitOrError(ctx, "music-audition", clientIP, 20, 300, nowSec); err != nil {
			return nil, err
		}
	}
	failStatus := 502
	if audition {
		failStatus = 422
	}
	cleanTitle := truncateRunes(strings.TrimSpace(in.Title), 120)
	if cleanTitle == "" {
		cleanTitle = "未命名"
	}
	cleanArtist := truncateRunes(strings.TrimSpace(in.Artist), 200)
	prov := strings.ToLower(strings.TrimSpace(in.Provider))
	sid := truncateRunes(strings.TrimSpace(in.SongID), 64)
	cfg := s.loadMusicConfigMap(ctx)
	safeSrc := s.musicURLAllowed(cfg, in.Src, 700, false)
	safeArt := s.musicURLAllowed(cfg, in.Art, 700, false)
	skey := songSourceKey(prov, sid, cleanTitle, cleanArtist)

	// Dedup check against existing library
	if !audition {
		var dupMID, dupRID string
		var dupDur int
		rows, _ := s.store.MainDB().QueryContext(ctx, `SELECT id, body FROM records WHERE kind='music' AND deleted IS NULL`)
		if rows != nil {
			for rows.Next() {
				var rid, rawBody string
				if rows.Scan(&rid, &rawBody) != nil {
					continue
				}
				var b map[string]any
				if json.Unmarshal([]byte(rawBody), &b) != nil {
					continue
				}
				song, _ := b["song"].(map[string]any)
				if stringOrEmpty(song["source_key"]) == skey && stringOrEmpty(song["mid"]) != "" {
					dupMID = stringOrEmpty(song["mid"])
					dupRID = rid
					if f, ok := pyNumber(song["dur"]); ok {
						dupDur = int(f)
					}
					break
				}
			}
			_ = rows.Close()
		}
		if dupMID != "" {
			if dupDur == 0 {
				dupDur = in.Dur
			}
			return map[string]any{
				"mid":          dupMID,
				"record_id":    dupRID,
				"dur":          dupDur,
				"deduplicated": true,
				"song": map[string]any{
					"title": cleanTitle, "artist": cleanArtist, "mid": dupMID,
					"src": safeSrc, "art": safeArt, "dur": dupDur, "provider": prov, "song_id": sid,
				},
			}, nil
		}
	}

	client := s.newMusicHTTPClient(cfg, 30*time.Second, true)
	cands := s.resolveAudioCandidates(ctx, client, cfg, prov, sid, safeSrc, cleanTitle, cleanArtist, false)
	var audioBytes []byte
	var mime, ext string
	for _, u := range cands {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			continue
		}
		if strings.Contains(u, "163.com") || strings.Contains(u, "126.net") {
			for k, v := range musicNeteaseHeaders {
				req.Header.Set(k, v)
			}
		} else {
			req.Header.Set("User-Agent", musicNeteaseHeaders["User-Agent"])
		}
		resp, err := client.Do(req)
		if err != nil {
			continue
		}
		if resp.StatusCode >= 400 {
			_ = resp.Body.Close()
			continue
		}
		buf, rerr := io.ReadAll(io.LimitReader(resp.Body, musicMaxDLBytes+1))
		ct := resp.Header.Get("Content-Type")
		_ = resp.Body.Close()
		if rerr != nil || len(buf) > musicMaxDLBytes || len(buf) < 1024 {
			continue
		}
		m, e, ok := sniffMusicAudio(buf[:min(32, len(buf))], ct)
		if !ok {
			continue
		}
		audioBytes, mime, ext = buf, m, e
		break
	}
	if len(audioBytes) == 0 {
		return nil, &DomainError{Status: failStatus, Detail: "未能获取到可下载的完整音频（可在「音乐设置」配置自建网易云 API 与 Cookie）"}
	}

	sum := sha256.Sum256(audioBytes)
	digest := hex.EncodeToString(sum[:])
	mid := store.NewUUIDHex()
	zone := "music"
	if audition {
		zone = ""
	}
	folder := mediaDirAt(s.cfg.DataDir, zone, mime, nowSec)
	if err := os.MkdirAll(folder, 0o755); err != nil {
		return nil, &DomainError{Status: failStatus, Detail: "保存音频失败"}
	}
	safeName := strings.ReplaceAll(strings.ReplaceAll(cleanTitle, "/", "_"), "\\", "_") + ext
	if cleanArtist != "" {
		safeName = strings.ReplaceAll(strings.ReplaceAll(cleanArtist, "/", "_"), "\\", "_") + " - " + safeName
	}
	var dstPath string
	var musicFile any
	if audition {
		dstPath = filepath.Join(folder, mid+ext)
	} else {
		dstPath = uniqueMusicDest(folder, safeName, ext)
		musicFile = filepath.Base(dstPath)
	}
	if err := os.WriteFile(dstPath, audioBytes, 0o644); err != nil {
		return nil, &DomainError{Status: failStatus, Detail: "保存音频失败"}
	}
	dur, _, _ := probeAudioMeta(dstPath)
	if dur == 0 {
		dur = max(0, min(86400, in.Dur))
	}
	attached := 1
	status := "original"
	if audition {
		attached = 0
	} else if len(audioBytes) > 6*1024*1024 || ext == ".flac" || ext == ".wav" {
		status = "pending"
	}

	var recID string
	songMeta := map[string]any{
		"title": cleanTitle, "artist": cleanArtist, "mid": mid,
		"src": safeSrc, "art": safeArt, "dur": dur,
		"provider": prov, "song_id": sid, "sha256": digest, "source_key": skey,
	}
	if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(ctx,
			`INSERT INTO media(id,owner,name,mime,size,ext,created,attached,zone,music_file,status,duration) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
			mid, user.ID, safeName, mime, len(audioBytes), ext, nowSec, attached, zone, musicFile, status, dur,
		); err != nil {
			_ = os.Remove(dstPath)
			return err
		}
		if !audition && in.AddToPlaylist {
			recID = store.NewUUIDHex()
			bJSON, _ := marshalCompactNoEscape(map[string]any{
				"title": cleanTitle, "content": cleanArtist, "media": []string{mid}, "dur": dur, "song": songMeta,
			})
			if _, err := conn.ExecContext(ctx,
				`INSERT INTO records(id,kind,author,body,created,updated,deleted,published) VALUES (?,'music',?,?,?,?,NULL,?)`,
				recID, user.ID, bJSON, nowSec, nowSec, nowSec,
			); err != nil {
				_ = os.Remove(dstPath)
				return err
			}
			return store.BumpSharedTx(ctx, conn, false)
		}
		return nil
	}); err != nil {
		return nil, err
	}
	return map[string]any{
		"mid":          mid,
		"record_id":    recID,
		"dur":          dur,
		"deduplicated": false,
		"song": map[string]any{
			"title": cleanTitle, "artist": cleanArtist, "mid": mid,
			"src": safeSrc, "art": safeArt, "dur": dur, "provider": prov, "song_id": sid,
		},
	}, nil
}
