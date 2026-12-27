package crypto

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	purposePrivateRecord = "love-space:private-record:v1"
	purposeOwnerSealed   = "love-space:owner-sealed:v1"
	fernetVersion        = 0x80
	fernetMinLen         = 1 + 8 + 16 + 16 + 32 // version + timestamp + iv + 1 block + hmac
)

// PrivateRecordEnvelope matches Python app/security.py:private_record_encrypt output.
type PrivateRecordEnvelope struct {
	Version    int    `json:"version"`
	Nonce      string `json:"nonce"`
	Ciphertext string `json:"ciphertext"`
}

// DigestToken returns the lowercase SHA-256 hex digest matching app/security.py:digest_token.
func DigestToken(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])
}

// KeyStore loads secret.key strictly read-only (never creates it) and caches derived keys
// keyed by file metadata (path, size, modTime).
type KeyStore struct {
	keyPath string

	mu            sync.RWMutex
	loaded        bool
	size          int64
	modTime       time.Time
	rawKey        []byte // 32 decoded bytes
	privateRecKey []byte // HKDF(rawKey, purposePrivateRecord)
	ownerSealKey  []byte // HKDF(rawKey, purposeOwnerSealed)
}

// NewKeyStore returns a KeyStore reading <dataDir>/secret.key on demand.
func NewKeyStore(dataDir string) *KeyStore {
	return &KeyStore{
		keyPath: filepath.Join(dataDir, "secret.key"),
	}
}

func decodeBase64URL(s string) ([]byte, error) {
	trimmed := strings.TrimSpace(s)
	if out, err := base64.URLEncoding.DecodeString(trimmed); err == nil {
		return out, nil
	}
	return base64.RawURLEncoding.DecodeString(trimmed)
}

func (ks *KeyStore) loadKeys() (rawKey, privateRecKey, ownerSealKey []byte, err error) {
	info, err := os.Stat(ks.keyPath)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("read secret.key stat: %w", err)
	}
	if !info.Mode().IsRegular() {
		return nil, nil, nil, errors.New("secret.key is not a regular file")
	}

	ks.mu.RLock()
	if ks.loaded && ks.size == info.Size() && ks.modTime.Equal(info.ModTime()) {
		raw, priv, owner := ks.rawKey, ks.privateRecKey, ks.ownerSealKey
		ks.mu.RUnlock()
		return raw, priv, owner, nil
	}
	ks.mu.RUnlock()

	data, err := os.ReadFile(ks.keyPath)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("read secret.key: %w", err)
	}
	decoded, err := decodeBase64URL(string(data))
	if err != nil {
		return nil, nil, nil, fmt.Errorf("decode secret.key: %w", err)
	}
	if len(decoded) != 32 {
		return nil, nil, nil, fmt.Errorf("unexpected secret.key length: %d", len(decoded))
	}

	privKey, err := hkdf.Key(sha256.New, decoded, nil, purposePrivateRecord, 32)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive private record key: %w", err)
	}
	ownerKey, err := hkdf.Key(sha256.New, decoded, nil, purposeOwnerSealed, 32)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive owner sealed key: %w", err)
	}

	ks.mu.Lock()
	ks.loaded = true
	ks.size = info.Size()
	ks.modTime = info.ModTime()
	ks.rawKey = decoded
	ks.privateRecKey = privKey
	ks.ownerSealKey = ownerKey
	ks.mu.Unlock()

	return decoded, privKey, ownerKey, nil
}

// DecryptPrivateRecord decrypts an AES-256-GCM record-bound envelope matching
// app/security.py:private_record_decrypt.
func (ks *KeyStore) DecryptPrivateRecord(recordID, kind string, env PrivateRecordEnvelope) ([]byte, error) {
	_, privKey, _, err := ks.loadKeys()
	if err != nil {
		return nil, err
	}
	nonce, err := decodeBase64URL(env.Nonce)
	if err != nil {
		return nil, fmt.Errorf("decode nonce: %w", err)
	}
	ciphertext, err := decodeBase64URL(env.Ciphertext)
	if err != nil {
		return nil, fmt.Errorf("decode ciphertext: %w", err)
	}
	block, err := aes.NewCipher(privKey)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(nonce))
	if err != nil {
		return nil, err
	}
	aad := []byte(fmt.Sprintf("%s:%s:%s", purposePrivateRecord, kind, recordID))
	plaintext, err := gcm.Open(nil, nonce, ciphertext, aad)
	if err != nil {
		return nil, errors.New("私密记录密文无法验证")
	}
	return plaintext, nil
}

// OpenOwnerSealed decrypts a Fernet token encrypted with PURPOSE_OWNER_SEALED, falling back
// to the raw master key matching app/security.py:decrypt_with_fallback.
func (ks *KeyStore) OpenOwnerSealed(token string) (string, error) {
	rawKey, _, ownerKey, err := ks.loadKeys()
	if err != nil {
		return "", err
	}
	if out, err := fernetDecrypt(ownerKey, token); err == nil {
		return string(out), nil
	}
	out, err := fernetDecrypt(rawKey, token)
	if err != nil {
		return "", errors.New("这份心愿的密文已失效，无法打开")
	}
	return string(out), nil
}

// fernetDecrypt implements Fernet token verification and decryption without TTL expiration.
// Format: version(1) || timestamp(8) || iv(16) || ciphertext(N*16) || hmac-sha256(32).
func fernetDecrypt(key32 []byte, token string) ([]byte, error) {
	if len(key32) != 32 {
		return nil, errors.New("invalid fernet key length")
	}
	raw, err := decodeBase64URL(token)
	if err != nil {
		return nil, fmt.Errorf("decode fernet token: %w", err)
	}
	if len(raw) < fernetMinLen || raw[0] != fernetVersion {
		return nil, errors.New("invalid fernet token format")
	}
	signingKey := key32[:16]
	encryptionKey := key32[16:32]

	msg := raw[:len(raw)-32]
	macReceived := raw[len(raw)-32:]
	h := hmac.New(sha256.New, signingKey)
	h.Write(msg)
	if !hmac.Equal(h.Sum(nil), macReceived) {
		return nil, errors.New("invalid fernet hmac")
	}

	iv := raw[9:25]
	ct := raw[25 : len(raw)-32]
	if len(ct) == 0 || len(ct)%aes.BlockSize != 0 {
		return nil, errors.New("invalid fernet ciphertext length")
	}
	block, err := aes.NewCipher(encryptionKey)
	if err != nil {
		return nil, err
	}
	pt := make([]byte, len(ct))
	cipher.NewCBCDecrypter(block, iv).CryptBlocks(pt, ct)
	return pkcs7Unpad(pt, aes.BlockSize)
}

func pkcs7Unpad(data []byte, blockSize int) ([]byte, error) {
	if len(data) == 0 || len(data)%blockSize != 0 {
		return nil, errors.New("invalid padded length")
	}
	padLen := int(data[len(data)-1])
	if padLen == 0 || padLen > blockSize || padLen > len(data) {
		return nil, errors.New("invalid padding byte")
	}
	expected := bytes.Repeat([]byte{byte(padLen)}, padLen)
	if !bytes.Equal(data[len(data)-padLen:], expected) {
		return nil, errors.New("invalid padding bytes")
	}
	return data[:len(data)-padLen], nil
}
