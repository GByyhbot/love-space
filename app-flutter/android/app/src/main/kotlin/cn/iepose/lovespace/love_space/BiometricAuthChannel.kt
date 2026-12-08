package cn.iepose.lovespace.love_space

import android.app.Activity
import android.content.pm.PackageManager
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 加密相册系统生物识别通道（MethodChannel: album_lock/biometric）。
 *
 * 直接调用 Android 框架自带的 BiometricPrompt（API 28+，API 30+ 启用
 * BIOMETRIC_STRONG | BIOMETRIC_WEAK 同时兼容指纹与人脸识别），
 * 不依赖 FragmentActivity，与 MainActivity : AudioServiceActivity 零冲突。
 */
class BiometricAuthChannel(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "album_lock/biometric"

        fun register(messenger: BinaryMessenger, activity: Activity) {
            MethodChannel(messenger, CHANNEL).setMethodCallHandler(BiometricAuthChannel(activity))
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "checkAvailability" -> result.success(checkAvailability())
            "authenticate" -> {
                val title = (call.argument<String>("title") ?: "验证身份").ifBlank { "验证身份" }
                val subtitle = call.argument<String>("subtitle") ?: ""
                val negative = (call.argument<String>("negativeButtonText") ?: "使用相册密码")
                    .ifBlank { "使用相册密码" }
                authenticate(title, subtitle, negative, result)
            }
            else -> result.notImplemented()
        }
    }

    private fun checkAvailability(): Map<String, Any> {
        val pm = activity.packageManager
        val hasFingerprint = pm.hasSystemFeature(PackageManager.FEATURE_FINGERPRINT)
        val hasFace = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            pm.hasSystemFeature(PackageManager.FEATURE_FACE)
        val label = when {
            hasFingerprint && hasFace -> "指纹或人脸"
            hasFace -> "人脸识别"
            hasFingerprint -> "指纹识别"
            else -> "生物识别"
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            return mapOf(
                "available" to false,
                "hasFingerprint" to hasFingerprint,
                "hasFace" to hasFace,
                "label" to label,
                "reason" to "系统版本低于 Android 9，暂不支持系统生物识别",
            )
        }
        val available = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bm = activity.getSystemService(BiometricManager::class.java)
            val status = bm?.canAuthenticate(
                BiometricManager.Authenticators.BIOMETRIC_STRONG or
                    BiometricManager.Authenticators.BIOMETRIC_WEAK
            ) ?: BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE
            status == BiometricManager.BIOMETRIC_SUCCESS
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val bm = activity.getSystemService(BiometricManager::class.java)
            @Suppress("DEPRECATION")
            val status = bm?.canAuthenticate() ?: BiometricManager.BIOMETRIC_ERROR_NO_HARDWARE
            status == BiometricManager.BIOMETRIC_SUCCESS
        } else {
            hasFingerprint
        }
        return mapOf(
            "available" to available,
            "hasFingerprint" to hasFingerprint,
            "hasFace" to hasFace,
            "label" to label,
            "reason" to if (available) "" else "请在系统设置中录入指纹或人脸后再开启",
        )
    }

    private fun authenticate(
        title: String,
        subtitle: String,
        negativeText: String,
        result: MethodChannel.Result,
    ) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            result.success(
                mapOf(
                    "ok" to false,
                    "code" to "unsupported",
                    "message" to "当前系统暂不支持生物识别，请使用相册密码",
                )
            )
            return
        }
        val replied = AtomicBoolean(false)
        fun reply(payload: Map<String, Any>) {
            if (replied.compareAndSet(false, true)) {
                activity.runOnUiThread { result.success(payload) }
            }
        }
        activity.runOnUiThread {
            try {
                val builder = BiometricPrompt.Builder(activity)
                    .setTitle(title)
                    .setNegativeButton(negativeText, activity.mainExecutor) { _, _ ->
                        reply(mapOf("ok" to false, "code" to "negative", "message" to "改用密码"))
                    }
                if (subtitle.isNotBlank()) {
                    builder.setSubtitle(subtitle)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    builder.setAllowedAuthenticators(
                        BiometricManager.Authenticators.BIOMETRIC_STRONG or
                            BiometricManager.Authenticators.BIOMETRIC_WEAK
                    )
                }
                val prompt = builder.build()
                val cancellation = CancellationSignal()
                prompt.authenticate(
                    cancellation,
                    activity.mainExecutor,
                    object : BiometricPrompt.AuthenticationCallback() {
                        override fun onAuthenticationSucceeded(
                            authResult: BiometricPrompt.AuthenticationResult?,
                        ) {
                            reply(mapOf("ok" to true, "code" to "ok", "message" to ""))
                        }

                        override fun onAuthenticationError(
                            errorCode: Int,
                            errString: CharSequence?,
                        ) {
                            val code = when (errorCode) {
                                BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED,
                                BiometricPrompt.BIOMETRIC_ERROR_CANCELED -> "canceled"
                                BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT,
                                BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT_PERMANENT -> "lockout"
                                BiometricPrompt.BIOMETRIC_ERROR_NO_BIOMETRICS -> "not_enrolled"
                                else -> "error"
                            }
                            reply(
                                mapOf(
                                    "ok" to false,
                                    "code" to code,
                                    "message" to (errString?.toString() ?: "验证未通过"),
                                )
                            )
                        }
                    },
                )
            } catch (e: Exception) {
                reply(
                    mapOf(
                        "ok" to false,
                        "code" to "error",
                        "message" to (e.message ?: "无法调起系统生物识别"),
                    )
                )
            }
        }
    }
}
