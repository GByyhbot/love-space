package cn.iepose.lovespace.love_space

import java.net.URL
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

internal data class HppCookie(
    val host: String, val path: String, val name: String, val value: String,
    val secure: Boolean, val expires: Long,
) {
    val id get() = Triple(host, path, name)

    // Keep each cookie on the issuing host, even if a broader Domain was advertised.
    fun matches(url: URL): Boolean {
        if (!host.equals(url.host, true) || (secure && url.protocol != "https")) return false
        val target = url.path.ifEmpty { "/" }
        return target == path || target.startsWith(path.trimEnd('/') + "/")
    }

    companion object {
        fun parse(url: URL, raw: String, now: Long): HppCookie? {
            if (raw.length > 4096 || raw.any { it == '\r' || it == '\n' }) return null
            val parts = raw.split(';').map { it.trim() }
            val first = parts.first()
            if ('=' !in first) return null
            val name = first.substringBefore('=').trim()
            if (name.isEmpty() || name.any { it.isWhitespace() }) return null
            val attrs = parts.drop(1).associate { it.substringBefore('=').lowercase() to it.substringAfter('=', "").trim() }
            val host = url.host.lowercase()
            val domain = attrs["domain"]?.trimStart('.')?.lowercase()
            if (domain != null && host != domain && !host.endsWith(".$domain")) return null
            val secure = "secure" in attrs
            if (secure && url.protocol != "https") return null
            val path = attrs["path"]?.takeIf { it.startsWith("/") }
                ?: url.path.substringBeforeLast('/', "").ifEmpty { "/" }
            val age = attrs["max-age"]?.toLongOrNull()
            val expires = if (age != null) {
                now + age.coerceIn(0L, (Long.MAX_VALUE - now) / 1000) * 1000
            } else {
                attrs["expires"]?.let { stamp ->
                    runCatching {
                        SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", Locale.US).apply {
                            timeZone = TimeZone.getTimeZone("GMT")
                        }.parse(stamp)?.time?.coerceAtLeast(0)
                    }.getOrNull()
                } ?: -1L
            }
            return HppCookie(host, path, name, first.substringAfter('=').trim(), secure, expires)
        }
    }
}
