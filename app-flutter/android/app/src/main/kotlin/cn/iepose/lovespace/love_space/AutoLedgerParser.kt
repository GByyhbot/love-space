package cn.iepose.lovespace.love_space

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import kotlin.math.abs
import kotlin.math.roundToLong

/**
 * 自动记账解析器与本地去重/待确认队列（参考开源 AutoAccounting 规则引擎思想）：
 * - 支持屏幕无障碍节点树解析（微信/支付宝/美团/淘宝/抖音/云闪付/京东/拼多多）
 * - 支持系统通知解析（支付通知/代付通知/银行消费短信或 App 通知）
 * - 自动提取：金额、订单号、购买商品内容、商户名、支付渠道、代付类型（美团代付/淘宝帮付/抖音帮付）
 * - 防重与信息补全：同订单号或 3 分钟内同金额同主体合并去重，若后捕获的屏幕帧含更全的订单号/商品名则自动回填补全。
 */
data class ParsedAutoLedger(
    val id: String = UUID.randomUUID().toString().replace("-", ""),
    val amount: Double,
    val category: String,
    val date: String,
    val orderNo: String,
    val merchant: String,
    val itemName: String,
    val sourceApp: String,
    val payMode: String,       // normal | meituan_daifu | taobao_daifu | douyin_daifu | other_daifu
    val daifuRole: String,     // "" | payer | requester
    val content: String,
    val capturedAtMs: Long = System.currentTimeMillis(),
    val captureSource: String = "screen", // screen | notification | text
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("amount", amount)
        put("category", category)
        put("date", date)
        put("order_no", orderNo)
        put("merchant", merchant)
        put("item_name", itemName)
        put("source_app", sourceApp)
        put("pay_mode", payMode)
        put("daifu_role", daifuRole)
        put("content", content)
        put("captured_at", capturedAtMs / 1000.0)
        put("capture_source", captureSource)
    }

    fun toMap(): Map<String, Any> = mapOf(
        "id" to id,
        "amount" to amount,
        "category" to category,
        "date" to date,
        "order_no" to orderNo,
        "merchant" to merchant,
        "item_name" to itemName,
        "source_app" to sourceApp,
        "pay_mode" to payMode,
        "daifu_role" to daifuRole,
        "content" to content,
        "captured_at" to (capturedAtMs / 1000.0),
        "capture_source" to captureSource,
    )

    companion object {
        fun fromJson(o: JSONObject): ParsedAutoLedger = ParsedAutoLedger(
            id = o.optString("id", ""),
            amount = o.optDouble("amount", 0.0),
            category = o.optString("category", "其他"),
            date = o.optString("date", ""),
            orderNo = o.optString("order_no", ""),
            merchant = o.optString("merchant", ""),
            itemName = o.optString("item_name", ""),
            sourceApp = o.optString("source_app", ""),
            payMode = o.optString("pay_mode", "normal"),
            daifuRole = o.optString("daifu_role", ""),
            content = o.optString("content", ""),
            capturedAtMs = (o.optDouble("captured_at", 0.0) * 1000.0).toLong(),
            captureSource = o.optString("capture_source", "screen"),
        )
    }
}

object AutoLedgerParser {
    val WATCHED_PACKAGES = setOf(
        "com.tencent.mm",
        "com.eg.android.AlipayGphone",
        "com.sankuai.meituan",
        "com.sankuai.meituan.takeoutnew",
        "com.taobao.taobao",
        "com.tmall.wireless",
        "com.ss.android.ugc.aweme",
        "com.ss.android.ugc.aweme.lite",
        "com.unionpay",
        "com.jingdong.app.mall",
        "com.xunmeng.pinduoduo",
    )

    private val PAY_SUCCESS_HINTS = listOf(
        "支付成功", "付款成功", "交易成功", "代付成功", "帮付成功", "已帮TA付款",
        "已为好友付款", "好友已代付", "已完成付款", "下单成功", "订单详情", "账单详情",
        "找人付", "请好友帮付", "帮我付", "帮TA付", "朋友代付", "美团代付", "淘宝帮付", "抖音帮付",
        "扣款成功", "消费成功", "转账成功", "微信支付凭证",
    )

    private val IGNORE_SCREEN_HINTS = listOf(
        "确认付款", "立即支付", "去支付", "输入密码", "确认交易", "余额不足", "支付失败", "取消支付", "退款成功",
    )

