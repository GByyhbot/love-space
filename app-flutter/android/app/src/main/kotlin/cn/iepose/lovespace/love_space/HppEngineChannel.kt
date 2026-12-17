package cn.iepose.lovespace.love_space

import android.annotation.SuppressLint
import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.Charset
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.GZIPInputStream
import java.util.zip.InflaterInputStream
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * 原生 HGhub HPP 1.0 运行时（MethodChannel `watch_hpp/native`）：
 * · JS 沙箱托管于无界面 WebView（Chromium 原生 DOMParser + CSS 选择器 + ES 模块隔离），
 *   经 `JsBridge` 将 hg.http.fetch / hg.crypto / hg.storage 桥接到 Kotlin；
 * · 所有网络请求走 Android 系统 `HttpURLConnection`，天然自动走手机当前 VPN 或系统 HTTP 代理，
 *   无需单独配置代理地址。
 */
object HppEngineChannel {
    private const val CHANNEL = "watch_hpp/native"
    private const val PREF_NAME = "watch_hpp_kv"
    private const val DEFAULT_UA =
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36"
    private const val MAX_BYTES_CAP = 8 * 1024 * 1024

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newFixedThreadPool(8)

    @Volatile
    private var appContext: Context? = null

    // All WebView ownership and completion transitions run on the main looper.
    private const val MAX_ACTIVE_CALLS = 5
    private val waiting = java.util.ArrayDeque<Invocation>()
    private val running = mutableSetOf<Invocation>()
    private val cookieJars = ConcurrentHashMap<String, HppCookieJar>()
    private val hostHtml by lazy {
        requireNotNull(appContext).assets.open("hpp_host.html").bufferedReader().use { it.readText() }
    }

