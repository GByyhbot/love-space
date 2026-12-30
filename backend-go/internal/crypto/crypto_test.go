package crypto

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"
)

func encryptPrivateRecordForTest(t *testing.T, rawKey []byte, recordID, kind string, plaintext []byte) PrivateRecordEnvelope {
	t.Helper()
	key, err := hkdf.Key(sha256.New, rawKey, nil, purposePrivateRecord, 32)
	if err != nil {
		t.Fatal(err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	nonce := bytes.Repeat([]byte{0x42}, gcm.NonceSize())
	aad := []byte(purposePrivateRecord + ":" + kind + ":" + recordID)
	ct := gcm.Seal(nil, nonce, plaintext, aad)
	return PrivateRecordEnvelope{
		Version:    1,
		Nonce:      base64.URLEncoding.EncodeToString(nonce),
		Ciphertext: base64.URLEncoding.EncodeToString(ct),
	}
}

func encryptFernetForTest(t *testing.T, key32 []byte, plaintext []byte) string {
	t.Helper()
	padLen := aes.BlockSize - (len(plaintext) % aes.BlockSize)
	padded := append(append([]byte{}, plaintext...), bytes.Repeat([]byte{byte(padLen)}, padLen)...)

	block, err := aes.NewCipher(key32[16:32])
	if err != nil {
		t.Fatal(err)
	}
	iv := bytes.Repeat([]byte{0x11}, aes.BlockSize)
	ct := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(ct, padded)

	var buf bytes.Buffer
	buf.WriteByte(fernetVersion)
	var ts [8]byte
	binary.BigEndian.PutUint64(ts[:], 1700000000)
	buf.Write(ts[:])
	buf.Write(iv)
	buf.Write(ct)

	h := hmac.New(sha256.New, key32[:16])
	h.Write(buf.Bytes())
	buf.Write(h.Sum(nil))
	return base64.URLEncoding.EncodeToString(buf.Bytes())
}

func TestDigestToken(t *testing.T) {
	got := DigestToken("hello")
	want := "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
	if got != want {
		t.Fatalf("DigestToken(hello) = %q, want %q", got, want)
	}
}

func TestKeyStoreNeverCreatesSecretKey(t *testing.T) {
	dir := t.TempDir()
	ks := NewKeyStore(dir)
	_, err := ks.DecryptPrivateRecord("r1", "diary", PrivateRecordEnvelope{
		Version:    1,
		Nonce:      base64.URLEncoding.EncodeToString(bytes.Repeat([]byte{1}, 12)),
		Ciphertext: base64.URLEncoding.EncodeToString(bytes.Repeat([]byte{2}, 20)),
	})
	if err == nil {
		t.Fatal("expected error when secret.key is missing")
	}
	if _, statErr := os.Stat(filepath.Join(dir, "secret.key")); !os.IsNotExist(statErr) {
		t.Fatalf("secret.key should not be created, statErr=%v", statErr)
	}
}

func TestDecryptPrivateRecord(t *testing.T) {
	dir := t.TempDir()
	rawKey := bytes.Repeat([]byte{0xAB}, 32)
	if err := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(rawKey)), 0o600); err != nil {
		t.Fatal(err)
	}

	ks := NewKeyStore(dir)
	plain := []byte(`{"content":"secret diary","date":"2026-12-27"}`)
	env := encryptPrivateRecordForTest(t, rawKey, "rec-1", "diary", plain)

	got, err := ks.DecryptPrivateRecord("rec-1", "diary", env)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !bytes.Equal(got, plain) {
		t.Fatalf("plaintext mismatch: got %s, want %s", got, plain)
	}

	if _, err := ks.DecryptPrivateRecord("rec-2", "diary", env); err == nil {
		t.Fatal("expected error with wrong recordID AAD")
	}
	if _, err := ks.DecryptPrivateRecord("rec-1", "draft", env); err == nil {
		t.Fatal("expected error with wrong kind AAD")
	}

	tampered := env
	rawCT, _ := base64.URLEncoding.DecodeString(env.Ciphertext)
	rawCT[0] ^= 0xFF
	tampered.Ciphertext = base64.URLEncoding.EncodeToString(rawCT)
	if _, err := ks.DecryptPrivateRecord("rec-1", "diary", tampered); err == nil {
		t.Fatal("expected error on tampered ciphertext")
	}
}

