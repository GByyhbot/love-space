package cn.iepose.lovespace.love_space

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 本地视频首帧抽取通道（MethodChannel `love_space/video_poster`）：
 * 新发布视频在服务端异步转码完成前，先从本地视频文件抽一帧 JPEG 作为临时封面，
 * 做到发完秒见画面，不依赖额外原生三方库。
 */
object VideoPosterChannel {
    private const val CHANNEL = "love_space/video_poster"
    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method != "extractFirstFrame") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val path = call.argument<String>("path")?.trim().orEmpty()
            val maxSize = (call.argument<Int>("maxSize") ?: 640).coerceIn(120, 1280)
            if (path.isEmpty()) {
                result.success(null)
                return@setMethodCallHandler
            }
            executor.execute {
                val bytes = extractJpegBytes(path, maxSize)
                mainHandler.post { result.success(bytes) }
            }
        }
    }

    private fun extractJpegBytes(path: String, maxSize: Int): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            val frame = retriever.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: retriever.frameAtTime
                ?: return null
            val scaled = scaleDown(frame, maxSize)
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 82, out)
            if (scaled !== frame) scaled.recycle()
            frame.recycle()
            out.toByteArray()
        } catch (_: Throwable) {
            null
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {
            }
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