    fun register(messenger: BinaryMessenger, context: Context) {
        appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            handleCall(call, result)
        }
    }

    private fun handleCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "clearCookies" -> {
                val subscription = call.argument<String>("subscriptionId").orEmpty()
                val pluginId = call.argument<String>("pluginId").orEmpty()
                val namespace = "v2:" + JSONObject.quote(subscription) + ":" + pluginId
                if ((running + waiting).any { it.namespace == namespace }) {
                    result.error("BUSY", "插件运行中，请稍后再试", null)
                    return
                }
                ioExecutor.execute {
                    runCatching { cookieJar(namespace)?.clear() }
                        .onSuccess { mainHandler.post { result.success(null) } }
                        .onFailure { mainHandler.post { result.error("STORAGE", "无法清除登录状态", null) } }
                }
            }
            "httpGetText" -> {
                val url = call.argument<String>("url")?.trim().orEmpty()
                val headers = toStringMap(call.argument<Any>("headers"))
                if (url.isEmpty()) {
                    result.error("INVALID_ARGUMENT", "URL 不能为空", null)
                    return
                }
                val settled = AtomicBoolean(false)
                ioExecutor.execute {
                    try {
                        val res = executeHttp(
                            pluginId = "__sync__",
                            urlStr = url,
                            method = "GET",
                            headers = headers,
                            bodyBytes = null,
                            followRedirects = true,
                            timeoutMs = 20000,
                            maxBytes = MAX_BYTES_CAP,
                            credentials = "omit",
                            requestedCharset = null,
                        )
                        if (res.status >= 400) {
                            deliverError(result, settled, "NETWORK", "HTTP ${res.status}")
                        } else {
                            deliverSuccess(result, settled, res.decodeText(null))
                        }
                    } catch (t: Throwable) {
                        deliverError(result, settled, "NETWORK", t.message ?: "请求失败")
                    }
                }
            }

            "fetchBytes" -> {
                val url = call.argument<String>("url")?.trim().orEmpty()
                val headers = toStringMap(call.argument<Any>("headers"))
                val transform = call.argument<Map<*, *>>("transform")
                if (url.isEmpty()) {
                    result.error("INVALID_ARGUMENT", "URL 不能为空", null)
                    return
                }
                val settled = AtomicBoolean(false)
                ioExecutor.execute {
                    try {
                        val res = executeHttp(
                            pluginId = "__img__",
                            urlStr = url,
                            method = "GET",
                            headers = headers,
                            bodyBytes = null,
                            followRedirects = true,
                            timeoutMs = 20000,
                            maxBytes = MAX_BYTES_CAP,
                            credentials = "include",
                            requestedCharset = null,
                        )
                        if (res.status >= 400) {
                            deliverError(result, settled, "NETWORK", "HTTP ${res.status}")
                            return@execute
                        }
                        var data = res.bytes
                        if (transform != null) {
                            val type = transform["type"]?.toString()?.lowercase().orEmpty()
                            if (type == "aes-cbc") {
                                val keyB64 = transform["key"]?.toString().orEmpty()
                                val ivB64 = transform["iv"]?.toString().orEmpty()
                                val pad = transform["padding"]?.toString()?.lowercase() ?: "pkcs7"
                                val key = Base64.decode(keyB64, Base64.DEFAULT)
                                val iv = Base64.decode(ivB64, Base64.DEFAULT)
                                val algName = if (pad == "none") "AES/CBC/NoPadding" else "AES/CBC/PKCS5Padding"
                                val cipher = Cipher.getInstance(algName)
                                cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
                                data = cipher.doFinal(data)
                            }
                        }
                        deliverSuccess(result, settled, data)
                    } catch (t: Throwable) {
                        deliverError(result, settled, "NETWORK", t.message ?: "图片拉取失败")
                    }
                }
            }

            "meta" -> {
                val code = call.argument<String>("code") ?: ""
                val settings = call.argument<Any>("settings")
                val endpoint = call.argument<Any>("endpoint")
                val payload = JSONObject().apply {
                    put("cmd", "meta")
                    put("code", code)
                    if (settings != null) put("settings", valueToJson(settings))
                    if (endpoint != null) put("endpoint", valueToJson(endpoint))
                }
                dispatchWebViewCall(payload.toString(), timeoutMs = 15000, result = result)
            }

            "invoke" -> {
                val pluginId = call.argument<String>("pluginId") ?: ""
                val code = call.argument<String>("code") ?: ""
                val method = call.argument<String>("method") ?: ""
                val params = call.argument<Any>("params")
                val settings = call.argument<Any>("settings")
                val endpoint = call.argument<Any>("endpoint")
                val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong() ?: 35000L).coerceIn(3000L, 60000L)
                val payload = JSONObject().apply {
                    put("cmd", "invoke")
                    put("pluginId", pluginId)
                    put("code", code)
                    put("method", method)
                    put("timeoutMs", timeoutMs)
                    if (params != null) put("params", valueToJson(params))
                    if (settings != null) put("settings", valueToJson(settings))
                    if (endpoint != null) put("endpoint", valueToJson(endpoint))
                }
                val subscription = call.argument<String>("subscriptionId").orEmpty()
                if (!Regex("[A-Za-z0-9._-]{1,80}").matches(pluginId) || subscription.isBlank()) {
                    result.error("INVALID_ARGUMENT", "缺少有效的插件身份", null)
                    return
                }
                val namespace = "v2:" + JSONObject.quote(subscription) + ":" + pluginId
                dispatchWebViewCall(payload.toString(), timeoutMs + 5000L, result, namespace)
            }

            else -> result.notImplemented()
        }
    }

    private fun deliverSuccess(result: MethodChannel.Result, settled: AtomicBoolean, value: Any?) {
        if (settled.compareAndSet(false, true)) {
            mainHandler.post { result.success(value) }
        }
    }

    private fun deliverError(
        result: MethodChannel.Result,
        settled: AtomicBoolean,
        code: String,
        message: String,
    ) {
        if (settled.compareAndSet(false, true)) {
            mainHandler.post { result.error(code, message, null) }
        }
    }

    private fun dispatchWebViewCall(
        request: String, timeoutMs: Long, result: MethodChannel.Result, namespace: String? = null,
    ) {
        mainHandler.post {
            val call = Invocation(request, result, namespace)
            waiting.addLast(call)
            mainHandler.postDelayed(call.timeout, timeoutMs)
            drainQueue()
        }
    }

    private fun drainQueue() {
        while (running.size < MAX_ACTIVE_CALLS && waiting.isNotEmpty()) {
            val call = waiting.removeFirst()
            running.add(call)
            call.start()
        }
    }

    // One JS realm and bridge per invocation. A metadata probe has no storage or HTTP authority.
    private class Invocation(
        private val request: String,
        private val result: MethodChannel.Result,
        val namespace: String?,
    ) {
        val id = UUID.randomUUID().toString()
        val timeout = Runnable { fail("TIMEOUT", "插件执行超时") }
        @Volatile var active = true
            private set
        private var view: WebView? = null
        private var dispatched = false

        @SuppressLint("SetJavaScriptEnabled", "JavascriptInterface")
        fun start() {
            try {
                val browser = WebView(requireNotNull(appContext))
                view = browser
                browser.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = false
                    allowFileAccess = false
                    allowContentAccess = false
                    blockNetworkLoads = true
                    mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
                }
                browser.addJavascriptInterface(JsBridge(this), "_hppNative")
                browser.webViewClient = object : WebViewClient() {
                    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                        fail("RENDERER_GONE", "插件进程已退出，请重试")
                        return true
                    }

                    @Suppress("OVERRIDE_DEPRECATION")
                    override fun shouldOverrideUrlLoading(view: WebView, url: String) = true
                }
                browser.loadDataWithBaseURL("https://$id.hpp.invalid/", hostHtml, "text/html", "utf-8", null)
            } catch (e: Exception) {
                fail("INTERNAL", "插件环境初始化失败：${e.message}")
            }
        }

        fun ready() {
            if (!active || dispatched) return
            dispatched = true
            evaluate("window.__hppRun(${JSONObject.quote(id)}, ${JSONObject.quote(request)});")
        }

        fun evaluate(script: String) {
            if (!active) return
            try {
                view?.evaluateJavascript(script, null)
            } catch (e: Exception) {
                fail("INTERNAL", "插件调用失败：${e.message}")
            }
        }

        private fun release(): Boolean {
            if (!active) return false
            active = false
            mainHandler.removeCallbacks(timeout)
            waiting.remove(this)
            running.remove(this)
            val old = view
            view = null
            mainHandler.post {
                runCatching { old?.destroy() }
                drainQueue()
            }
            return true
        }

        fun fail(code: String, message: String) {
            if (release()) result.error(code, message, null)
        }

        fun complete(json: String) {
            if (!active || !dispatched) return
            try {
                val obj = JSONObject(json)
                if (obj.optBoolean("ok")) {
                    val value = jsonToValue(obj.opt("result"))
                    if (release()) result.success(value)
                } else {
                    val err = obj.optJSONObject("error")
                    fail(err?.optString("code")?.ifEmpty { "UPSTREAM_ERROR" } ?: "UPSTREAM_ERROR",
                        err?.optString("message")?.ifEmpty { "插件执行失败" } ?: "插件执行失败")
                }
            } catch (e: Exception) {
                fail("INTERNAL", "插件返回格式异常：${e.message}")
            }
        }
    }

    private class JsBridge(private val call: Invocation) {
        @JavascriptInterface
        fun onReady() {
            mainHandler.post { call.ready() }
        }

        @JavascriptInterface
        fun onCallResult(callId: String, resultJson: String) {
            if (callId == call.id) mainHandler.post { call.complete(resultJson) }
        }

        @JavascriptInterface
        fun httpFetch(reqId: String, reqJson: String) {
            val pluginId = call.namespace ?: return
            if (!call.active) return
            ioExecutor.execute {
                val resPayload = JSONObject()
                try {
                    val req = JSONObject(reqJson)
                    val urlStr = req.optString("url", "")
                    val method = req.optString("method", "GET").uppercase()
                    val respType = req.optString("responseType", "text")
                    val follow = req.optString("redirect", "follow") != "manual" &&
                        method !in setOf("POST", "PUT", "PATCH", "DELETE")
                    val timeoutMs = req.optInt("timeoutMs", 15000).coerceIn(1000, 30000)
                    val maxBytes = req.optInt("maxBytes", 2 * 1024 * 1024).coerceIn(1024, MAX_BYTES_CAP)
                    val retries = req.optInt("retry", 0).coerceIn(0, 2)
                    val credentials = req.optString("credentials", "include")
                    val requestedCharset = if (req.isNull("charset")) null else req.optString("charset")

                    val hdrs = LinkedHashMap<String, String>()
                    val rawHdrs = req.optJSONObject("headers")
                    if (rawHdrs != null) {
                        val keys = rawHdrs.keys()
                        while (keys.hasNext()) {
                            val k = keys.next()
                            if (!rawHdrs.isNull(k)) hdrs[k] = rawHdrs.optString(k, "")
                        }
                    }

                    var bodyBytes: ByteArray? = null
                    if (method !in setOf("GET", "HEAD")) {
                        if (!req.isNull("body_b64")) {
                            bodyBytes = Base64.decode(req.optString("body_b64"), Base64.DEFAULT)
                        } else if (!req.isNull("body")) {
                            bodyBytes = req.optString("body").toByteArray(Charsets.UTF_8)
                        }
                    }

                    var lastErr: Throwable? = null
                    var httpRes: HttpResult? = null
                    for (attempt in 0..retries) {
                        if (!call.active) return@execute
                        try {
                            httpRes = executeHttp(
                                pluginId = pluginId,
                                urlStr = urlStr,
                                method = method,
                                headers = hdrs,
                                bodyBytes = bodyBytes,
                                followRedirects = follow,
                                timeoutMs = timeoutMs,
                                maxBytes = maxBytes,
                                credentials = credentials,
                                requestedCharset = requestedCharset,
                                invocation = call,
                            )
                            break
                        } catch (t: Throwable) {
                            lastErr = t
                            if (attempt < retries) Thread.sleep(250L * (attempt + 1))
                        }
                    }
                    if (httpRes == null) {
                        throw lastErr ?: RuntimeException("网络请求失败")
                    }

                    val out = JSONObject().apply {
                        put("status", httpRes.status)
                        put("ok", httpRes.status in 200..299)
                        put("url", httpRes.finalUrl)
                        put("headers", JSONObject(httpRes.headers as Map<*, *>))
                        put("setCookies", JSONArray(httpRes.setCookies))
                        put("fromCache", false)
                        if (respType == "bytes") {
                            put("data_b64", Base64.encodeToString(httpRes.bytes, Base64.NO_WRAP))
                        } else {
                            put("data", httpRes.decodeText(requestedCharset))
                        }
                    }
                    resPayload.put("ok", true)
                    resPayload.put("result", out)
                } catch (t: Throwable) {
                    resPayload.put("ok", false)
                    resPayload.put("error", JSONObject().apply {
                        put("code", "NETWORK")
                        put("message", t.message ?: "网络请求失败")
                        put("retryable", true)
                    })
                }
                val js = "window.__hppOnHttpResult && window.__hppOnHttpResult(${JSONObject.quote(reqId)}, ${JSONObject.quote(resPayload.toString())});"
                mainHandler.post {
                    call.evaluate(js)
                }
            }
        }

        @JavascriptInterface
        fun cryptoDigest(alg: String, dataB64: String): String {
            return try {
                val jca = when (alg.lowercase()) {
                    "md5" -> "MD5"
                    "sha1" -> "SHA-1"
                    "sha256" -> "SHA-256"
                    "sha384" -> "SHA-384"
                    "sha512" -> "SHA-512"
                    else -> return "ERR:Unsupported digest: $alg"
                }
                val input = Base64.decode(dataB64, Base64.DEFAULT)
                val out = MessageDigest.getInstance(jca).digest(input)
                Base64.encodeToString(out, Base64.NO_WRAP)
            } catch (t: Throwable) {
                "ERR:${t.message}"
            }
        }

        @JavascriptInterface
        fun cryptoHmac(alg: String, keyB64: String, dataB64: String): String {
            return try {
                val jca = when (alg.lowercase().replace("-", "")) {
                    "sha1" -> "HmacSHA1"
                    "sha256" -> "HmacSHA256"
                    "sha384" -> "HmacSHA384"
                    "sha512" -> "HmacSHA512"
                    "md5" -> "HmacMD5"
                    else -> return "ERR:Unsupported hmac: $alg"
                }
                val key = Base64.decode(keyB64, Base64.DEFAULT)
                val data = Base64.decode(dataB64, Base64.DEFAULT)
                val mac = Mac.getInstance(jca)
                mac.init(SecretKeySpec(key, jca))
                Base64.encodeToString(mac.doFinal(data), Base64.NO_WRAP)
            } catch (t: Throwable) {
                "ERR:${t.message}"
            }
        }

        @JavascriptInterface
        fun cryptoCipher(
            op: String,
            mode: String,
            keyB64: String,
            ivB64: String,
            dataB64: String,
            padding: String,
        ): String {
            return try {
                val key = Base64.decode(keyB64, Base64.DEFAULT)
                if (key.size !in setOf(16, 24, 32)) return "ERR:Invalid AES key length"
                val data = Base64.decode(dataB64, Base64.DEFAULT)
                val iv = if (ivB64.isNotEmpty()) Base64.decode(ivB64, Base64.DEFAULT) else ByteArray(0)
                val m = mode.uppercase()
                val pad = if (padding.lowercase() == "none") "NoPadding" else "PKCS5Padding"
                val transform = when (m) {
                    "ECB" -> "AES/ECB/$pad"
                    "GCM" -> "AES/GCM/NoPadding"
                    "CTR" -> "AES/CTR/NoPadding"
                    else -> "AES/$m/$pad"
                }
                val cipher = Cipher.getInstance(transform)
                val opMode = if (op == "enc") Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE
                val keySpec = SecretKeySpec(key, "AES")
                when (m) {
                    "ECB" -> cipher.init(opMode, keySpec)
                    "GCM" -> cipher.init(opMode, keySpec, GCMParameterSpec(128, iv))
                    else -> cipher.init(opMode, keySpec, IvParameterSpec(iv))
                }
                Base64.encodeToString(cipher.doFinal(data), Base64.NO_WRAP)
            } catch (t: Throwable) {
                "ERR:${t.message}"
            }
        }

        @JavascriptInterface
        fun storageGet(key: String): String {
            val pluginId = call.namespace?.takeIf { call.active } ?: return "null"
            val prefs = storagePrefs() ?: return "null"
            val raw = prefs.getString("${pluginId}::$key", null) ?: return "null"
            return try {
                val obj = JSONObject(raw)
                val exp = obj.optLong("exp", 0L)
                if (exp > 0L && System.currentTimeMillis() > exp) {
                    prefs.edit().remove("${pluginId}::$key").apply()
                    "null"
                } else {
                    obj.optString("v", "null")
                }
            } catch (_: Throwable) {
                "null"
            }
        }

        @JavascriptInterface
        fun storageSet(key: String, valJson: String, ttlSec: Double) {
            val pluginId = call.namespace?.takeIf { call.active } ?: return
            val prefs = storagePrefs() ?: return
            val exp = if (ttlSec > 0) System.currentTimeMillis() + (ttlSec * 1000).toLong() else 0L
            val wrapped = JSONObject().apply {
                put("v", valJson)
                put("exp", exp)
            }
            prefs.edit().putString("${pluginId}::$key", wrapped.toString()).apply()
        }

        @JavascriptInterface
        fun storageRemove(key: String) {
            val pluginId = call.namespace?.takeIf { call.active } ?: return
            storagePrefs()?.edit()?.remove("${pluginId}::$key")?.apply()
        }
    }

    private fun storagePrefs(): SharedPreferences? {
        return appContext?.getSharedPreferences(PREF_NAME, Context.MODE_PRIVATE)
    }

    private data class HttpResult(
        val status: Int,
        val finalUrl: String,
        val headers: Map<String, String>,
        val setCookies: List<String>,
        val bytes: ByteArray,
        val serverCharset: String?,
    ) {
        fun decodeText(requestedCharset: String?): String {
            val csName = requestedCharset?.takeIf { it.isNotBlank() } ?: serverCharset ?: "UTF-8"
            val cs = try {
                Charset.forName(csName)
            } catch (_: Throwable) {
                Charsets.UTF_8
            }
            return String(bytes, cs)
        }
    }

    private fun assertPublicHost(parsedUrl: URL) {
        val host = (parsedUrl.host ?: "").trim().lowercase()
        if (host.isEmpty() || host == "localhost" || host == "localhost.localdomain" ||
            host.endsWith(".local") || host.endsWith(".internal") || host.endsWith(".localhost")
        ) {
            throw SecurityException("不允许访问内网或回环地址")
        }
        val addrs = java.net.InetAddress.getAllByName(host)
        if (addrs.isEmpty()) {
            throw SecurityException("目标主机无法解析")
        }
        for (addr in addrs) {
            if (addr.isAnyLocalAddress || addr.isLoopbackAddress || addr.isLinkLocalAddress ||
                addr.isSiteLocalAddress || addr.isMulticastAddress
            ) {
                throw SecurityException("不允许访问内网或回环地址")
            }
            val bytes = addr.address
            if (bytes.size == 4) {
                val b0 = bytes[0].toInt() and 0xFF
                val b1 = bytes[1].toInt() and 0xFF
                // 拦截 CGNAT 100.64.0.0/10（含阿里云元数据 100.100.100.200）及保留段 0/8、240/4
                if (b0 == 0 || (b0 == 100 && (b1 and 0xC0) == 64) || b0 >= 240) {
                    throw SecurityException("不允许访问保留或元数据地址")
                }
            } else if (bytes.size == 16) {
                val b0 = bytes[0].toInt() and 0xFF
                // IPv6 唯一本地地址 fc00::/7
                if ((b0 and 0xFE) == 0xFC) {
                    throw SecurityException("不允许访问内网或回环地址")
                }
            }
        }
    }

    private fun executeHttp(
        pluginId: String,
        urlStr: String,
        method: String,
        headers: Map<String, String>,
        bodyBytes: ByteArray?,
        followRedirects: Boolean,
        timeoutMs: Int,
        maxBytes: Int,
        credentials: String,
        requestedCharset: String?,
        invocation: Invocation? = null,
    ): HttpResult {
        val initialUrl = URL(urlStr)
        var currentUrl = urlStr
        var redirects = 0
        val collectedSetCookies = ArrayList<String>()

        while (true) {
            check(invocation?.active != false)
            val parsedUrl = URL(currentUrl)
            val proto = parsedUrl.protocol.lowercase()
            if (proto != "http" && proto != "https") {
                throw IllegalArgumentException("仅允许 http/https 地址")
            }
            assertPublicHost(parsedUrl)

            // Use system network stack (honors phone VPN & system HTTP proxy)
            val conn = (parsedUrl.openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                requestMethod = method
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                setRequestProperty("User-Agent", DEFAULT_UA)
                setRequestProperty("Accept-Encoding", "gzip")
                for ((k, v) in headers) {
                    val sensitive = k.lowercase() in setOf("authorization", "cookie", "proxy-authorization")
                    val sameOrigin = initialUrl.host.equals(parsedUrl.host, true) &&
                        initialUrl.protocol == parsedUrl.protocol && initialUrl.port == parsedUrl.port
                    if (k.lowercase() != "host" && (!sensitive || sameOrigin)) setRequestProperty(k, v)
                }
                if (credentials != "omit" && headers.keys.none { it.equals("cookie", ignoreCase = true) }) {
                    val ck = cookieJar(pluginId)?.header(parsedUrl).orEmpty()
                    if (ck.isNotEmpty()) setRequestProperty("Cookie", ck)
                }
            }

            try {
                if (bodyBytes != null && method !in setOf("GET", "HEAD")) {
                    conn.doOutput = true
                    conn.outputStream.use { it.write(bodyBytes) }
                }

                val status = conn.responseCode
                val respHeaders = LinkedHashMap<String, String>()
                val rawSetCookies = ArrayList<String>()
                var idx = 0
                while (true) {
                    val key = conn.getHeaderFieldKey(idx)
                    val value = conn.getHeaderField(idx)
                    if (key == null && value == null) break
                    if (key != null && value != null) {
                        val lower = key.lowercase()
                        if (lower == "set-cookie") {
                            rawSetCookies.add(value)
                        }
                        respHeaders[lower] = if (respHeaders.containsKey(lower)) {
                            "${respHeaders[lower]}, $value"
                        } else {
                            value
                        }
                    }
                    idx++
                }
                if (credentials != "omit" && rawSetCookies.isNotEmpty()) {
                    check(invocation?.active != false)
                    cookieJar(pluginId)?.store(parsedUrl, rawSetCookies)
                    collectedSetCookies.addAll(rawSetCookies)
                }

                if (followRedirects && status in setOf(301, 302, 303, 307, 308) && redirects < 5) {
                    val loc = respHeaders["location"]
                    if (!loc.isNullOrBlank()) {
                        currentUrl = URL(parsedUrl, loc).toString()
                        redirects++
                        continue
                    }
                }

                val rawStream = if (status >= 400) (conn.errorStream ?: conn.inputStream) else conn.inputStream
                val decodedStream = when (respHeaders["content-encoding"]?.lowercase()) {
                    "gzip" -> if (rawStream != null) GZIPInputStream(rawStream) else null
                    "deflate" -> if (rawStream != null) InflaterInputStream(rawStream) else null
                    else -> rawStream
                }

                val outBuf = ByteArrayOutputStream()
                if (decodedStream != null) {
                    decodedStream.use { stream ->
                        val chunk = ByteArray(16384)
                        var total = 0
                        while (true) {
                            val read = stream.read(chunk)
                            if (read < 0) break
                            total += read
                            if (total > maxBytes) {
                                throw RuntimeException("响应体超过大小上限 ($maxBytes bytes)")
                            }
                            outBuf.write(chunk, 0, read)
                        }
                    }
                }

                val serverCharset = extractCharset(respHeaders["content-type"]) ?: requestedCharset
                return HttpResult(
                    status = status,
                    finalUrl = currentUrl,
                    headers = respHeaders,
                    setCookies = collectedSetCookies,
                    bytes = outBuf.toByteArray(),
                    serverCharset = serverCharset,
                )
            } finally {
                conn.disconnect()
            }
        }
    }

    private fun extractCharset(contentType: String?): String? {
        if (contentType.isNullOrBlank()) return null
        val match = Regex("charset=([A-Za-z0-9._-]+)", RegexOption.IGNORE_CASE).find(contentType)
        return match?.groupValues?.getOrNull(1)?.trim()
    }

    private fun cookieJar(namespace: String): HppCookieJar? {
        if (!namespace.startsWith("v2:")) return null
        val prefs = storagePrefs() ?: return null
        return cookieJars.getOrPut(namespace) { HppCookieJar(namespace, prefs) }
    }

    private fun toStringMap(raw: Any?): Map<String, String> {
        if (raw !is Map<*, *>) return emptyMap()
        val out = LinkedHashMap<String, String>()
        for ((k, v) in raw) {
            if (k != null && v != null) out[k.toString()] = v.toString()
        }
        return out
    }

    private fun valueToJson(v: Any?): Any {
        return when (v) {
            null -> JSONObject.NULL
            is Map<*, *> -> JSONObject().apply {
                for ((k, item) in v) {
                    if (k != null) put(k.toString(), valueToJson(item))
                }
            }
            is Iterable<*> -> JSONArray().apply {
                for (item in v) put(valueToJson(item))
            }
            else -> v
        }
    }

    private fun jsonToValue(v: Any?): Any? {
        return when (v) {
            null, JSONObject.NULL -> null
            is JSONObject -> {
                val map = LinkedHashMap<String, Any?>()
                val keys = v.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    map[k] = jsonToValue(v.opt(k))
                }
                map
            }
            is JSONArray -> {
                val list = ArrayList<Any?>(v.length())
                for (i in 0 until v.length()) {
                    list.add(jsonToValue(v.opt(i)))
                }
                list
            }
            else -> v
        }
    }
}
