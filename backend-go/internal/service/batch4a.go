package service

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

var (
	uploadMIMEExt = map[string]string{
		"image/jpeg":      ".jpg",
		"image/png":       ".png",
		"image/webp":      ".webp",
		"image/gif":       ".gif",
		"image/heic":      ".heic",
		"image/heif":      ".heif",
		"video/mp4":       ".mp4",
		"video/quicktime": ".mov",
		"video/webm":      ".webm",
		"audio/webm":      ".webm",
		"audio/ogg":       ".ogg",
		"audio/mp4":       ".m4a",
		"audio/flac":      ".flac",
		"audio/mpeg":      ".mp3",
		"audio/wav":       ".wav",
		"audio/x-wav":     ".wav",
		"audio/aac":       ".aac",
	}
	sha256HexRe     = regexp.MustCompile(`^[a-f0-9]{64}$`)
	mediaIDHexRe    = regexp.MustCompile(`^[0-9a-f]{32}$`)
	uploadPartLocks [32]sync.Mutex
)

func (s *Service) maxUploadBytes() int64 {
	mb := s.cfg.MaxUploadMB
	if mb <= 0 {
		mb = 250
	}
	return int64(mb) * 1024 * 1024
}

func lockForChunkKey(key string) *sync.Mutex {
	b, _ := strconv.ParseUint(key[:2], 16, 8)
	return &uploadPartLocks[b%32]
}

func (s *Service) chunkPaths(userID string, digest string, total int64, mime, filename string, gpsLat, gpsLng *string) (string, string, string) {
	arr := []any{userID, digest, total, mime, filename, nil, nil}
	if gpsLat != nil {
		arr[5] = *gpsLat
	}
	if gpsLng != nil {
		arr[6] = *gpsLng
	}
	encoded, _ := marshalCompactNoEscape(arr)
	sum := sha256.Sum256([]byte(encoded))
	key := hex.EncodeToString(sum[:])
	tmpDir := filepath.Join(s.cfg.DataDir, "tmp")
	partial := filepath.Join(tmpDir, "resume-"+key+".part")
	receipt := filepath.Join(tmpDir, "resume-"+key+".done")
	return key, partial, receipt
}

func (s *Service) completedUploadID(ctx context.Context, receiptPath, userID string) string {
	raw, err := os.ReadFile(receiptPath)
	if err != nil {
		return ""
	}
	raw = bytes.TrimSpace(raw)
	if len(raw) != 32 || !mediaIDHexRe.Match(raw) {
		return ""
	}
	mid := string(raw)
	var mrow *store.MediaFileRow
	_ = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var r store.MediaFileRow
		var preview, musicFile sql.NullString
		qerr := conn.QueryRowContext(
			ctx,
			"SELECT id, owner, name, mime, ext, preview, created, zone, music_file FROM media WHERE id=? AND owner=? AND attached=0",
			mid, userID,
		).Scan(&r.ID, &r.Owner, &r.Name, &r.Mime, &r.Ext, &preview, &r.Created, &r.Zone, &musicFile)
		if qerr != nil {
			// Fallback without music_file column
			qerr = conn.QueryRowContext(
				ctx,
				"SELECT id, owner, name, mime, ext, preview, created, zone FROM media WHERE id=? AND owner=? AND attached=0",
				mid, userID,
			).Scan(&r.ID, &r.Owner, &r.Name, &r.Mime, &r.Ext, &preview, &r.Created, &r.Zone)
		}
		if qerr == nil {
			if preview.Valid {
				r.Preview = preview.String
			}
			if musicFile.Valid {
				r.MusicFile = musicFile.String
			}
			mrow = &r
		}
		return nil
	})
	if mrow == nil {
		return ""
	}
	folder := mediaDirAt(s.cfg.DataDir, mrow.Zone, mrow.Mime, mrow.Created)
	orig := filepath.Join(folder, mrow.ID+mrow.Ext)
	if mrow.Zone == "music" && strings.HasPrefix(mrow.Mime, "audio/") && mrow.MusicFile != "" {
		orig = filepath.Join(folder, mrow.MusicFile)
	}
	if isRegularNoSymlink(orig) {
		return mid
	}
	return ""
}

// ChunkStatus implements POST /api/media/chunk/status.
func (s *Service) ChunkStatus(ctx context.Context, user store.UserRow, digest string, total int64, mime, filename string, gpsLat, gpsLng *string) (map[string]any, error) {
	if !sha256HexRe.MatchString(digest) || total <= 0 || total > s.maxUploadBytes() {
		return nil, errValidation("续传参数错误")
	}
	if _, ok := uploadMIMEExt[mime]; !ok {
		return nil, errValidation("续传参数错误")
	}
	key, partial, receipt := s.chunkPaths(user.ID, digest, total, mime, filename, gpsLat, gpsLng)
	mu := lockForChunkKey(key)
	mu.Lock()
	defer mu.Unlock()

	if mid := s.completedUploadID(ctx, receipt, user.ID); mid != "" {
		return map[string]any{"offset": total, "id": mid}, nil
	}
	var pos int64
	if info, err := os.Stat(partial); err == nil {
		pos = info.Size()
	}
	if pos >= total {
		pos = 0
	}
	return map[string]any{"offset": pos}, nil
}