    private val ORDER_NO_REGEXES = listOf(
        Regex("""(?:订单编号|订单号|交易单号|商户单号|支付单号|流水号|单号)\s*[:：#]?\s*([A-Za-z0-9_-]{6,48})"""),
        Regex("""\b((?:420000|20\d{2})\d{12,26})\b"""),
    )

    private val LABELED_AMOUNT_REGEX = Regex(
        """(?:实付|实付款|合计|总计|支付金额|付款金额|代付金额|帮付金额|消费|支出|金额)\s*[:：]?\s*[¥￥]?\s*(\d{1,8}(?:\.\d{1,2})?)"""
    )
    private val CURRENCY_AMOUNT_REGEX = Regex("""[¥￥]\s*(\d{1,8}(?:\.\d{1,2})?)""")
    private val YUAN_AMOUNT_REGEX = Regex("""(\d{1,8}(?:\.\d{1,2})?)\s*元""")
    private val BARE_AMOUNT_REGEX = Regex("""^[-]?\s*(\d{1,7}\.\d{2})$""")

    private val ITEM_LABEL_REGEX = Regex(
        """(?:商品名称|商品信息|商品|购买内容|购买商品|订单内容|菜品|宝贝)\s*[:：]\s*([^\n\r]{2,120})"""
    )
    private val MERCHANT_LABEL_REGEX = Regex(
        """(?:收款方|商户全称|商户名称|商户|店铺名称|店铺|门店|付款给)\s*[:：]\s*([^\n\r,，。；;]{2,60})"""
    )

    private val CATEGORY_RULES: List<Pair<String, List<String>>> = listOf(
        "餐饮" to listOf("外卖", "美团外卖", "饿了么", "奶茶", "咖啡", "瑞幸", "星巴克", "霸王茶姬", "喜茶", "蜜雪", "麦当劳", "肯德基", "汉堡", "火锅", "烧烤", "烤肉", "餐厅", "饭店", "小吃", "水果", "生鲜", "零食", "蛋糕", "甜品"),
        "交通" to listOf("滴滴", "打车", "出租车", "地铁", "公交", "高铁", "火车", "12306", "机票", "加油", "停车", "高速", "单车", "哈啰"),
        "旅行" to listOf("酒店", "民宿", "携程", "去哪儿", "飞猪", "景区", "门票", "旅游"),
        "礼物" to listOf("鲜花", "花店", "口红", "香水", "首饰", "项链", "戒指", "礼物", "礼品", "盲盒", "玩偶"),
        "娱乐" to listOf("电影", "猫眼", "淘票票", "演出", "演唱会", "KTV", "密室", "剧本杀", "游戏", "会员", "VIP"),
        "生活" to listOf("超市", "便利店", "全家", "罗森", "屈臣氏", "水费", "电费", "燃气", "物业", "话费", "房租", "日用", "药房", "药店", "淘宝", "天猫", "京东", "拼多多", "抖音商城"),
    )

    fun sourceAppOfPackage(pkg: String): String = when (pkg) {
        "com.tencent.mm" -> "wechat"
        "com.eg.android.AlipayGphone" -> "alipay"
        "com.sankuai.meituan", "com.sankuai.meituan.takeoutnew" -> "meituan"
        "com.taobao.taobao", "com.tmall.wireless" -> "taobao"
        "com.ss.android.ugc.aweme", "com.ss.android.ugc.aweme.lite" -> "douyin"
        "com.unionpay" -> "unionpay"
        "com.jingdong.app.mall" -> "jd"
        "com.xunmeng.pinduoduo" -> "pdd"
        else -> pkg.substringAfterLast('.').lowercase(Locale.ROOT).take(32)
    }

