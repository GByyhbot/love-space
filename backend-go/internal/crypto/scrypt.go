package crypto

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math/bits"
	"strconv"
	"strings"
)

const (
	scryptN          = 16384
	scryptR          = 8
	scryptP          = 1
	scryptKeyLen     = 64
	albumLockIters   = 200000
	personalWishIter = 600000
	personalWishAAD  = "love-space:personal-wish:v1"
)

func salsaXOR(tmp, in, out []uint32) {
	w := make([]uint32, 16)
	for i := 0; i < 16; i++ {
		w[i] = tmp[i] ^ in[i]
	}
	x0, x1, x2, x3 := w[0], w[1], w[2], w[3]
	x4, x5, x6, x7 := w[4], w[5], w[6], w[7]
	x8, x9, x10, x11 := w[8], w[9], w[10], w[11]
	x12, x13, x14, x15 := w[12], w[13], w[14], w[15]

	for i := 0; i < 8; i += 2 {
		// Column round
		x4 ^= bits.RotateLeft32(x0+x12, 7)
		x8 ^= bits.RotateLeft32(x4+x0, 9)
		x12 ^= bits.RotateLeft32(x8+x4, 13)
		x0 ^= bits.RotateLeft32(x12+x8, 18)

		x9 ^= bits.RotateLeft32(x5+x1, 7)
		x13 ^= bits.RotateLeft32(x9+x5, 9)
		x1 ^= bits.RotateLeft32(x13+x9, 13)
		x5 ^= bits.RotateLeft32(x1+x13, 18)

		x14 ^= bits.RotateLeft32(x10+x6, 7)
		x2 ^= bits.RotateLeft32(x14+x10, 9)
		x6 ^= bits.RotateLeft32(x2+x14, 13)
		x10 ^= bits.RotateLeft32(x6+x2, 18)

		x3 ^= bits.RotateLeft32(x15+x11, 7)
		x7 ^= bits.RotateLeft32(x3+x15, 9)
		x11 ^= bits.RotateLeft32(x7+x3, 13)
		x15 ^= bits.RotateLeft32(x11+x7, 18)

		// Row round
		x1 ^= bits.RotateLeft32(x0+x3, 7)
		x2 ^= bits.RotateLeft32(x1+x0, 9)
		x3 ^= bits.RotateLeft32(x2+x1, 13)
		x0 ^= bits.RotateLeft32(x3+x2, 18)

		x6 ^= bits.RotateLeft32(x5+x4, 7)
		x7 ^= bits.RotateLeft32(x6+x5, 9)
		x4 ^= bits.RotateLeft32(x7+x6, 13)
		x5 ^= bits.RotateLeft32(x4+x7, 18)

		x11 ^= bits.RotateLeft32(x10+x9, 7)
		x8 ^= bits.RotateLeft32(x11+x10, 9)
		x9 ^= bits.RotateLeft32(x8+x11, 13)
		x10 ^= bits.RotateLeft32(x9+x8, 18)

		x12 ^= bits.RotateLeft32(x15+x14, 7)
		x13 ^= bits.RotateLeft32(x12+x15, 9)
		x14 ^= bits.RotateLeft32(x13+x12, 13)
		x15 ^= bits.RotateLeft32(x14+x13, 18)
	}

	out[0] = w[0] + x0
	out[1] = w[1] + x1
	out[2] = w[2] + x2
	out[3] = w[3] + x3
	out[4] = w[4] + x4
	out[5] = w[5] + x5
	out[6] = w[6] + x6
	out[7] = w[7] + x7
	out[8] = w[8] + x8
	out[9] = w[9] + x9
	out[10] = w[10] + x10
	out[11] = w[11] + x11
	out[12] = w[12] + x12
	out[13] = w[13] + x13
	out[14] = w[14] + x14
	out[15] = w[15] + x15
}

func blockMix(in, out []uint32, r int) {
	tmp := make([]uint32, 16)
	copy(tmp, in[(2*r-1)*16:])
	for i := 0; i < 2*r; i += 2 {
		salsaXOR(tmp, in[i*16:(i+1)*16], out[(i/2)*16:(i/2+1)*16])
		copy(tmp, out[(i/2)*16:(i/2+1)*16])
		salsaXOR(tmp, in[(i+1)*16:(i+2)*16], out[(r+i/2)*16:(r+i/2+1)*16])
		copy(tmp, out[(r+i/2)*16:(r+i/2+1)*16])
	}
}

func smix(b []byte, r, N int, v, xy []uint32) {
	words := 32 * r
	x := xy[:words]
	y := xy[words:]
	for i := 0; i < words; i++ {
		x[i] = binary.LittleEndian.Uint32(b[i*4:])
	}
	for i := 0; i < N; i += 2 {
		copy(v[i*words:(i+1)*words], x)
		blockMix(x, y, r)
		copy(v[(i+1)*words:(i+2)*words], y)
		blockMix(y, x, r)
	}
	mask := uint32(N - 1)
	for i := 0; i < N; i += 2 {
		j := int(x[(2*r-1)*16] & mask)
		vj := v[j*words : (j+1)*words]
		for k := 0; k < words; k++ {
			x[k] ^= vj[k]
		}
		blockMix(x, y, r)

		j = int(y[(2*r-1)*16] & mask)
		vj = v[j*words : (j+1)*words]
		for k := 0; k < words; k++ {
			y[k] ^= vj[k]
		}
		blockMix(y, x, r)
	}
	for i := 0; i < words; i++ {
		binary.LittleEndian.PutUint32(b[i*4:], x[i])
	}
}

