package service

import (
	"archive/zip"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"

	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	backupEncMagic  = "LOVEENC1\n"
	backupPBKDFIter = 480000
	backupManifestV = 2
)

var backupOpMu sync.Mutex

// encryptLoveEnc1 matches app/backups.py:encrypt_bytes byte-for-byte.
func encryptLoveEnc1(plaintext []byte, password string) ([]byte, error) {
	salt := make([]byte, 16)
	nonce := make([]byte, 12)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	key, err := pbkdf2.Key(sha256.New, password, salt, backupPBKDFIter, 32)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	aad := make([]byte, 0, len(salt)+len(backupEncMagic))
	aad = append(aad, salt...)
	aad = append(aad, backupEncMagic...)
	ct := gcm.Seal(nil, nonce, plaintext, aad)

	saltB64 := base64.StdEncoding.EncodeToString(salt)
	nonceB64 := base64.StdEncoding.EncodeToString(nonce)
	out := make([]byte, 0, len(backupEncMagic)+len(saltB64)+len(nonceB64)+2+len(ct))
	out = append(out, backupEncMagic...)
	out = append(out, saltB64...)
	out = append(out, '\n')
	out = append(out, nonceB64...)
	out = append(out, '\n')
	out = append(out, ct...)
	return out, nil
}

func sqlQuotePath(p string) string {
	return "'" + strings.ReplaceAll(p, "'", "''") + "'"
}

func addFileToZipWithMethod(ctx context.Context, zw *zip.Writer, entryName, srcPath string, method uint16) (int64, error) {
	f, err := os.Open(srcPath)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return 0, err
	}
	hdr, err := zip.FileInfoHeader(info)
	if err != nil {
		return 0, err
	}
	hdr.Name = entryName
	hdr.Method = method
	w, err := zw.CreateHeader(hdr)
	if err != nil {
		return 0, err
	}
	if info.Size() < backupChunk {
		return io.Copy(w, cancellableFile{ctx, f})
	}
	return copyArchiveFile(ctx, w, f)
}