    fun todayStr(): String = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date())

    fun normalizeOrderNo(raw: String): String {
        val cleaned = raw.trim().replace(Regex("[^0-9A-Za-z_-]+"), "")
        return if (cleaned.length >= 6) cleaned.take(80) else ""
    }

    fun inferCategory(text: String, payMode: String): String {
        for ((cat, kws) in CATEGORY_RULES) {
            if (kws.any { text.contains(it) }) return cat
        }
        return when (payMode) {
            "meituan_daifu" -> "餐饮"
            "taobao_daifu", "douyin_daifu" -> "生活"
            else -> "其他"
        }
    }

    fun detectPayMode(fullText: String, sourceApp: String): Pair<String, String> {
        val isDaifu = listOf("代付", "帮付", "帮我付", "帮TA付", "帮ta付", "找人付", "请好友付", "为好友付款").any {
            fullText.contains(it)
        }
        if (!isDaifu) return "normal" to ""

        val role = if (listOf("请好友", "帮我付", "找人付", "等待好友付款", "已发送代付").any { fullText.contains(it) }) {
            "requester"
        } else {
            "payer"
        }
        val mode = when {
            fullText.contains("美团") || sourceApp == "meituan" -> "meituan_daifu"
            fullText.contains("淘宝") || fullText.contains("天猫") || sourceApp == "taobao" -> "taobao_daifu"
            fullText.contains("抖音") || fullText.contains("抖店") || sourceApp == "douyin" -> "douyin_daifu"
            else -> "other_daifu"
        }
        return mode to role
    }

    fun buildContent(
        merchant: String,
        itemName: String,
        payMode: String,
        daifuRole: String,
        orderNo: String,
    ): String {
        val parts = mutableListOf<String>()
        val label = when (payMode) {
            "meituan_daifu" -> "美团代付"
            "taobao_daifu" -> "淘宝帮付"
            "douyin_daifu" -> "抖音帮付"
            "other_daifu" -> "好友代付"
            else -> ""
        }
        if (label.isNotEmpty()) {
            when (daifuRole) {
                "payer" -> parts.add("[$label·帮TA付]")
                "requester" -> parts.add("[$label·请TA付]")
                else -> parts.add("[$label]")
            }
        }
        if (merchant.isNotEmpty() && itemName.isNotEmpty() && !merchant.contains(itemName)) {
            parts.add("$merchant · $itemName")
        } else if (itemName.isNotEmpty()) {
            parts.add(itemName)
        } else if (merchant.isNotEmpty()) {
            parts.add(merchant)
        }
        if (parts.isEmpty() && orderNo.isNotEmpty()) {
            parts.add("订单 ${orderNo.takeLast(8)}")
        }
        return parts.joinToString(" ").take(200)
    }

    /**
     * 解析屏幕无障碍文本节点列表。
     * 只有页面命中支付成功/订单详情/代付成功特征，且未命中待支付弹窗特征时才触发。
     */
    fun parseScreenNodes(packageName: String, rawNodes: List<String>): ParsedAutoLedger? {
        val nodes = rawNodes.map { it.trim() }.filter { it.isNotEmpty() }
        if (nodes.size < 2) return null
        val fullText = nodes.joinToString("\n")
        val hasSuccess = PAY_SUCCESS_HINTS.any { fullText.contains(it) }
        if (!hasSuccess) return null
        // 若是待付款确认页且没有明确「支付成功/代付成功/帮付成功/订单详情」，跳过避免误记未支付订单
        val isPendingPay = IGNORE_SCREEN_HINTS.any { fullText.contains(it) } &&
            listOf("支付成功", "付款成功", "代付成功", "帮付成功", "交易成功", "订单详情", "账单详情").none {
                fullText.contains(it)
            }
        if (isPendingPay) return null

        val sourceApp = sourceAppOfPackage(packageName)
        val amount = extractAmount(nodes, fullText) ?: return null
        val orderNo = extractOrderNo(nodes, fullText)
        val merchant = extractLabeledValue(nodes, fullText, MERCHANT_LABEL_REGEX, listOf("收款方", "商户全称", "商户名称", "店铺", "门店"))
        var itemName = extractLabeledValue(nodes, fullText, ITEM_LABEL_REGEX, listOf("商品名称", "商品", "购买内容", "菜品", "宝贝"))
        if (itemName.isEmpty()) {
            itemName = guessProductNameFromNodes(nodes, merchant, orderNo)
        }
        val (payMode, daifuRole) = detectPayMode(fullText, sourceApp)
        val category = inferCategory("$merchant $itemName $fullText", payMode)
        val content = buildContent(merchant, itemName, payMode, daifuRole, orderNo)

        return ParsedAutoLedger(
            amount = amount,
            category = category,
            date = todayStr(),
            orderNo = orderNo,
            merchant = merchant.take(120),
            itemName = itemName.take(200),
            sourceApp = sourceApp,
            payMode = payMode,
            daifuRole = daifuRole,
            content = content,
            captureSource = "screen",
        )
    }

    /**
     * 解析系统通知栏消费/代付通知。
     */
    fun parseNotification(packageName: String, title: String, text: String): ParsedAutoLedger? {
        val combined = "$title\n$text".trim()
        if (combined.length < 4) return null
        val isExpense = listOf(
            "支付", "付款", "消费", "支出", "扣款", "代付", "帮付", "实付", "已付", "微信支付", "支付宝"
        ).any { combined.contains(it) }
        val isIncomeOrRefund = listOf("收款", "到账", "退款", "收入", "转入", "提现", "验证码").any {
            combined.contains(it)
        } && !listOf("代付", "帮付", "付款成功", "支付成功").any { combined.contains(it) }
        if (!isExpense || isIncomeOrRefund) return null

        val nodes = combined.lines().map { it.trim() }.filter { it.isNotEmpty() }
        val amount = extractAmount(nodes, combined) ?: return null
        val sourceApp = sourceAppOfPackage(packageName)
        val orderNo = extractOrderNo(nodes, combined)
        val merchant = extractLabeledValue(nodes, combined, MERCHANT_LABEL_REGEX, listOf("收款方", "商户", "店铺"))
            .ifEmpty {
                // 微信/支付宝常见通知格式："已支付¥32.50给麦当劳" 或 "向星巴克付款35.00元"
                Regex("""(?:给|向|在)([^\s,，。；;¥￥0-9]{2,24})(?:付款|支付|消费)""")
                    .find(combined)?.groupValues?.getOrNull(1)?.trim() ?: ""
            }
        val itemName = extractLabeledValue(nodes, combined, ITEM_LABEL_REGEX, listOf("商品", "购买内容"))
        val (payMode, daifuRole) = detectPayMode(combined, sourceApp)
        val category = inferCategory("$merchant $itemName $combined", payMode)
        val content = buildContent(merchant, itemName, payMode, daifuRole, orderNo)
            .ifEmpty { text.trim().take(80) }

        return ParsedAutoLedger(
            amount = amount,
            category = category,
            date = todayStr(),
            orderNo = orderNo,
            merchant = merchant.take(120),
            itemName = itemName.take(200),
            sourceApp = sourceApp,
            payMode = payMode,
            daifuRole = daifuRole,
            content = content,
            captureSource = "notification",
        )
    }

    /**
     * 解析用户手动粘贴的账单/代付文本。
     */
    fun parseFreeText(rawText: String): ParsedAutoLedger? {
        val text = rawText.trim()
        if (text.isEmpty()) return null
        val nodes = text.lines().map { it.trim() }.filter { it.isNotEmpty() }
        val amount = extractAmount(nodes, text) ?: return null
        val orderNo = extractOrderNo(nodes, text)
        val merchant = extractLabeledValue(nodes, text, MERCHANT_LABEL_REGEX, listOf("收款方", "商户", "店铺"))
        val itemName = extractLabeledValue(nodes, text, ITEM_LABEL_REGEX, listOf("商品", "购买内容", "菜品", "宝贝"))
        val sourceApp = when {
            text.contains("美团") -> "meituan"
            text.contains("淘宝") || text.contains("天猫") -> "taobao"
            text.contains("抖音") -> "douyin"
            text.contains("支付宝") -> "alipay"
            text.contains("微信") -> "wechat"
            else -> "text"
        }
        val (payMode, daifuRole) = detectPayMode(text, sourceApp)
        val category = inferCategory("$merchant $itemName $text", payMode)
        val content = buildContent(merchant, itemName, payMode, daifuRole, orderNo)
        return ParsedAutoLedger(
            amount = amount,
            category = category,
            date = todayStr(),
            orderNo = orderNo,
            merchant = merchant.take(120),
            itemName = itemName.take(200),
            sourceApp = sourceApp,
            payMode = payMode,
            daifuRole = daifuRole,
            content = content,
            captureSource = "text",
        )
    }

    private fun extractAmount(nodes: List<String>, fullText: String): Double? {
        LABELED_AMOUNT_REGEX.find(fullText)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
            if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
        }
        CURRENCY_AMOUNT_REGEX.find(fullText)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
            if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
        }
        YUAN_AMOUNT_REGEX.find(fullText)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
            if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
        }
        for (n in nodes) {
            BARE_AMOUNT_REGEX.find(n)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
                if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
            }
        }
        return null
    }

    private fun extractOrderNo(nodes: List<String>, fullText: String): String {
        for (rx in ORDER_NO_REGEXES) {
            rx.find(fullText)?.groupValues?.getOrNull(1)?.let {
                val norm = normalizeOrderNo(it)
                if (norm.isNotEmpty()) return norm
            }
        }
        // 屏幕节点中常见“订单编号”和单号分在相邻两个 TextView
        val orderLabels = setOf("订单编号", "订单号", "交易单号", "商户单号", "支付单号")
        for (i in 0 until nodes.size - 1) {
            if (orderLabels.any { nodes[i].contains(it) }) {
                val next = normalizeOrderNo(nodes[i + 1])
                if (next.length >= 8) return next
            }
        }
        return ""
    }

    private fun extractLabeledValue(
        nodes: List<String>,
        fullText: String,
        inlineRegex: Regex,
        adjacentLabels: List<String>,
    ): String {
        inlineRegex.find(fullText)?.groupValues?.getOrNull(1)?.trim()?.let {
            if (it.isNotEmpty()) return it
        }
        for (i in 0 until nodes.size - 1) {
            if (adjacentLabels.any { nodes[i] == it || nodes[i] == "$it:" || nodes[i] == "$it：" }) {
                val v = nodes[i + 1].trim()
                if (v.length in 2..120 && !v.startsWith("¥") && !v.startsWith("￥")) {
                    return v
                }
            }
        }
        return ""
    }

    private fun guessProductNameFromNodes(nodes: List<String>, merchant: String, orderNo: String): String {
        val stopWords = setOf(
            "支付成功", "付款成功", "代付成功", "帮付成功", "交易成功", "完成", "返回", "确定",
            "查看订单", "订单详情", "账单详情", "微信支付", "支付宝", "实付款", "实付", "合计",
            "美团代付", "淘宝帮付", "抖音帮付", "好友代付", "找人付", "请好友帮付",
        )
        return nodes.firstOrNull { line ->
            line.length in 4..48 &&
                line != merchant &&
                (orderNo.isEmpty() || !line.contains(orderNo)) &&
                !line.startsWith("¥") && !line.startsWith("￥") &&
                !line.matches(Regex("""^[\d.:/\-\s]+$""")) &&
                stopWords.none { line == it }
        } ?: ""
    }
}