// scryptKey implements RFC 7914 scrypt using stdlib crypto/pbkdf2.
func scryptKey(password, salt []byte, N, r, p, keyLen int) ([]byte, error) {
	if N <= 1 || N&(N-1) != 0 {
		return nil, errors.New("scrypt: N must be a power of 2 greater than 1")
	}
	if r <= 0 || p <= 0 || keyLen <= 0 {
		return nil, errors.New("scrypt: invalid parameters")
	}
	blockSize := 128 * r
	b, err := pbkdf2.Key(sha256.New, string(password), salt, 1, p*blockSize)
	if err != nil {
		return nil, err
	}
	words := 32 * r
	v := make([]uint32, N*words)
	xy := make([]uint32, 2*words)
	for i := 0; i < p; i++ {
		smix(b[i*blockSize:(i+1)*blockSize], r, N, v, xy)
	}
	return pbkdf2.Key(sha256.New, string(password), b, 1, keyLen)
}

// PasswordHash matches app/security.py:password_hash (scrypt n=16384, r=8, p=1, dkLen=64).
func PasswordHash(password string, minLen int) (string, error) {
	n := len([]rune(password))
	if n < minLen || n > 128 {
		return "", fmt.Errorf("密码需要 %d–128 个字符", minLen)
	}
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	dk, err := scryptKey([]byte(password), salt, scryptN, scryptR, scryptP, scryptKeyLen)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(salt) + ":" + hex.EncodeToString(dk), nil
}

// PasswordOK matches app/security.py:password_ok.
func PasswordOK(password, encoded string) bool {
	if len([]rune(password)) > 128 {
		return false
	}
	saltHex, digestHex, ok := strings.Cut(encoded, ":")
	if !ok || saltHex == "" || digestHex == "" {
		return false
	}
	salt, err := hex.DecodeString(saltHex)
	if err != nil {
		return false
	}
	want, err := hex.DecodeString(digestHex)
	if err != nil || len(want) == 0 {
		return false
	}
	got, err := scryptKey([]byte(password), salt, scryptN, scryptR, scryptP, len(want))
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare(got, want) == 1
}

// AlbumLockHash matches app/album_routes.py:_album_lock_hash.
func AlbumLockHash(password string) (string, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	dk, err := pbkdf2.Key(sha256.New, password, salt, albumLockIters, 32)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("pbkdf2_sha256$%d$%s$%s", albumLockIters, hex.EncodeToString(salt), hex.EncodeToString(dk)), nil
}

// AlbumLockVerify matches app/album_routes.py:_album_lock_verify_hash.
func AlbumLockVerify(password, stored string) bool {
	parts := strings.SplitN(stored, "$", 4)
	if len(parts) != 4 || parts[0] != "pbkdf2_sha256" {
		return false
	}
	iters, err := strconv.Atoi(parts[1])
	if err != nil || iters <= 0 {
		return false
	}
	salt, err := hex.DecodeString(parts[2])
	if err != nil {
		return false
	}
	want, err := hex.DecodeString(parts[3])
	if err != nil || len(want) == 0 {
		return false
	}
	got, err := pbkdf2.Key(sha256.New, password, salt, iters, len(want))
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare(got, want) == 1
}

// PersonalWishEncrypt matches app/security.py:personal_wish_encrypt.
func PersonalWishEncrypt(password, content string) (map[string]string, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	nonce := make([]byte, 12)
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	key, err := pbkdf2.Key(sha256.New, password, salt, personalWishIter, 32)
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
	ct := gcm.Seal(nil, nonce, []byte(content), []byte(personalWishAAD))
	return map[string]string{
		"salt":       base64.URLEncoding.EncodeToString(salt),
		"nonce":      base64.URLEncoding.EncodeToString(nonce),
		"ciphertext": base64.URLEncoding.EncodeToString(ct),
	}, nil
}

// PersonalWishDecrypt matches app/security.py:personal_wish_decrypt.
func PersonalWishDecrypt(password string, sealed map[string]any) (string, error) {
	saltStr, ok1 := sealed["salt"].(string)
	nonceStr, ok2 := sealed["nonce"].(string)
	ctStr, ok3 := sealed["ciphertext"].(string)
	if !ok1 || !ok2 || !ok3 {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	salt, err := decodeBase64URL(saltStr)
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	nonce, err := decodeBase64URL(nonceStr)
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	ct, err := decodeBase64URL(ctStr)
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	key, err := pbkdf2.Key(sha256.New, password, salt, personalWishIter, 32)
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(nonce))
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	pt, err := gcm.Open(nil, nonce, ct, []byte(personalWishAAD))
	if err != nil {
		return "", errors.New("密码不正确，请向心愿本人确认")
	}
	return string(pt), nil
}
