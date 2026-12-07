package cn.iepose.lovespace.love_space

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 视频首帧抽取通道（MethodChannel `love_space/video_poster`）：
 * · 本地与远端线程池严格隔离：远端慢请求绝不饿死本地上传首帧抽取；
 * · API 27+ 使用 `getScaledFrameAtTime` 直接按目标尺寸解码，避免 4K 全尺寸 33MB OOM；
 * · 优先取 0.5s 处关键帧避开片头黑帧，短片自动回退 0s / 默认帧；
 * · Bitmap 在 `finally` 中回收，远端请求受 12s 超时保护。
 */
object VideoPosterChannel {
    private const val CHANNEL = "love_space/video_poster"
    private val localExecutor = Executors.newSingleThreadExecutor()
    private val remoteDispatchExecutor = Executors.newFixedThreadPool(2)
    private val remoteWorkerExecutor = Executors.newCachedThreadPool()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "extractFirstFrame" -> {
                    val path = call.argument<String>("path")?.trim().orEmpty()
                    val maxSize = (call.argument<Int>("maxSize") ?: 640).coerceIn(120, 1280)
                    if (path.isEmpty()) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    localExecutor.execute {
                        val bytes = extractLocalJpeg(path, maxSize)
                        mainHandler.post { result.success(bytes) }
                    }
                }
                "extractRemoteFirstFrame" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    val maxSize = (call.argument<Int>("maxSize") ?: 640).coerceIn(120, 1280)
                    val rawHeaders = call.argument<Map<*, *>>("headers")
                    val headers = HashMap<String, String>()
                    rawHeaders?.forEach { (k, v) ->
                        if (k is String && v is String && k.isNotEmpty()) {
                            headers[k] = v
                        }
                    }
                    if (!url.startsWith("http://") && !url.startsWith("https://")) {
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    remoteDispatchExecutor.execute {
                        val future = remoteWorkerExecutor.submit<ByteArray?> {
                            extractRemoteJpeg(url, headers, maxSize)
                        }
                        val bytes = try {
                            future.get(12, TimeUnit.SECONDS)
                        } catch (_: Throwable) {
                            future.cancel(true)
                            null
                        }
                        mainHandler.post { result.success(bytes) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun extractLocalJpeg(path: String, maxSize: Int): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            encodeFirstFrame(retriever, maxSize)
        } catch (_: Throwable) {
            null
        } finally {
            safeRelease(retriever)
        }
    }

    private fun extractRemoteJpeg(
        url: String,
        headers: Map<String, String>,
        maxSize: Int,
    ): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(url, headers)
            encodeFirstFrame(retriever, maxSize)
        } catch (_: Throwable) {
            null
        } finally {
            safeRelease(retriever)
        }
    }

    private fun encodeFirstFrame(retriever: MediaMetadataRetriever, maxSize: Int): ByteArray? {
        var frame: Bitmap? = null
        var scaled: Bitmap? = null
        return try {
            frame = extractScaledBitmap(retriever, 500_000L, maxSize)
                ?: extractScaledBitmap(retriever, 0L, maxSize)
                ?: retriever.frameAtTime
                ?: return null
            scaled = scaleDown(frame, maxSize)
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 82, out)
            out.toByteArray()
        } catch (_: Throwable) {
            null
        } finally {
            if (scaled != null && scaled !== frame && !scaled.isRecycled) {
                scaled.recycle()
            }
            if (frame != null && !frame.isRecycled) {
                frame.recycle()
            }
        }
    }

    private fun extractScaledBitmap(
        retriever: MediaMetadataRetriever,
        timeUs: Long,
        maxSize: Int,
    ): Bitmap? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                retriever.getScaledFrameAtTime(
                    timeUs,
                    MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    maxSize,
                    maxSize,
                )
            } else {
                retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun safeRelease(retriever: MediaMetadataRetriever) {
        try {
            retriever.release()
        } catch (_: Throwable) {
        }
    }

    private fun scaleDown(src: Bitmap, maxSize: Int): Bitmap {
        val w = src.width
        val h = src.height
        val longest = max(w, h)
        if (longest <= maxSize || w <= 0 || h <= 0) return src
        val ratio = maxSize.toFloat() / longest.toFloat()
        val nw = max(1, (w * ratio).roundToInt())
        val nh = max(1, (h * ratio).roundToInt())
        return Bitmap.createScaledBitmap(src, nw, nh, true)
    }
}
