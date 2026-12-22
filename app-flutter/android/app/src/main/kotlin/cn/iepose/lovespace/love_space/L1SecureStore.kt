package cn.iepose.lovespace.love_space

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * L1 被杀自恢复 · 原生侧安全持久化（Muse 2026-12-01 二裁 · B2）。
 *
 * 只存 L1 恢复所需的三项：`expected_on` / `cookie` / `baseUrl`。
 * 密钥由 AndroidKeyStore 托管、永不出 Keystore；明文只落 AES-GCM 密文。
 *
 * 三条护栏（裁定逐条对）：
 * 1. **IV 不许复用**：每次写入生成新的随机 IV，IV 与密文一起 Base64 存普通 SharedPreferences；
 * 2. **密钥不绑用户认证**：`KeyGenParameterSpec` 不设 `userAuthenticationRequired`
 *    （默认 false），免得机主改锁屏方式把密钥作废、恢复链无声失效；
 * 3. **解不开就当没有**：解密失败/密钥失效 → 视为该项缺失，不抛异常，
 *    调用方走「不恢复 + log 一行」的失败隔离。
 *
 * Dart 侧仍是事实源；本对象是**恢复缓存**，供无 Flutter 引擎的恢复口
 * （机制 B 的 WorkManager 纯原生入口）读取。
 */
object L1SecureStore {
    private const val PREF_NAME = "l1_recovery"
    private const val KEY_ALIAS = "love_space_l1_key"
    private const val KEY_EXPECTED = "expected_on"
    private const val KEY_COOKIE = "cookie"
    private const val KEY_BASE = "base_url"

    private const val ANDROID_KEYSTORE = "AndroidKeyStore"
    private const val TRANSFORM = "AES/GCM/NoPadding"
    private const val GCM_TAG_BITS = 128

    private fun prefs(ctx: Context): SharedPreferences =
        ctx.applicationContext.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)

    private fun getOrCreateKey(): SecretKey? {
        return try {
            val ks = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            (ks.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
            gen.init(
                KeyGenParameterSpec.Builder(
                    KEY_ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    // 护栏 2：不设 userAuthenticationRequired
                    .build(),
            )
            gen.generateKey()
        } catch (_: Throwable) {
            null
        }
    }

    /** 加密，返回 "iv:ct" 的 Base64 串；失败返回 null（护栏 3）。 */
    private fun encrypt(key: SecretKey, plain: String): String? {
        return try {
            val cipher = Cipher.getInstance(TRANSFORM)
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val iv = cipher.iv
            val ct = cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
            val ivB64 = Base64.encodeToString(iv, Base64.NO_WRAP)
            val ctB64 = Base64.encodeToString(ct, Base64.NO_WRAP)
            "$ivB64:$ctB64"
        } catch (_: Throwable) {
            null
        }
    }

    private fun decrypt(key: SecretKey, stored: String): String? {
        return try {
            val parts = stored.split(":")
            if (parts.size != 2) return null
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val ct = Base64.decode(parts[1], Base64.NO_WRAP)
            val cipher = Cipher.getInstance(TRANSFORM)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
            String(cipher.doFinal(ct), Charsets.UTF_8)
        } catch (_: Throwable) {
            null
        }
    }

    // 兼容既有三个键，任一字段失败时整组失效，绝不拼接新旧会话。
    internal fun sealSession(
        cookie: String?,
        baseUrl: String?,
        seal: (String) -> String?,
    ): Map<String, String>? {
        if (cookie.isNullOrBlank() || baseUrl.isNullOrBlank()) return null
        return mapOf(
            KEY_EXPECTED to (seal("1") ?: return null),
            KEY_COOKIE to (seal(cookie) ?: return null),
            KEY_BASE to (seal(baseUrl) ?: return null),
        )
    }

    @Synchronized
    fun saveSession(ctx: Context, cookie: String?, baseUrl: String?) {
        runCatching {
            val key = getOrCreateKey()
            val values = key?.let { secret ->
                sealSession(cookie, baseUrl) { encrypt(secret, it) }
            }
            val editor = prefs(ctx).edit().clear()
            values?.forEach { (name, value) -> editor.putString(name, value) }
            editor.apply()
            if (values == null) android.util.Log.w("L1SecureStore", "recovery unavailable")
        }.onFailure { clearAll(ctx) }
    }

    fun readExpectedOn(ctx: Context): Boolean = runCatching {
        val stored = prefs(ctx).getString(KEY_EXPECTED, null) ?: return false
        val key = getOrCreateKey() ?: return false
        decrypt(key, stored) == "1"
    }.getOrDefault(false)

    // 同一份偏好快照，只打开一次 Keystore。避免 data class 自动打印凭据。
    internal class Recovery(val cookie: String?, val base: String?)

    internal fun readSession(ctx: Context): Recovery? {
        val snapshot = prefs(ctx).all
        val expected = snapshot[KEY_EXPECTED] as? String ?: return null
        val key = getOrCreateKey() ?: return null
        if (decrypt(key, expected) != "1") return null
        fun field(name: String) = (snapshot[name] as? String)?.let { decrypt(key, it) }
        return Recovery(field(KEY_COOKIE), field(KEY_BASE))
    }

    @Synchronized
    fun clearAll(ctx: Context) {
        runCatching { prefs(ctx).edit().clear().apply() }
            .onFailure { android.util.Log.w("L1SecureStore", "clearAll failed") }
    }

    /** 单测/诊断：验证 key 可用（往返）。 */
    fun selfTest(): Boolean {
        val key = getOrCreateKey() ?: return false
        val enc = encrypt(key, "probe") ?: return false
        return decrypt(key, enc) == "probe"
    }
}