// CreateManualBackup implements POST /api/backups (anchor='manual').
func (s *Service) CreateManualBackup(ctx context.Context, user store.UserRow, clientIP string, nowSec float64) (map[string]any, error) {
	if user.Admin != 1 {
		return nil, &DomainError{Status: 403, Detail: "完整备份由服务器管理员操作；个人记录可在导出中下载"}
	}
	if err := s.rateLimitOrError(ctx, "backup", clientIP, 5, 300, nowSec); err != nil {
		return nil, err
	}
	result, e := s.makeBackup(ctx, nowSec, false)
	if e == nil {
		if err := s.retryReplica(ctx); err != nil {
			log.Print("backup replica pending")
		}
	}
	return result, e
}
func (s *Service) makeBackup(ctx context.Context, nowSec float64, automatic bool) (map[string]any, error) {
	password := os.Getenv("BACKUP_PASSWORD")
	if password == "" {
		return nil, &DomainError{Status: 503, Detail: "服务器未配置备份密码，已拒绝生成明文备份；请联系管理员设置 BACKUP_PASSWORD"}
	}

	backupOpMu.Lock()
	defer backupOpMu.Unlock()

	if err := s.reapInterrupted(); err != nil {
		return nil, err
	}
	if err := backupSpace(s.cfg.DataDir); err != nil {
		return nil, &DomainError{Status: 503, Detail: "备份空间不足或无法读取存储"}
	}
	backupsDir := filepath.Join(s.cfg.DataDir, "backups")
	if err := os.MkdirAll(backupsDir, 0o755); err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（OSError），请检查存储空间和备份目录权限"}
	}
	secretPath := filepath.Join(s.cfg.DataDir, "secret.key")
	secretKey, err := os.ReadFile(secretPath)
	if err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（SecretKeyError），请检查存储空间和备份目录权限"}
	}

	stamp := time.Unix(int64(nowSec), 0).UTC().Format("20060102-150405")
	suffix := store.NewUUIDHex()
	if len(suffix) > 6 {
		suffix = suffix[:6]
	}
	targetName := fmt.Sprintf("backup-%s-%s.zip.enc", stamp, suffix)
	targetPath := filepath.Join(backupsDir, targetName)

	workDir, err := os.MkdirTemp(backupsDir, ".building-")
	if err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（TempDirError），请检查存储空间和备份目录权限"}
	}
	defer func() { _ = os.RemoveAll(workDir) }()
	lease, err := os.OpenFile(filepath.Join(workDir, ".love-backup-lock"), os.O_CREATE|os.O_EXCL|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	defer lease.Close()
	if err = holdBackup(lease); err != nil {
		return nil, err
	}

	// 1. Consistent SQLite snapshots via VACUUM INTO (use dedicated connection since MainDB is read-only)
	snapPath := filepath.Join(workDir, "love.db")
	srcDB, err := sql.Open("sqlite", filepath.Join(s.cfg.DataDir, "love.db")+"?_pragma=busy_timeout(5000)")
	if err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（SnapshotOpenError），请检查存储空间和备份目录权限"}
	}
	_, verr := srcDB.ExecContext(ctx, "VACUUM INTO "+sqlQuotePath(snapPath))
	_ = srcDB.Close()
	if verr != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（SnapshotError），请检查存储空间和备份目录权限"}
	}

	periodSrc := filepath.Join(s.cfg.DataDir, "period.db")
	hasPeriod := isRegularNoSymlink(periodSrc)
	periodSnap := filepath.Join(workDir, "period.db")
	if hasPeriod {
		pdb, perr := sql.Open("sqlite", periodSrc+"?_pragma=busy_timeout(5000)")
		if perr != nil {
			return nil, &DomainError{Status: 500, Detail: "备份失败（PeriodOpenError），请检查存储空间和备份目录权限"}
		}
		_, verr := pdb.ExecContext(ctx, "VACUUM INTO "+sqlQuotePath(periodSnap))
		_ = pdb.Close()
		if verr != nil {
			return nil, &DomainError{Status: 500, Detail: "备份失败（PeriodSnapshotError），请检查存储空间和备份目录权限"}
		}
	}

	// 2. Build zip archive
	zipPath := filepath.Join(workDir, "snapshot.partial")
	zf, err := os.Create(zipPath)
	if err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（CreateZipError），请检查存储空间和备份目录权限"}
	}
	zw := zip.NewWriter(&archiveWriter{file: zf})
	closeZipFail := func(tag string) (map[string]any, error) {
		_ = zw.Close()
		_ = zf.Close()
		return nil, &DomainError{Status: 500, Detail: "备份失败（" + tag + "），请检查存储空间和备份目录权限"}
	}

	if _, err := addFileToZipWithMethod(ctx, zw, "love.db", snapPath, zip.Deflate); err != nil {
		return closeZipFail("LoveDBWriteError")
	}
	if hasPeriod {
		if _, err := addFileToZipWithMethod(ctx, zw, "period.db", periodSnap, zip.Deflate); err != nil {
			return closeZipFail("PeriodWriteError")
		}
	}
	encKey, err := encryptLoveEnc1(secretKey, password)
	if err != nil {
		return closeZipFail("EncryptKeyError")
	}
	if w, err := zw.Create("secret.key.enc"); err != nil {
		return closeZipFail("KeyEntryError")
	} else if _, err := w.Write(encKey); err != nil {
		return closeZipFail("KeyWriteError")
	}
	manifestJSON, _ := marshalCompactNoEscape(map[string]any{
		"version":    backupManifestV,
		"created":    nowSec,
		"has_period": hasPeriod,
	})
	if w, err := zw.Create("manifest.json"); err != nil {
		return closeZipFail("ManifestError")
	} else if _, err := io.WriteString(w, manifestJSON); err != nil {
		return closeZipFail("ManifestWriteError")
	}

	// 3. Include media files from snapshot
	reader, err := sql.Open("sqlite", snapPath)
	if err != nil {
		return closeZipFail("SnapReaderError")
	}
	defer reader.Close()
	var mHasTable int
	_ = reader.QueryRowContext(ctx, `SELECT count(*) FROM sqlite_master WHERE type='table' AND name='media'`).Scan(&mHasTable)
	if mHasTable > 0 {
		mRows, err := reader.QueryContext(ctx, `SELECT id, ext, COALESCE(preview,''), mime, created, COALESCE(zone,''), COALESCE(music_file,''), attached, size FROM media`)
		if err != nil {
			// Fallback for older test schemas lacking music_file
			mRows, err = reader.QueryContext(ctx, `SELECT id, ext, COALESCE(preview,''), mime, created, COALESCE(zone,''), '', attached, size FROM media`)
		}
		if err != nil {
			return closeZipFail("MediaQueryError")
		}
		seen := make(map[string]bool)
		type bMedia struct {
			id, ext, preview, mime, zone, musicFile string
			created                                 float64
			attached                                int
			size                                    int64
		}
		var list []bMedia
		for mRows.Next() {
			var m bMedia
			if err := mRows.Scan(&m.id, &m.ext, &m.preview, &m.mime, &m.created, &m.zone, &m.musicFile, &m.attached, &m.size); err != nil {
				_ = mRows.Close()
				return closeZipFail("MediaScanError")
			}
			list = append(list, m)
		}
		_ = mRows.Close()

		for _, m := range list {
			isMusic := m.zone == "music" && m.musicFile != ""
			row := store.MediaFileRow{ID: m.id, Ext: m.ext, Mime: m.mime, Created: m.created, Zone: m.zone, MusicFile: m.musicFile}
			src := s.resolveMediaOriginalPath(row)
			if src != "" {
				entryName := "media/" + filepath.Base(src)
				if isMusic {
					entryName = "media/music/" + filepath.Base(src)
				}
				if seen[entryName] {
					_ = zw.Close()
					_ = zf.Close()
					return nil, &DomainError{Status: 503, Detail: "备份媒体条目重名冲突，已停止备份：" + m.id}
				}
				seen[entryName] = true
				written, err := addFileToZipWithMethod(ctx, zw, entryName, src, zip.Store)
				if err != nil {
					return closeZipFail("MediaWriteError")
				}
				if m.attached == 1 && written != m.size {
					_ = zw.Close()
					_ = zf.Close()
					return nil, &DomainError{Status: 503, Detail: "媒体原件大小不符，已停止备份：" + m.id}
				}
			} else if m.attached == 1 {
				_ = zw.Close()
				_ = zf.Close()
				return nil, &DomainError{Status: 503, Detail: "媒体原件缺失，已停止备份：" + m.id}
			}
			if !isMusic {
				folder := mediaDirAt(s.cfg.DataDir, m.zone, m.mime, m.created)
				extraSet := make(map[string]bool)
				if m.preview != "" {
					extraSet[m.preview] = true
				}
				if strings.HasPrefix(m.mime, "video/") {
					extraSet[m.id+".preview.jpg"] = true
				}
				var extras []string
				for k := range extraSet {
					extras = append(extras, k)
				}
				sort.Strings(extras)
				for _, name := range extras {
					if filepath.Base(name) != name || strings.Contains(name, `\`) {
						_ = zw.Close()
						_ = zf.Close()
						return nil, &DomainError{Status: 503, Detail: "无效预览文件名"}
					}
					prevPath := filepath.Join(folder, name)
					entry := "media/" + name
					if isRegularNoSymlink(prevPath) && !seen[entry] {
						seen[entry] = true
						if _, err := addFileToZipWithMethod(ctx, zw, entry, prevPath, zip.Store); err != nil {
							return closeZipFail("PreviewWriteError")
						}
					}
				}
			}
		}
	}

	// 4. Include bubbles/*
	bubblesRoot := filepath.Join(s.cfg.DataDir, "bubbles")
	if info, err := os.Stat(bubblesRoot); err == nil && info.IsDir() {
		var bfiles []string
		_ = filepath.WalkDir(bubblesRoot, func(p string, d fs.DirEntry, werr error) error {
			if werr != nil || d.IsDir() || d.Type()&os.ModeSymlink != 0 {
				return nil
			}
			bfiles = append(bfiles, p)
			return nil
		})
		sort.Strings(bfiles)
		for _, bp := range bfiles {
			rel, err := filepath.Rel(bubblesRoot, bp)
			if err != nil {
				continue
			}
			if _, err := addFileToZipWithMethod(ctx, zw, "bubbles/"+filepath.ToSlash(rel), bp, zip.Store); err != nil {
				return closeZipFail("BubbleWriteError")
			}
		}
	}

	if err := zw.Close(); err != nil {
		_ = zf.Close()
		return nil, &DomainError{Status: 500, Detail: "备份失败（CloseZipError），请检查存储空间和备份目录权限"}
	}
	if err := zf.Sync(); err != nil {
		_ = zf.Close()
		return nil, &DomainError{Status: 500, Detail: "备份失败（SyncFileError）"}
	}
	if err := zf.Close(); err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（CloseFileError），请检查存储空间和备份目录权限"}
	}

	// 5. Encrypt zip archive to LOVEENC1 format
	encTmp := filepath.Join(workDir, targetName)
	shaHex, err := s.sealAndCheck(ctx, zipPath, encTmp, password, secretKey, hasPeriod)
	if err != nil {
		return nil, &DomainError{Status: 503, Detail: "隔离恢复验证失败，本次未发布，请检查备份、密钥及可用空间"}
	}
	if err := os.Rename(encTmp, targetPath); err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（RenameError），请检查存储空间和备份目录权限"}
	}
	syncFolder(backupsDir)
	fi, err := os.Stat(targetPath)
	if err != nil {
		return nil, &DomainError{Status: 500, Detail: "备份失败（StatError），请检查存储空间和备份目录权限"}
	}

	anchor := "last_backup_manual"
	if automatic {
		anchor = "last_backup"
		nowSec = float64(time.Now().UnixMilli()) / 1000
	}
	if err := s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
		var raw string
		_ = conn.QueryRowContext(ctx, `SELECT value FROM settings WHERE key='backup_health_v1'`).Scan(&raw)
		health := make(map[string]json.RawMessage)
		if strings.TrimSpace(raw) != "" {
			if err := json.Unmarshal([]byte(raw), &health); err != nil {
				return err
			}
			if health == nil {
				return fmt.Errorf("invalid backup history")
			}
		}
		replica := "disabled"
		if strings.TrimSpace(os.Getenv("BACKUP_EXTRA_DIR")) != "" {
			replica = "pending"
		}
		health[targetName], _ = json.Marshal(map[string]any{
			"size":        fi.Size(),
			"mtime":       fi.ModTime().UnixNano(),
			"sha256":      shaHex,
			"verified_at": nowSec,
			"replica":     replica, "retry_at": 0,
		})
		if automatic {
			if _, err := conn.ExecContext(ctx, "INSERT OR REPLACE INTO settings(key,value) VALUES('backup_retry_at','0')"); err != nil {
				return err
			}
		}
		hb, _ := json.Marshal(health)
		if _, err := conn.ExecContext(ctx, `INSERT OR REPLACE INTO settings(key, value) VALUES ('backup_health_v1', ?)`, string(hb)); err != nil {
			return err
		}
		_, err := conn.ExecContext(ctx, `INSERT OR REPLACE INTO settings(key, value) VALUES (?, ?)`, anchor, fmt.Sprintf("%.3f", nowSec))
		return err
	}); err != nil {
		return nil, err
	}

	if err := pruneBackups(backupsDir, targetName); err != nil {
		log.Print("backup retention failed")
	}
	if err := s.pruneHistory(ctx, backupsDir); err != nil {
		log.Print("backup history pending")
	}
	return map[string]any{"name": targetName}, nil
}