// ApplyFallbackClientGPS sets mediastore GPS on a freshly uploaded image if no EXIF GPS was extracted.
func (s *Service) ApplyFallbackClientGPS(ctx context.Context, mid string, gpsLat, gpsLng *string) error {
	lat, lng := parseClientGPS(gpsLat, gpsLng)
	if lat == nil || lng == nil {
		return nil
	}
	return s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		_, err := conn.ExecContext(
			ctx,
			`UPDATE media SET gps_lat=?, gps_lng=?, gps_source='mediastore', exif_scanned=1
			 WHERE id=? AND mime LIKE 'image/%' AND gps_lat IS NULL AND gps_lng IS NULL`,
			*lat, *lng, mid,
		)
		return err
	})
}

func safeUploadBaseName(filename string) string {
	cleaned := strings.ReplaceAll(filename, "\\", "/")
	base := filepath.Base(cleaned)
	if base == "" || base == "." || base == "/" {
		base = "记录"
	}
	return truncateRunes(base, 200)
}

// SaveUpload implements POST /api/media (and final assembly of POST /api/media/chunk).
func (s *Service) SaveUpload(
	ctx context.Context,
	user store.UserRow,
	clientIP, mime, filename string,
	reader io.Reader,
	gpsLat, gpsLng *string,
	receiptPath string,
	nowSec float64,
) (map[string]any, error) {
	if err := s.rateLimitOrError(ctx, "upload", clientIP, 30, 300, nowSec); err != nil {
		return nil, err
	}
	mimeNorm := strings.ToLower(strings.TrimSpace(strings.SplitN(mime, ";", 2)[0]))
	ext, ok := uploadMIMEExt[mimeNorm]
	if !ok {
		return nil, errValidation("暂不支持这种文件，请使用照片、音频或视频")
	}

	mid := store.NewUUIDHex()
	folder := mediaDirAt(s.cfg.DataDir, "", mimeNorm, nowSec)
	if err := os.MkdirAll(folder, 0o755); err != nil {
		return nil, &DomainError{Status: 503, Detail: "存储写入失败，请检查空间后重试"}
	}
	dstPath := filepath.Join(folder, mid+ext)
	cleanup := func(rmReceipt bool) {
		if rmReceipt && receiptPath != "" {
			_ = os.Remove(receiptPath)
		}
		_ = os.Remove(dstPath)
	}

	outFile, err := os.Create(dstPath)
	if err != nil {
		return nil, &DomainError{Status: 503, Detail: "存储写入失败，请检查空间后重试"}
	}
	maxBytes := s.maxUploadBytes()
	var size int64
	buf := make([]byte, 1024*1024)
	for {
		n, rerr := reader.Read(buf)
		if n > 0 {
			size += int64(n)
			if size > maxBytes {
				_ = outFile.Close()
				cleanup(true)
				return nil, errPayloadTooLarge("文件超过允许大小")
			}
			if _, werr := outFile.Write(buf[:n]); werr != nil {
				_ = outFile.Close()
				cleanup(true)
				return nil, &DomainError{Status: 503, Detail: "存储写入失败，请检查空间后重试"}
			}
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			_ = outFile.Close()
			cleanup(true)
			if receiptPath != "" {
				return nil, &DomainError{Status: 503, Detail: "分片保存失败，请稍后重试"}
			}
			return nil, errValidation("文件无法读取，请重新选择")
		}
	}
	if err := outFile.Close(); err != nil {
		cleanup(true)
		return nil, &DomainError{Status: 503, Detail: "存储写入失败，请检查空间后重试"}
	}
	if size == 0 {
		cleanup(true)
		return nil, errValidation("文件为空")
	}

	var takenAt, finalLat, finalLng *float64
	var gpsSource any
	scanned := 0
	if strings.HasPrefix(mimeNorm, "image/") {
		if !verifyImageFile(dstPath, mimeNorm) {
			cleanup(true)
			return nil, errValidation("图片文件损坏，请重新选择")
		}
		takenAt, finalLat, finalLng = extractImageEXIF(dstPath, "Asia/Shanghai")
		if finalLat != nil && finalLng != nil {
			gpsSource = "exif"
		} else if clat, clng := parseClientGPS(gpsLat, gpsLng); clat != nil && clng != nil {
			finalLat, finalLng = clat, clng
			gpsSource = "mediastore"
		}
		if takenAt != nil || finalLat != nil {
			scanned = 1
		} else {
			scanned = 2
		}
	} else {
		if !sniffMediaFile(dstPath, mimeNorm) {
			cleanup(true)
			return nil, errValidation("文件内容与声明的类型不符，请重新选择")
		}
	}

	var takenArg, latArg, lngArg any
	if takenAt != nil {
		takenArg = *takenAt
	}
	if finalLat != nil {
		latArg = *finalLat
	}
	if finalLng != nil {
		lngArg = *finalLng
	}
	baseName := safeUploadBaseName(filename)

	err = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		if _, err := conn.ExecContext(
			ctx,
			`INSERT INTO media(id,owner,name,mime,size,ext,created,taken_at,gps_lat,gps_lng,gps_source,exif_scanned)
			 VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
			mid, user.ID, baseName, mimeNorm, size, ext, nowSec, takenArg, latArg, lngArg, gpsSource, scanned,
		); err != nil {
			return err
		}
		if receiptPath != "" {
			if err := os.WriteFile(receiptPath, []byte(mid), 0o644); err != nil {
				return &DomainError{Status: 503, Detail: "续传回执保存失败，请稍后重试"}
			}
		}
		return nil
	})
	if err != nil {
		cleanup(true)
		return nil, err
	}
	return map[string]any{
		"id":     mid,
		"mime":   mimeNorm,
		"name":   filename,
		"status": "pending",
	}, nil
}

// UploadChunk implements POST /api/media/chunk.
func (s *Service) UploadChunk(
	ctx context.Context,
	user store.UserRow,
	clientIP, digest string,
	total, offset int64,
	mime, filename string,
	chunk []byte,
	gpsLat, gpsLng *string,
	nowSec float64,
) (map[string]any, error) {
	if !sha256HexRe.MatchString(digest) || offset < 0 || offset >= total {
		return nil, errValidation("分片参数错误")
	}
	if total > s.maxUploadBytes() {
		return nil, errPayloadTooLarge("文件超过允许大小")
	}
	mimeNorm := strings.ToLower(strings.TrimSpace(strings.SplitN(mime, ";", 2)[0]))
	if _, ok := uploadMIMEExt[mimeNorm]; !ok {
		return nil, errValidation("不支持的媒体类型")
	}
	if len(chunk) == 0 || len(chunk) > 2*1024*1024 || offset+int64(len(chunk)) > total {
		return nil, errValidation("分片长度错误")
	}

	key, partial, receipt := s.chunkPaths(user.ID, digest, total, mimeNorm, filename, gpsLat, gpsLng)
	if err := os.MkdirAll(filepath.Dir(partial), 0o755); err != nil {
		return nil, &DomainError{Status: 503, Detail: "分片写入失败，请检查存储空间后重试"}
	}
	mu := lockForChunkKey(key)
	mu.Lock()
	defer mu.Unlock()

	if mid := s.completedUploadID(ctx, receipt, user.ID); mid != "" {
		return map[string]any{"offset": total, "id": mid}, nil
	}
	_ = os.Remove(receipt)

	var pos int64
	if info, err := os.Stat(partial); err == nil {
		pos = info.Size()
	}
	if pos > total {
		_ = os.Remove(partial)
		pos = 0
	}
	if pos != offset && pos != total {
		return map[string]any{"offset": pos}, nil
	}
	if pos == 0 {
		if err := s.rateLimitOrError(ctx, "upload-start", clientIP, 30, 300, nowSec); err != nil {
			return nil, err
		}
	}
	if pos < total {
		f, err := os.OpenFile(partial, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		if err != nil {
			return nil, &DomainError{Status: 503, Detail: "分片写入失败，请检查存储空间后重试"}
		}
		if _, werr := f.Write(chunk); werr != nil {
			_ = f.Close()
			_ = os.Truncate(partial, pos)
			return nil, &DomainError{Status: 503, Detail: "分片写入失败，请检查存储空间后重试"}
		}
		endPos, serr := f.Seek(0, io.SeekEnd)
		_ = f.Close()
		if serr != nil {
			_ = os.Truncate(partial, pos)
			return nil, &DomainError{Status: 503, Detail: "分片写入失败，请检查存储空间后重试"}
		}
		pos = endPos
	}
	if pos < total {
		return map[string]any{"offset": pos}, nil
	}

	// Complete file: verify SHA-256 and pass to SaveUpload.
	pf, err := os.Open(partial)
	if err != nil {
		return nil, &DomainError{Status: 503, Detail: "分片保存失败，请稍后重试"}
	}
	h := sha256.New()
	if _, err := io.Copy(h, pf); err != nil {
		_ = pf.Close()
		return nil, &DomainError{Status: 503, Detail: "分片保存失败，请稍后重试"}
	}
	if hex.EncodeToString(h.Sum(nil)) != digest {
		_ = pf.Close()
		_ = os.Remove(partial)
		return nil, errValidation("文件已变更，请重新上传")
	}
	if _, err := pf.Seek(0, io.SeekStart); err != nil {
		_ = pf.Close()
		return nil, &DomainError{Status: 503, Detail: "分片保存失败，请稍后重试"}
	}
	res, err := s.SaveUpload(ctx, user, clientIP, mimeNorm, filename, pf, gpsLat, gpsLng, receipt, nowSec)
	_ = pf.Close()
	if err != nil {
		var derr *DomainError
		if errors.As(err, &derr) && (derr.Status == 413 || derr.Status == 422) {
			_ = os.Remove(partial)
		}
		return nil, err
	}
	_ = os.Remove(partial)
	res["offset"] = total
	return res, nil
}