/**
 * 本地持久化配置、防重指纹表与待确认队列（跨 Service 与 MainActivity 共享）。
 */
object AutoLedgerStore {
    private const val PREFS = "love_auto_ledger"
    private const val KEY_ENABLED = "enabled"
    private const val KEY_AUTO_COMMIT = "auto_commit"
    private const val KEY_PENDING = "pending_json"
    private const val KEY_SEEN = "seen_json"
    private const val WINDOW_MS = 180_000L

    private val lock = Any()

    private fun prefs(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isEnabled(ctx: Context): Boolean = prefs(ctx).getBoolean(KEY_ENABLED, false)
    fun isAutoCommit(ctx: Context): Boolean = prefs(ctx).getBoolean(KEY_AUTO_COMMIT, false)

    fun setConfig(ctx: Context, enabled: Boolean?, autoCommit: Boolean?) {
        val ed = prefs(ctx).edit()
        if (enabled != null) ed.putBoolean(KEY_ENABLED, enabled)
        if (autoCommit != null) ed.putBoolean(KEY_AUTO_COMMIT, autoCommit)
        ed.apply()
    }

    fun getPending(ctx: Context): List<ParsedAutoLedger> = synchronized(lock) {
        val raw = prefs(ctx).getString(KEY_PENDING, "[]") ?: "[]"
        val arr = try { JSONArray(raw) } catch (_: Exception) { JSONArray() }
        val out = mutableListOf<ParsedAutoLedger>()
        for (i in 0 until arr.length()) {
            arr.optJSONObject(i)?.let { out.add(ParsedAutoLedger.fromJson(it)) }
        }
        out
    }

    fun removePending(ctx: Context, id: String) = synchronized(lock) {
        val list = getPending(ctx).filterNot { it.id == id }
        savePending(ctx, list)
    }

    fun clearPending(ctx: Context) = synchronized(lock) {
        savePending(ctx, emptyList())
    }

    /**
     * 写入新捕获记录并执行本地去重/补全：
     * - 若命中重复且有更丰富的订单号/商品内容，原地更新待确认项并返回更新后的对象；
     * - 若完全重复且无新信息，返回 null（不重复推送通知/事件）。
     */
    fun recordOrMerge(ctx: Context, item: ParsedAutoLedger): ParsedAutoLedger? = synchronized(lock) {
        val pending = getPending(ctx).toMutableList()
        val seen = loadSeen(ctx).toMutableList()
        val nowMs = System.currentTimeMillis()
        val amountCents = (item.amount * 100.0).roundToLong()

        // 1. 先检查待确认队列里是否已有同一笔（订单号相同，或 3 分钟内同金额同主体）
        val matchIdx = pending.indexOfFirst { ex ->
            (item.orderNo.isNotEmpty() && ex.orderNo.isNotEmpty() && item.orderNo == ex.orderNo) ||
                ((ex.amount * 100.0).roundToLong() == amountCents &&
                    abs(ex.capturedAtMs - item.capturedAtMs) <= WINDOW_MS &&
                    (ex.payMode == item.payMode || ex.sourceApp == item.sourceApp ||
                        (item.orderNo.isNotEmpty() && ex.orderNo.isEmpty()) ||
                        (ex.orderNo.isNotEmpty() && item.orderNo.isEmpty())))
        }
        if (matchIdx >= 0) {
            val ex = pending[matchIdx]
            val mergedOrder = ex.orderNo.ifEmpty { item.orderNo }
            val mergedMerchant = ex.merchant.ifEmpty { item.merchant }
            val mergedItem = ex.itemName.ifEmpty { item.itemName }
            val mergedMode = if (ex.payMode == "normal" && item.payMode != "normal") item.payMode else ex.payMode
            val mergedRole = ex.daifuRole.ifEmpty { item.daifuRole }
            val changed = mergedOrder != ex.orderNo || mergedMerchant != ex.merchant ||
                mergedItem != ex.itemName || mergedMode != ex.payMode
            if (!changed) return null
            val mergedContent = AutoLedgerParser.buildContent(
                mergedMerchant, mergedItem, mergedMode, mergedRole, mergedOrder
            ).ifEmpty { ex.content }
            val updated = ex.copy(
                orderNo = mergedOrder,
                merchant = mergedMerchant,
                itemName = mergedItem,
                payMode = mergedMode,
                daifuRole = mergedRole,
                content = mergedContent,
            )
            pending[matchIdx] = updated
            savePending(ctx, pending)
            addSeen(seen, updated, nowMs)
            saveSeen(ctx, seen)
            return updated
        }

        // 2. 检查近期已处理/已忽略的指纹表（防止同一屏幕重复弹窗）
        val fp = fingerprintOf(item)
        val alreadySeen = seen.any { entry ->
            val ts = entry.optLong("ts", 0L)
            val ord = entry.optString("order_no", "")
            val ef = entry.optString("fp", "")
            (item.orderNo.isNotEmpty() && ord == item.orderNo) ||
                (ef == fp && abs(nowMs - ts) <= WINDOW_MS)
        }
        if (alreadySeen) return null

        pending.add(0, item)
        if (pending.size > 50) pending.subList(50, pending.size).clear()
        savePending(ctx, pending)
        addSeen(seen, item, nowMs)
        saveSeen(ctx, seen)
        return item
    }

    private fun savePending(ctx: Context, list: List<ParsedAutoLedger>) {
        val arr = JSONArray()
        list.forEach { arr.put(it.toJson()) }
        prefs(ctx).edit().putString(KEY_PENDING, arr.toString()).apply()
    }

    private fun loadSeen(ctx: Context): List<JSONObject> {
        val raw = prefs(ctx).getString(KEY_SEEN, "[]") ?: "[]"
        val arr = try { JSONArray(raw) } catch (_: Exception) { JSONArray() }
        val out = mutableListOf<JSONObject>()
        val cutoff = System.currentTimeMillis() - 7L * 86400_000L
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            if (o.optLong("ts", 0L) >= cutoff) out.add(o)
        }
        return out
    }

    private fun addSeen(seen: MutableList<JSONObject>, item: ParsedAutoLedger, ts: Long) {
        seen.add(0, JSONObject().apply {
            put("order_no", item.orderNo)
            put("fp", fingerprintOf(item))
            put("ts", ts)
        })
        if (seen.size > 200) seen.subList(200, seen.size).clear()
    }

    private fun saveSeen(ctx: Context, list: List<JSONObject>) {
        val arr = JSONArray()
        list.forEach { arr.put(it) }
        prefs(ctx).edit().putString(KEY_SEEN, arr.toString()).apply()
    }

    private fun fingerprintOf(item: ParsedAutoLedger): String {
        val cents = (item.amount * 100.0).roundToLong()
        val raw = if (item.orderNo.isNotEmpty()) {
            "ord:${item.orderNo}"
        } else {
            "fp:${item.date}|$cents|${item.sourceApp}|${item.payMode}|${item.merchant.lowercase(Locale.ROOT)}"
        }
        val md = MessageDigest.getInstance("SHA-1").digest(raw.toByteArray())
        return md.joinToString("") { "%02x".format(it) }.take(24)
    }
}