func TestOpenOwnerSealedWithDerivedAndFallback(t *testing.T) {
	dir := t.TempDir()
	rawKey := bytes.Repeat([]byte{0x5A}, 32)
	if err := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(rawKey)), 0o600); err != nil {
		t.Fatal(err)
	}
	ownerKey, err := hkdf.Key(sha256.New, rawKey, nil, purposeOwnerSealed, 32)
	if err != nil {
		t.Fatal(err)
	}

	ks := NewKeyStore(dir)

	derivedTok := encryptFernetForTest(t, ownerKey, []byte("derived-wish"))
	got, err := ks.OpenOwnerSealed(derivedTok)
	if err != nil || got != "derived-wish" {
		t.Fatalf("derived decrypt failed: got=%q err=%v", got, err)
	}

	legacyTok := encryptFernetForTest(t, rawKey, []byte("legacy-wish"))
	got, err = ks.OpenOwnerSealed(legacyTok)
	if err != nil || got != "legacy-wish" {
		t.Fatalf("legacy fallback decrypt failed: got=%q err=%v", got, err)
	}

	badHMAC, _ := base64.URLEncoding.DecodeString(derivedTok)
	badHMAC[len(badHMAC)-1] ^= 0x01
	if _, err := ks.OpenOwnerSealed(base64.URLEncoding.EncodeToString(badHMAC)); err == nil {
		t.Fatal("expected error on invalid HMAC")
	}

	badPadKey := ownerKey
	// Encrypt invalid padding manually
	block, _ := aes.NewCipher(badPadKey[16:32])
	iv := bytes.Repeat([]byte{0x22}, aes.BlockSize)
	badPlain := bytes.Repeat([]byte{0x00}, aes.BlockSize) // 0x00 is invalid PKCS7 padding
	ct := make([]byte, aes.BlockSize)
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(ct, badPlain)
	var buf bytes.Buffer
	buf.WriteByte(fernetVersion)
	buf.Write(make([]byte, 8))
	buf.Write(iv)
	buf.Write(ct)
	h := hmac.New(sha256.New, badPadKey[:16])
	h.Write(buf.Bytes())
	buf.Write(h.Sum(nil))
	if _, err := ks.OpenOwnerSealed(base64.URLEncoding.EncodeToString(buf.Bytes())); err == nil {
		t.Fatal("expected error on invalid PKCS7 padding")
	}
}

func TestWebPushPublicKey(t *testing.T) {
	dir := t.TempDir()
	rawKey := bytes.Repeat([]byte{0x42}, 32)
	fileBytes := []byte(base64.URLEncoding.EncodeToString(rawKey))
	if err := os.WriteFile(filepath.Join(dir, "secret.key"), fileBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	ks := NewKeyStore(dir)
	got, err := ks.WebPushPublicKey()
	if err != nil {
		t.Fatalf("WebPushPublicKey failed: %v", err)
	}
	decoded, err := base64.RawURLEncoding.DecodeString(got)
	if err != nil {
		t.Fatalf("invalid base64url: %v", err)
	}
	if len(decoded) != 65 || decoded[0] != 0x04 {
		t.Fatalf("expected 65-byte uncompressed P-256 point, got len=%d prefix=%x", len(decoded), decoded[:1])
	}
	// Cached call should return identical key.
	got2, err := ks.WebPushPublicKey()
	if err != nil || got2 != got {
		t.Fatalf("cached WebPushPublicKey mismatch: got2=%q want=%q err=%v", got2, got, err)
	}
}

func TestOpenPoseAI(t *testing.T) {
	dir := t.TempDir()
	rawKey := bytes.Repeat([]byte{0x7C}, 32)
	if err := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(rawKey)), 0o600); err != nil {
		t.Fatal(err)
	}
	poseKey, err := hkdf.Key(sha256.New, rawKey, nil, purposePoseAI, 32)
	if err != nil {
		t.Fatal(err)
	}
	ks := NewKeyStore(dir)
	tok := encryptFernetForTest(t, poseKey, []byte(`{"config":{"k":"v"},"saved":123}`))
	pt, err := ks.OpenPoseAI(tok)
	if err != nil || string(pt) != `{"config":{"k":"v"},"saved":123}` {
		t.Fatalf("OpenPoseAI failed: pt=%q err=%v", string(pt), err)
	}
	// Must NOT fall back to raw master key.
	legacyTok := encryptFernetForTest(t, rawKey, []byte(`{"config":{},"saved":1}`))
	if _, err := ks.OpenPoseAI(legacyTok); err == nil {
		t.Fatal("OpenPoseAI should reject master-key token")
	}

	// SealPoseAI and SealWebPushSub round-trips.
	sealedPose, err := ks.SealPoseAI([]byte(`{"config":{"a":1},"saved":99}`))
	if err != nil {
		t.Fatalf("SealPoseAI failed: %v", err)
	}
	openedPose, err := ks.OpenPoseAI(sealedPose)
	if err != nil || string(openedPose) != `{"config":{"a":1},"saved":99}` {
		t.Fatalf("SealPoseAI round-trip mismatch: %q %v", string(openedPose), err)
	}

	sealedSub, err := ks.SealWebPushSub([]byte(`{"endpoint":"https://fcm.googleapis.com/x"}`))
	if err != nil {
		t.Fatalf("SealWebPushSub failed: %v", err)
	}
	openedSub, err := ks.OpenWebPushSub(sealedSub)
	if err != nil || string(openedSub) != `{"endpoint":"https://fcm.googleapis.com/x"}` {
		t.Fatalf("SealWebPushSub round-trip mismatch: %q %v", string(openedSub), err)
	}
}
