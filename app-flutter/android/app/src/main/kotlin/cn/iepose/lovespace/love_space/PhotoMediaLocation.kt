package cn.iepose.lovespace.love_space

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.MediaStore
import androidx.exifinterface.media.ExifInterface
import java.io.File
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs

/**
 * 2.9.4 原图定位（MediaStore 路线）纯逻辑：URI/文件名提取媒体 ID、WGS-84 校验、候选唯一性。
 *
 * 零 Android 依赖，可直接走 JVM 单测。
 */
object MediaIdParser {
    private val MEDIASTORE_URI_RE =
        Regex("""^content://media/[^/]+/images/media/(\d+)(?:\?.*)?$""", RegexOption.IGNORE_CASE)
    private val PICKER_URI_RE =
        Regex("""^content://media/picker(?:_get_content)?/\d+/[^/]+/media/(\d+)(?:\?.*)?$""", RegexOption.IGNORE_CASE)
    private val DOC_IMAGE_ID_RE =
        Regex("""image:(\d+)(?:[/?#].*)?$""", RegexOption.IGNORE_CASE)
    private val NUMERIC_NAME_RE =
        Regex("""^(\d{5,})\.[a-zA-Z0-9]+$""")

    /**
     * 按优先级从 URI 或纯数字文件名提取候选 MediaStore `_ID`：
     * 1) 标准 MediaStore URI；
     * 2) Photo Picker / picker_get_content URI；
     * 3) MediaDocumentsProvider (`image:<id>`)；
     * 4) 纯数字文件名（≥5 位，如 1000215561.jpg）；IMG_20261202_093025.jpg 返回 null。
     */
    fun extractCandidateId(uriString: String?, fileName: String?): Long? {
        val rawUri = uriString?.trim().orEmpty()
        if (rawUri.isNotEmpty()) {
            MEDIASTORE_URI_RE.find(rawUri)?.groupValues?.getOrNull(1)?.toLongOrNull()?.let { return it }
            PICKER_URI_RE.find(rawUri)?.groupValues?.getOrNull(1)?.toLongOrNull()?.let { return it }
            if (rawUri.contains("com.android.providers.media.documents", ignoreCase = true)) {
                val decoded = rawUri
                    .replace("%3A", ":", ignoreCase = true)
                    .replace("%2F", "/", ignoreCase = true)
                DOC_IMAGE_ID_RE.find(decoded)?.groupValues?.getOrNull(1)?.toLongOrNull()?.let { return it }
            }
        }
        val rawName = fileName?.trim().orEmpty()
        if (rawName.isNotEmpty()) {
            NUMERIC_NAME_RE.find(rawName)?.groupValues?.getOrNull(1)?.toLongOrNull()?.let { return it }
        }
        return null
    }

    /** 与服务端 `exif_meta.validate_wgs84` 同口径：有限数、纬 [-90,90]、经 [-180,180]、非 (0,0)。 */
    fun isValidWgs84(lat: Double, lng: Double): Boolean {
        if (lat.isNaN() || lng.isNaN() || lat.isInfinite() || lng.isInfinite()) return false
        if (lat !in -90.0..90.0 || lng !in -180.0..180.0) return false
        if (abs(lat) < 1e-6 && abs(lng) < 1e-6) return false
        return true
    }

    /** 指纹命中候选恰 1 个（去重后）才锁定，否则返回 null（宁缺勿错）。 */
    fun pickUniqueCandidate(ids: List<Long>): Long? {
        val uniq = ids.distinct()
        return if (uniq.size == 1) uniq[0] else null
    }

    /** 是否为纯数字媒体文件名（用于避免 Tier 3 拿匿名数字名匹配原件 `_DISPLAY_NAME`）。 */
    fun isNumericDisplayName(fileName: String?): Boolean {
        val raw = fileName?.trim().orEmpty()
        return raw.isNotEmpty() && NUMERIC_NAME_RE.matches(raw)
    }
}

/**
 * 2.9.4 原图定位：通过条目 URI / 文件指纹定位到 MediaStore 条目并读取原图 WGS-84 坐标。
 *
 * 全程静态容错：任何异常或无定位均返回 null，绝不阻断选图与上传。
 */
object PhotoMediaLocation {

