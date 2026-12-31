package crypto

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	purposePrivateRecord = "love-space:private-record:v1"
	purposeOwnerSealed   = "love-space:owner-sealed:v1"
	purposeWebPushVAPID  = "love-space:web-push-vapid:v1"
	purposeWebPushSub    = "love-space:webpush-subscription:v1"
	purposeChannelConfig = "love-space:channel-config:v1"
	purposePoseAI        = "love-space:pose-ai-config:v1"
	purposeMusicCookie   = "love-space:music:v1"
	fernetVersion        = 0x80
	fernetMinLen         = 1 + 8 + 16 + 16 + 32 // version + timestamp + iv + 1 block + hmac
)

var p256OrderMinusOne = func() *big.Int {
	order, _ := new(big.Int).SetString("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551", 16)
	return order.Sub(order, big.NewInt(1))
}()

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

	mu             sync.RWMutex
	loaded         bool
	size           int64
	modTime        time.Time
	rawFileBytes   []byte // exact secret.key file bytes (used by WebPush VAPID HKDF)
	rawKey         []byte // 32 decoded bytes
	privateRecKey  []byte // HKDF(rawKey, purposePrivateRecord)
	ownerSealKey   []byte // HKDF(rawKey, purposeOwnerSealed)
	webPushSubKey  []byte // HKDF(rawKey, purposeWebPushSub)
	channelCfgKey  []byte // HKDF(rawKey, purposeChannelConfig)
	poseAIKey      []byte // HKDF(rawKey, purposePoseAI)
	musicCookieKey []byte // HKDF(rawKey, purposeMusicCookie)
	webPushPubKey  string // cached uncompressed P-256 X9.62 base64url (no padding)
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
	subKey, err := hkdf.Key(sha256.New, decoded, nil, purposeWebPushSub, 32)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive webpush sub key: %w", err)
	}
	chKey, err := hkdf.Key(sha256.New, decoded, nil, purposeChannelConfig, 32)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive channel config key: %w", err)
	}
	poseKey, err := hkdf.Key(sha256.New, decoded, nil, purposePoseAI, 32)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive pose-ai key: %w", err)
	}
	musicKey, err := hkdf.Key(sha256.New, decoded, nil, purposeMusicCookie, 32)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive music cookie key: %w", err)
	}
	vapidPub, err := deriveWebPushPublicKey(data)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("derive webpush public key: %w", err)
	}

	ks.mu.Lock()
	ks.loaded = true
	ks.size = info.Size()
	ks.modTime = info.ModTime()
	ks.rawFileBytes = data
	ks.rawKey = decoded
	ks.privateRecKey = privKey
	ks.ownerSealKey = ownerKey
	ks.webPushSubKey = subKey
	ks.channelCfgKey = chKey
	ks.poseAIKey = poseKey
	ks.musicCookieKey = musicKey
	ks.webPushPubKey = vapidPub
	ks.mu.Unlock()

	return decoded, privKey, ownerKey, nil
}

// SealChannelConfig encrypts plaintext with PURPOSE_CHANNEL_CONFIG into a Fernet token.
func (ks *KeyStore) SealChannelConfig(plaintext []byte) (string, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return "", err
	}
	ks.mu.RLock()
	key := ks.channelCfgKey
	ks.mu.RUnlock()
	return fernetEncrypt(key, plaintext, uint64(time.Now().Unix()))
}

// SealOwner encrypts content with PURPOSE_OWNER_SEALED into a Fernet token.
func (ks *KeyStore) SealOwner(content string) (string, error) {
	_, _, ownerKey, err := ks.loadKeys()
	if err != nil {
		return "", err
	}
	return fernetEncrypt(ownerKey, []byte(content), uint64(time.Now().Unix()))
}

// SealPoseAI encrypts plaintext with PURPOSE_POSE_AI into a Fernet token.
func (ks *KeyStore) SealPoseAI(plaintext []byte) (string, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return "", err
	}
	ks.mu.RLock()
	key := ks.poseAIKey
	ks.mu.RUnlock()
	return fernetEncrypt(key, plaintext, uint64(time.Now().Unix()))
}

// SealWebPushSub encrypts plaintext with PURPOSE_WEBPUSH_SUB into a Fernet token.
func (ks *KeyStore) SealWebPushSub(plaintext []byte) (string, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return "", err
	}
	ks.mu.RLock()
	key := ks.webPushSubKey
	ks.mu.RUnlock()
	return fernetEncrypt(key, plaintext, uint64(time.Now().Unix()))
}

// SealMusicCookie encrypts plaintext with purposeMusicCookie into a Fernet token.
func (ks *KeyStore) SealMusicCookie(plaintext []byte) (string, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return "", err
	}
	ks.mu.RLock()
	key := ks.musicCookieKey
	ks.mu.RUnlock()
	return fernetEncrypt(key, plaintext, uint64(time.Now().Unix()))
}

// OpenMusicCookie decrypts a Fernet token encrypted with purposeMusicCookie.
func (ks *KeyStore) OpenMusicCookie(token string) ([]byte, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return nil, err
	}
	ks.mu.RLock()
	key := ks.musicCookieKey
	ks.mu.RUnlock()
	return fernetDecrypt(key, token)
}

