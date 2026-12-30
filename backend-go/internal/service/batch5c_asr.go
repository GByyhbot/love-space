package service

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

const (
	ASRMaxBytes = 10 * 1024 * 1024
	asrModelRel = "asr/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"
)

var asrGate sync.Mutex

func (s *Service) asrModelDir() string {
	if override := strings.TrimSpace(os.Getenv("ASR_MODEL_DIR")); override != "" {
		return override
	}
	return filepath.Join(s.cfg.DataDir, filepath.FromSlash(asrModelRel))
}

func (s *Service) asrIsReady() bool {
	d := s.asrModelDir()
	return isRegularNoSymlink(filepath.Join(d, "model.int8.onnx")) && isRegularNoSymlink(filepath.Join(d, "tokens.txt"))
}

func (s *Service) asrTranscribeFile(ctx context.Context, src string) (string, error) {
	if !s.asrIsReady() {
		return "", &DomainError{Status: 503, Detail: "识别模型未就绪"}
	}
	asrGate.Lock()
	defer asrGate.Unlock()

	tmpDir, err := os.MkdirTemp("", "asr-")
	if err != nil {
		return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
	}
	defer func() { _ = os.RemoveAll(tmpDir) }()

	wavPath := filepath.Join(tmpDir, "in.wav")
	if strings.ToLower(filepath.Ext(src)) == ".wav" {
		if err := copyFileAtomic(src, wavPath); err != nil {
			return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
		}
	} else {
		if _, err := exec.LookPath("ffmpeg"); err != nil {
			return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
		}
		fctx, cancel := context.WithTimeout(ctx, 60*time.Second)
		cmd := exec.CommandContext(fctx, "ffmpeg", "-y", "-i", src, "-ac", "1", "-ar", "16000", "-sample_fmt", "s16", wavPath)
		err := cmd.Run()
		cancel()
		if err != nil {
			if errors.Is(err, context.DeadlineExceeded) {
				return "", &DomainError{Status: 504, Detail: "识别超时（60 秒），请稍后重试"}
			}
			return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
		}
	}

	worker := strings.TrimSpace(os.Getenv("ASR_WORKER_SCRIPT"))
	if worker == "" {
		for _, cand := range []string{"/app/app/asr_worker.py", "app/asr_worker.py"} {
			if isRegularNoSymlink(cand) {
				worker = cand
				break
			}
		}
	}
	pyBin := "python3"
	if _, err := exec.LookPath(pyBin); err != nil {
		pyBin = "python"
	}
	outJSON := filepath.Join(tmpDir, store.NewUUIDHex()+".json")
	rctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	cmd := exec.CommandContext(rctx, pyBin, worker)
	env := os.Environ()
	env = append(env, "ASR_WAV="+wavPath, "ASR_MODEL="+s.asrModelDir(), "ASR_OUT="+outJSON)
	pylib := filepath.Join(filepath.Dir(s.asrModelDir()), "pylib")
	if info, serr := os.Stat(pylib); serr == nil && info.IsDir() {
		env = append(env, "PYTHONPATH="+pylib+string(os.PathListSeparator)+os.Getenv("PYTHONPATH"))
	}
	cmd.Env = env
	if err := cmd.Run(); err != nil {
		if errors.Is(rctx.Err(), context.DeadlineExceeded) {
			return "", &DomainError{Status: 504, Detail: "识别超时（60 秒），请稍后重试"}
		}
		return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
	}
	raw, err := os.ReadFile(outJSON)
	if err != nil {
		return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
	}
	var parsed struct {
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &parsed) != nil {
		return "", &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
	}
	return strings.TrimSpace(parsed.Text), nil
}

// TranscribeASR implements POST /api/asr (app/main.py:api_asr).
func (s *Service) TranscribeASR(ctx context.Context, user store.UserRow, mediaID string, upName, upMime string, upBytes []byte, hasUpload bool) (map[string]any, error) {
	if !hasUpload && mediaID == "" {
		return nil, errValidation("请上传音频文件或提供 media_id")
	}
	if !s.asrIsReady() {
		return nil, &DomainError{Status: 503, Detail: "识别模型未就绪"}
	}

	if hasUpload {
		if !strings.HasPrefix(strings.ToLower(strings.TrimSpace(upMime)), "audio/") {
			return nil, errValidation("仅支持音频文件")
		}
		if len(upBytes) > ASRMaxBytes {
			return nil, errValidation("音频超过 10MB 上限")
		}
		if len(upBytes) == 0 {
			return nil, errValidation("文件为空")
		}
		ext := strings.ToLower(filepath.Ext(upName))
		if ext == "" {
			ext = ".m4a"
		}
		tmpDir, err := os.MkdirTemp("", "asr-up-")
		if err != nil {
			return nil, &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
		}
		defer func() { _ = os.RemoveAll(tmpDir) }()
		src := filepath.Join(tmpDir, "in"+ext)
		if err := os.WriteFile(src, upBytes, 0o600); err != nil {
			return nil, &DomainError{Status: 500, Detail: "识别失败，请稍后重试"}
		}
		text, err := s.asrTranscribeFile(ctx, src)
		if err != nil {
			return nil, err
		}
		return map[string]any{"text": text, "cached": false}, nil
	}

	// media_id mode
	row, err := s.store.GetMediaByID(ctx, mediaID)
	if err != nil {
		return nil, err
	}
	allowed := false
	if row != nil {
		allowed, err = s.isMediaVisible(ctx, row, user.ID)
		if err != nil {
			return nil, err
		}
	}
	if row == nil || !allowed {
		return nil, errNotFound("语音记录不存在")
	}
	if !strings.HasPrefix(row.Mime, "audio/") {
		return nil, errValidation("该媒体不是音频，无法转文字")
	}
	var cached string
	_ = s.store.MainDB().QueryRowContext(ctx, `SELECT COALESCE(transcript,'') FROM media WHERE id=?`, row.ID).Scan(&cached)
	if cached != "" {
		return map[string]any{"text": cached, "cached": true}, nil
	}
	src := s.resolveMediaOriginalPath(*row)
	if src == "" {
		return nil, errNotFound("语音文件已缺失")
	}
	text, err := s.asrTranscribeFile(ctx, src)
	if err != nil {
		return nil, err
	}
	if text != "" {
		_ = s.store.WithImmediateTx(ctx, func(ctx context.Context, conn *sql.Conn) error {
			_, uerr := conn.ExecContext(ctx, `UPDATE media SET transcript=? WHERE id=?`, text, row.ID)
			return uerr
		})
	}
	return map[string]any{"text": text, "cached": false}, nil
}