    fun resolveGps(
        ctx: Context,
        uriStr: String?,
        cachedPath: String,
        fileName: String,
        fileSize: Long,
    ): Pair<Double, Double>? {
        return try {
            // 先读缓存件本地 EXIF：若已有合法 GPS 直接返回 null，让服务端走 EXIF 优先
            if (cachedPath.isNotBlank() && File(cachedPath).isFile) {
                val localExif = runCatching { ExifInterface(cachedPath) }.getOrNull()
                val localGps = localExif?.latLong
                if (localGps != null && localGps.size >= 2 &&
                    MediaIdParser.isValidWgs84(localGps[0], localGps[1])
                ) {
                    return null
                }
            }

            if (!PhotoLocPermission.isGranted(ctx)) return null

            var mediaUri: Uri? = null

            // Tier 1: SAF Document URI -> MediaStore.getMediaUri
            val parsedUri = uriStr?.trim()?.takeIf { it.isNotEmpty() }?.let {
                runCatching { Uri.parse(it) }.getOrNull()
            }
            if (parsedUri != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                if (runCatching { DocumentsContract.isDocumentUri(ctx, parsedUri) }.getOrDefault(false)) {
                    mediaUri = runCatching { MediaStore.getMediaUri(ctx, parsedUri) }.getOrNull()
                }
            }

            // Tier 2: 候选 _ID 精确查 + _SIZE 交叉核验
            if (mediaUri == null) {
                val candId = MediaIdParser.extractCandidateId(uriStr, fileName)
                if (candId != null && candId > 0L) {
                    mediaUri = verifyCandidateById(ctx, candId, fileSize)
                }
            }

            // Tier 3: 文件大小 + DateTimeOriginal(±2000ms) / 原始文件名指纹回查（仅唯一命中锁定）
            if (mediaUri == null && fileSize > 0L) {
                val takenMs = readExifTakenMs(cachedPath)
                mediaUri = findUniqueByFingerprint(ctx, fileSize, takenMs, fileName)
            }

            val lockedUri = mediaUri ?: return null
            val targetUri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                MediaStore.setRequireOriginal(lockedUri)
            } else {
                lockedUri
            }
            ctx.contentResolver.openInputStream(targetUri)?.use { stream ->
                val exif = ExifInterface(stream)
                val latLong = exif.latLong ?: return null
                if (latLong.size >= 2 && MediaIdParser.isValidWgs84(latLong[0], latLong[1])) {
                    return latLong[0] to latLong[1]
                }
            }
            null
        } catch (_: Throwable) {
            null
        }
    }

    private fun verifyCandidateById(ctx: Context, candId: Long, expectedSize: Long): Uri? {
        val uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val projection = arrayOf(MediaStore.Images.Media._ID, MediaStore.Images.Media.SIZE)
        ctx.contentResolver.query(
            uri,
            projection,
            "${MediaStore.Images.Media._ID}=?",
            arrayOf(candId.toString()),
            null,
        )?.use { c ->
            if (!c.moveToFirst()) return null
            val rowId = c.getLong(c.getColumnIndexOrThrow(MediaStore.Images.Media._ID))
            val rowSize = c.getLong(c.getColumnIndexOrThrow(MediaStore.Images.Media.SIZE))
            if (expectedSize <= 0L || rowSize == expectedSize) {
                return ContentUris.withAppendedId(uri, rowId)
            }
        }
        return null
    }

    private fun findUniqueByFingerprint(
        ctx: Context,
        fileSize: Long,
        takenMs: Long?,
        fileName: String,
    ): Uri? {
        val uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val projection = arrayOf(MediaStore.Images.Media._ID)
        val selection: String
        val args: Array<String>
        if (takenMs != null && takenMs > 0L) {
            selection = "${MediaStore.Images.Media.SIZE}=? AND ${MediaStore.Images.Media.DATE_TAKEN} BETWEEN ? AND ?"
            args = arrayOf(fileSize.toString(), (takenMs - 2000L).toString(), (takenMs + 2000L).toString())
        } else if (fileName.isNotBlank() && !MediaIdParser.isNumericDisplayName(fileName)) {
            selection = "${MediaStore.Images.Media.SIZE}=? AND ${MediaStore.Images.Media.DISPLAY_NAME}=?"
            args = arrayOf(fileSize.toString(), fileName)
        } else {
            return null
        }
        val ids = ArrayList<Long>(4)
        ctx.contentResolver.query(uri, projection, selection, args, null)?.use { c ->
            val col = c.getColumnIndexOrThrow(MediaStore.Images.Media._ID)
            while (c.moveToNext()) {
                ids.add(c.getLong(col))
            }
        }
        val uniqId = MediaIdParser.pickUniqueCandidate(ids) ?: return null
        return ContentUris.withAppendedId(uri, uniqId)
    }

    private fun readExifTakenMs(cachedPath: String): Long? {
        if (cachedPath.isBlank() || !File(cachedPath).isFile) return null
        return try {
            val exif = ExifInterface(cachedPath)
            val raw = exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL)
                ?: exif.getAttribute(ExifInterface.TAG_DATETIME_DIGITIZED)
                ?: return null
            val trimmed = raw.trim()
            if (trimmed.isEmpty() || trimmed.startsWith("0000")) return null
            val offsetRaw = exif.getAttribute(ExifInterface.TAG_OFFSET_TIME_ORIGINAL)
                ?: exif.getAttribute(ExifInterface.TAG_OFFSET_TIME)
            val fmt = SimpleDateFormat("yyyy:MM:dd HH:mm:ss", Locale.US)
            fmt.timeZone = parseOffsetTimeZone(offsetRaw) ?: TimeZone.getDefault()
            fmt.parse(trimmed)?.time
        } catch (_: Throwable) {
            null
        }
    }

    private fun parseOffsetTimeZone(raw: String?): TimeZone? {
        val s = raw?.trim().orEmpty()
        if (s.isEmpty()) return null
        val norm = if (s.startsWith("+") || s.startsWith("-")) "GMT$s" else "GMT+$s"
        return TimeZone.getTimeZone(norm)
    }
}