// OpenWebPushSub decrypts a Fernet token encrypted with PURPOSE_WEBPUSH_SUB.
func (ks *KeyStore) OpenWebPushSub(token string) ([]byte, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return nil, err
	}
	ks.mu.RLock()
	key := ks.webPushSubKey
	ks.mu.RUnlock()
	return fernetDecrypt(key, token)
}

// RawSecretKey returns a copy of the exact secret.key file bytes (matching Python app/security.py:secret_key).
func (ks *KeyStore) RawSecretKey() ([]byte, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return nil, err
	}
	ks.mu.RLock()
	out := make([]byte, len(ks.rawFileBytes))
	copy(out, ks.rawFileBytes)
	ks.mu.RUnlock()
	return out, nil
}

func fernetEncrypt(key32, plaintext []byte, ts uint64) (string, error) {
	if len(key32) != 32 {
		return "", errors.New("invalid fernet key length")
	}
	signingKey := key32[:16]
	encryptionKey := key32[16:32]

	block, err := aes.NewCipher(encryptionKey)
	if err != nil {
		return "", err
	}
	iv := make([]byte, aes.BlockSize)
	if _, err := rand.Read(iv); err != nil {
		return "", err
	}
	padLen := aes.BlockSize - (len(plaintext) % aes.BlockSize)
	padded := make([]byte, len(plaintext)+padLen)
	copy(padded, plaintext)
	for i := len(plaintext); i < len(padded); i++ {
		padded[i] = byte(padLen)
	}
	ct := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(ct, padded)

	var buf bytes.Buffer
	buf.WriteByte(fernetVersion)
	var tsBytes [8]byte
	binary.BigEndian.PutUint64(tsBytes[:], ts)
	buf.Write(tsBytes[:])
	buf.Write(iv)
	buf.Write(ct)

	h := hmac.New(sha256.New, signingKey)
	h.Write(buf.Bytes())
	buf.Write(h.Sum(nil))
	return base64.URLEncoding.EncodeToString(buf.Bytes()), nil
}

// OpenPoseAI decrypts a Fernet token encrypted with PURPOSE_POSE_AI (no legacy fallback).
func (ks *KeyStore) OpenPoseAI(token string) ([]byte, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return nil, err
	}
	ks.mu.RLock()
	key := ks.poseAIKey
	ks.mu.RUnlock()
	return fernetDecrypt(key, token)
}

// deriveWebPushPublicKey matches app/webpush.py:public_key().
// Python feeds secret_key() (the raw base64 ASCII file bytes) directly into HKDF.
func vapidScalar(rawFileBytes []byte) ([]byte, error) {
	seed, err := hkdf.Key(sha256.New, rawFileBytes, nil, purposeWebPushVAPID, 32)
	if err != nil {
		return nil, err
	}
	scalar := new(big.Int).SetBytes(seed)
	scalar.Mod(scalar, p256OrderMinusOne)
	scalar.Add(scalar, big.NewInt(1))
	var scalarBytes [32]byte
	scalar.FillBytes(scalarBytes[:])
	return scalarBytes[:], nil
}
func (ks *KeyStore) VAPIDPrivateKey() (string, error) {
	raw, e := ks.RawSecretKey()
	if e != nil {
		return "", e
	}
	key, e := vapidScalar(raw)
	if e != nil {
		return "", e
	}
	return base64.RawURLEncoding.EncodeToString(key), nil
}
func (ks *KeyStore) OpenChannel(token string) ([]byte, error) {
	raw, _, _, e := ks.loadKeys()
	if e != nil {
		return nil, e
	}
	ks.mu.RLock()
	key := ks.channelCfgKey
	ks.mu.RUnlock()
	data, e := fernetDecrypt(key, token)
	if e != nil {
		return fernetDecrypt(raw, token)
	}
	return data, nil
}
func deriveWebPushPublicKey(rawFileBytes []byte) (string, error) {
	b, err := vapidScalar(rawFileBytes)
	if err != nil {
		return "", err
	}
	priv, err := ecdh.P256().NewPrivateKey(b)
	if err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(priv.PublicKey().Bytes()), nil
}

// WebPushPublicKey returns the deterministic VAPID P-256 uncompressed public key
// (base64url without padding), matching app/webpush.py:public_key().
func (ks *KeyStore) WebPushPublicKey() (string, error) {
	if _, _, _, err := ks.loadKeys(); err != nil {
		return "", err
	}
	ks.mu.RLock()
	pub := ks.webPushPubKey
	ks.mu.RUnlock()
	return pub, nil
}

// EncryptPrivateRecord encrypts plaintext into an AES-256-GCM record-bound envelope
// matching app/security.py:private_record_encrypt.
func (ks *KeyStore) EncryptPrivateRecord(recordID, kind string, plaintext []byte) (PrivateRecordEnvelope, error) {
	_, privKey, _, err := ks.loadKeys()
	if err != nil {
		return PrivateRecordEnvelope{}, err
	}
	block, err := aes.NewCipher(privKey)
	if err != nil {
		return PrivateRecordEnvelope{}, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return PrivateRecordEnvelope{}, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return PrivateRecordEnvelope{}, err
	}
	aad := []byte(fmt.Sprintf("%s:%s:%s", purposePrivateRecord, kind, recordID))
	ct := gcm.Seal(nil, nonce, plaintext, aad)
	return PrivateRecordEnvelope{
		Version:    1,
		Nonce:      base64.URLEncoding.EncodeToString(nonce),
		Ciphertext: base64.URLEncoding.EncodeToString(ct),
	}, nil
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
