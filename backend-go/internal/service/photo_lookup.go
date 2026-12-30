package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

func (s *Service) PhotosByIDs(ctx context.Context, user store.UserRow, raw any) ([]model.PhotoItem, error) {
	if n, ok := raw.(json.Number); ok {
		raw, _ = n.Float64()
	}
	if !isTruthy(raw) {
		return []model.PhotoItem{}, nil
	}
	ids, ok := raw.([]any)
	if !ok {
		return nil, errValidation("ids 必须是数组")
	}
	photos, err := s.photoCandidates(ctx, user, "")
	if err != nil {
		return nil, err
	}
	index := make(map[string]sortablePhoto, len(photos))
	for _, p := range photos {
		index[p.item.ID] = p
	}
	var picked []sortablePhoto
	for _, id := range ids[:min(500, len(ids))] {
		if p, ok := index[fmt.Sprint(id)]; ok {
			picked = append(picked, p)
		}
	}
	sortPhotos(picked, "taken")
	out := make([]model.PhotoItem, len(picked))
	for i, p := range picked {
		out[i] = p.item
	}
	return out, nil
}

var validDigest = regexp.MustCompile("^[0-9a-f]{64}$")

func (s *Service) DuplicatePhotos(ctx context.Context, user store.UserRow, raw any) (any, error) {
	files, ok := raw.([]any)
	if !ok || len(files) < 1 || len(files) > 100 {
		return nil, errValidation("请提供需要检查的照片")
	}
	wanted := map[int64]map[string]bool{}
	var sizes []int64
	for _, file := range files {
		item, _ := file.(map[string]any)
		n, _ := item["size"].(json.Number)
		size, err := n.Int64()
		digest, _ := item["digest"].(string)
		if err != nil || size <= 0 || !validDigest.MatchString(digest) {
			return nil, errValidation("照片校验信息不完整")
		}
		if wanted[size] == nil {
			wanted[size] = map[string]bool{}
			sizes = append(sizes, size)
		}
		wanted[size][digest] = true
	}
	photos, err := s.photoCandidates(ctx, user, "")
	if err != nil {
		return nil, err
	}
	visible := map[string]bool{}
	for _, p := range photos {
		visible[p.item.ID] = true
	}
	rows, err := s.store.PhotoFilesBySize(ctx, sizes)
	if err != nil {
		return nil, err
	}
	found := []string{}
	budget := int64(512 << 20)
	complete := true
	for _, row := range rows {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		targets := wanted[row.Size]
		if !visible[row.ID] || len(targets) == 0 {
			continue
		}
		if row.Size > budget {
			complete = false
			continue
		}
		budget -= row.Size
		digest, err := originalDigest(ctx, s.cfg.DataDir, row)
		if err != nil {
			complete = false
			continue
		}
		if targets[digest] {
			found = append(found, digest)
			for _, set := range wanted {
				delete(set, digest)
			}
		}
	}
	slices.Sort(found)
	return map[string]any{"duplicates": found, "complete": complete}, nil
}

// Match db.original_path for images, confining reads to the media directory.
func originalDigest(ctx context.Context, dir string, row store.PhotoFile) (string, error) {
	zone := row.Zone
	kind := ""
	switch zone {
	case "chat", "timeline", "album", "private":
		kind = "image"
		if !strings.HasPrefix(row.Mime, "image/") {
			kind = "voice"
		}
	case "music", "space", "inbox":
	default:
		zone = "inbox"
	}
	name := row.ID + row.Ext
	if !filepath.IsLocal(name) || strings.ContainsAny(name, "/\\:") {
		return "", os.ErrInvalid
	}
	month := time.UnixMicro(int64(row.Created * 1e6)).UTC().Format("2006-01")
	root, err := os.OpenRoot(filepath.Join(dir, "media"))
	if err != nil {
		return "", err
	}
	defer root.Close()
	f, err := root.Open(filepath.Join(zone, kind, month, name))
	if err != nil {
		return "", err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		return "", os.ErrInvalid
	}
	h := sha256.New()
	for left := info.Size(); left > 0; {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		n, err := io.CopyN(h, f, min(left, 1<<20))
		if err != nil {
			return "", err
		}
		left -= n
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
