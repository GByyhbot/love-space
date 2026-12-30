package crypto

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"os"
	"path/filepath"
	"testing"
)

func TestScryptRFC7914Vector(t *testing.T) {
	// RFC 7914 Section 12 test vector: scrypt("password", "NaCl", 1024, 8, 1, 64)
	dk, err := scryptKey([]byte("password"), []byte("NaCl"), 1024, 8, 1, 64)
	if err != nil {
		t.Fatal(err)
	}
	// RFC 7914 / OpenSSL / Python hashlib.scrypt("password", "NaCl", 1024, 8, 1, 64)
	wantHex := "27b418c674c769d12501fbb1f53bac32df6514c0f28d043872b148b348961a79" +
		"057a6861cc3553246aa0ddb63bc074450b924022547a799538d603396835dd62"
	if got := hex.EncodeToString(dk); got != wantHex {
		t.Fatalf("scrypt vector mismatch:\ngot:  %s\nwant: %s", got, wantHex)
	}
}

func TestPasswordAlbumWishAndSeals(t *testing.T) {
	if _, err := PasswordHash("short", 10); err == nil {
		t.Fatalf("expected short password error")
	}
	h, err := PasswordHash("strongpassword123", 10)
	if err != nil {
		t.Fatal(err)
	}
	if !PasswordOK("strongpassword123", h) {
		t.Fatalf("PasswordOK failed on valid password")
	}
	if PasswordOK("wrongpassword123", h) {
		t.Fatalf("PasswordOK succeeded on wrong password")
	}
	if PasswordOK("x", "malformed") {
		t.Fatalf("PasswordOK succeeded on malformed hash")
	}

	ah, err := AlbumLockHash("2468")
	if err != nil {
		t.Fatal(err)
	}
	if !AlbumLockVerify("2468", ah) || AlbumLockVerify("9999", ah) {
		t.Fatalf("AlbumLockVerify mismatch")
	}

	enc, err := PersonalWishEncrypt("123456", "秘密心愿内容")
	if err != nil {
		t.Fatal(err)
	}
	sealedAny := map[string]any{
		"salt":       enc["salt"],
		"nonce":      enc["nonce"],
		"ciphertext": enc["ciphertext"],
	}
	dec, err := PersonalWishDecrypt("123456", sealedAny)
	if err != nil || dec != "秘密心愿内容" {
		t.Fatalf("PersonalWishDecrypt mismatch: %q err=%v", dec, err)
	}
	if _, err := PersonalWishDecrypt("654321", sealedAny); err == nil {
		t.Fatalf("expected wrong password error")
	}

	dir := t.TempDir()
	raw := bytes.Repeat([]byte{0x22}, 32)
	if err := os.WriteFile(filepath.Join(dir, "secret.key"), []byte(base64.URLEncoding.EncodeToString(raw)), 0o600); err != nil {
		t.Fatal(err)
	}
	ks := NewKeyStore(dir)
	ownerTok, err := ks.SealOwner("hello owner")
	if err != nil {
		t.Fatal(err)
	}
	if got, err := ks.OpenOwnerSealed(ownerTok); err != nil || got != "hello owner" {
		t.Fatalf("OpenOwnerSealed mismatch: %q err=%v", got, err)
	}
	chTok, err := ks.SealChannelConfig([]byte(`{"url":"https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=k"}`))
	if err != nil {
		t.Fatal(err)
	}
	if chTok == "" {
		t.Fatalf("empty channel config token")
	}

	env, err := ks.EncryptPrivateRecord("rec123", "diary", []byte(`{"content":"secret diary"}`))
	if err != nil {
		t.Fatal(err)
	}
	pt, err := ks.DecryptPrivateRecord("rec123", "diary", env)
	if err != nil || string(pt) != `{"content":"secret diary"}` {
		t.Fatalf("private record round-trip mismatch: %q err=%v", pt, err)
	}
	if _, err := ks.DecryptPrivateRecord("other", "diary", env); err == nil {
		t.Fatalf("expected AAD mismatch error")
	}
}
