package cn.iepose.lovespace.love_space

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONArray
import java.net.URL
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Each native namespace owns its encrypted snapshot. Session cookies stay in memory. */
internal class HppCookieJar(private val namespace: String, private val prefs: SharedPreferences) {
    private val entries = linkedMapOf<Triple<String, String, String>, HppCookie>()
    private val slot = "cookies:" + Base64.encodeToString(
        MessageDigest.getInstance("SHA-256").digest(namespace.toByteArray()), Base64.NO_WRAP
    )

    init {
        val saved = prefs.getString(slot, null)
        if (saved != null) {
            runCatching {
                val bytes = Base64.decode(saved, Base64.NO_WRAP)
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
                cipher.updateAAD(namespace.toByteArray())
                val rows = JSONArray(String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8))
                for (i in 0 until rows.length()) {
                    val row = rows.getJSONArray(i)
                    val cookie = HppCookie(row.getString(0), row.getString(1), row.getString(2),
                        row.getString(3), row.getBoolean(4), row.getLong(5))
                    if (cookie.expires > System.currentTimeMillis()) entries[cookie.id] = cookie
                }
            }.onFailure { entries.clear() }
        }
    }

    @Synchronized
    fun clear() {
        entries.clear()
        prefs.edit().remove(slot).apply()
    }

    @Synchronized
    fun header(url: URL): String {
        val now = System.currentTimeMillis()
        entries.values.removeAll { it.expires in 0..now }
        return entries.values.filter { it.matches(url) }.sortedByDescending { it.path.length }
            .joinToString("; ") { "${it.name}=${it.value}" }
    }

    @Synchronized
    fun store(url: URL, lines: List<String>) {
        val now = System.currentTimeMillis()
        for (line in lines) {
            val cookie = HppCookie.parse(url, line, now) ?: continue
            if (entries[cookie.id]?.secure == true && url.protocol != "https") continue
            entries.remove(cookie.id)
            if (cookie.expires !in 0..now) entries[cookie.id] = cookie
        }
        while (entries.size > 100) entries.remove(entries.keys.first())
        val rows = JSONArray()
        for (c in entries.values) {
            if (c.expires > now) {
                rows.put(JSONArray().put(c.host).put(c.path).put(c.name).put(c.value).put(c.secure).put(c.expires))
            }
        }
        if (rows.length() == 0) {
            prefs.edit().remove(slot).apply()
            return
        }
        runCatching {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key())
            cipher.updateAAD(namespace.toByteArray())
            val data = cipher.iv + cipher.doFinal(rows.toString().toByteArray())
            prefs.edit().putString(slot, Base64.encodeToString(data, Base64.NO_WRAP)).apply()
        }.onFailure { prefs.edit().remove(slot).apply() }
    }

    companion object {
        private const val ALIAS = "love_space_hpp_cookies_v1"

        @Synchronized
        private fun key(): SecretKey {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
            val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            generator.init(KeyGenParameterSpec.Builder(ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
            return generator.generateKey()
        }
    }
}
