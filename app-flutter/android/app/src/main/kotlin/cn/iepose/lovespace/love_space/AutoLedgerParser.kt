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
 * 自动记账解析器与本地去重/待确认队列（参考 AutoAccounting / Lite_Bookkeeping / SmartLedger 节点规则）：
 * - 完整支持：支付成功页 + 账单详情页 + 订单详情页 + 代付/帮付页
 * - 支持微信、支付宝、美团/美团外卖、大众点评、淘宝/天猫、抖音、云闪付、京东、拼多多
 * - 处理拆分货币节点（如 "¥" 与 "38.50" 分属两个 TextView）、负数支出格式（"-38.50"）、相邻键值节点
 * - 自动提取：金额、订单号/交易单号、购买商品内容、商户名、支付渠道、美团代付/淘宝帮付/抖音帮付
 * - 本地防重 + 滚动补全：先抓到金额后滚动露出订单号时自动回填补全，不重复记账。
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
        "com.dianping.v1",
        "com.taobao.taobao",
        "com.tmall.wireless",
        "com.ss.android.ugc.aweme",
        "com.ss.android.ugc.aweme.lite",
        "com.unionpay",
        "com.jingdong.app.mall",
        "com.xunmeng.pinduoduo",
    )

    // 明确的支付/代付成功标志（命中任意 1 条即视为有效消费页）
    private val PAY_SUCCESS_HINTS = listOf(
        "支付成功", "付款成功", "交易成功", "支付完成", "交易完成", "已支付", "已付款",
        "代付成功", "帮付成功", "已帮TA付款", "已为好友付款", "好友已代付", "已完成付款",
        "扣款成功", "消费成功", "转账成功", "微信支付凭证", "付款完成",
        "找人付", "请好友帮付", "帮我付", "帮TA付", "朋友代付", "美团代付", "淘宝帮付", "抖音帮付",
    )

    // 账单/订单详情页结构特征（命中 >= 2 条即视为已打开订单/账单详情页，参考 AutoAccounting / Lite_Bookkeeping）
    private val ORDER_DETAIL_MARKERS = listOf(
        "账单详情", "交易详情", "订单详情", "订单编号", "订单号", "交易单号", "商户单号",
        "商家订单号", "支付单号", "支付时间", "付款时间", "创建时间", "下单时间",
        "付款方式", "支付方式", "当前状态", "商品说明", "商品信息", "商品名称",
        "收款方", "商户全称", "实付款", "实付金额", "实付", "合计实付", "支付金额",
        "消费金额", "付款金额", "交易快照", "收单机构", "全部账单",
    )

    // 明确未支付 / 取消 / 退款页面特征（若非代付页则跳过）
    private val UNPAID_OR_REFUND_HINTS = listOf(
        "输入支付密码", "请输入支付密码", "余额不足", "支付失败",
        "交易关闭", "订单已取消", "已取消订单", "退款成功", "已全额退款", "等待买家付款",
    )

    private val ORDER_NO_REGEXES = listOf(
        Regex("""(?:订单编号|订单号|交易单号|商户单号|商家订单号|支付单号|流水号|单号)\s*[:：#]?\s*([A-Za-z0-9_-]{6,48})"""),
        Regex("""\b((?:420000|20\d{2})\d{12,26})\b"""),
    )

    private val LABELED_AMOUNT_REGEX = Regex(
        """(?:实付款|实付金额|实付|合计实付|合计|总计|支付金额|付款金额|交易金额|代付金额|帮付金额|消费金额|消费|支出|金额)\s*[:：]?\s*[-]?[¥￥]?\s*(\d{1,8}(?:\.\d{1,2})?)"""
    )
    private val CURRENCY_AMOUNT_REGEX = Regex("""[-]?\s*[¥￥]\s*(\d{1,8}(?:\.\d{1,2})?)""")
    private val YUAN_AMOUNT_REGEX = Regex("""[-]?\s*(\d{1,8}(?:\.\d{1,2})?)\s*元""")
    private val NEGATIVE_EXPENSE_REGEX = Regex("""^-\s*(\d{1,7}\.\d{1,2})$""")
    private val BARE_AMOUNT_REGEX = Regex("""^(\d{1,7}\.\d{2})$""")

    private val ITEM_LABEL_REGEX = Regex(
        """(?:商品说明|商品名称|商品信息|商品|购买内容|购买商品|订单内容|菜品|宝贝)\s*[:：]\s*([^\n\r]{2,120})"""
    )
    private val MERCHANT_LABEL_REGEX = Regex(
        """(?:收款方|商户全称|商户名称|商家名称|商户|店铺名称|店铺|门店|付款给)\s*[:：]\s*([^\n\r,，。；;]{2,60})"""
    )

    private val CATEGORY_RULES: List<Pair<String, List<String>>> = listOf(
        "餐饮" to listOf("外卖", "美团外卖", "饿了么", "奶茶", "咖啡", "瑞幸", "星巴克", "霸王茶姬", "喜茶", "蜜雪", "麦当劳", "肯德基", "汉堡", "火锅", "烧烤", "烤肉", "餐厅", "饭店", "小吃", "水果", "生鲜", "零食", "蛋糕", "甜品", "点评"),
        "交通" to listOf("滴滴", "打车", "出租车", "地铁", "公交", "高铁", "火车", "12306", "机票", "加油", "停车", "高速", "单车", "哈啰"),
        "旅行" to listOf("酒店", "民宿", "携程", "去哪儿", "飞猪", "景区", "门票", "旅游"),
        "礼物" to listOf("鲜花", "花店", "口红", "香水", "首饰", "项链", "戒指", "礼物", "礼品", "盲盒", "玩偶"),
        "娱乐" to listOf("电影", "猫眼", "淘票票", "演出", "演唱会", "KTV", "密室", "剧本杀", "游戏", "会员", "VIP"),
        "生活" to listOf("超市", "便利店", "全家", "罗森", "屈臣氏", "水费", "电费", "燃气", "物业", "话费", "房租", "日用", "药房", "药店", "淘宝", "天猫", "京东", "拼多多", "抖音商城"),
    )

    fun sourceAppOfPackage(pkg: String): String = when (pkg) {
        "com.tencent.mm" -> "wechat"
        "com.eg.android.AlipayGphone" -> "alipay"
        "com.sankuai.meituan", "com.sankuai.meituan.takeoutnew", "com.dianping.v1" -> "meituan"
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
     * 解析屏幕无障碍文本节点列表：
     * - 支持「支付成功页 / 代付成功页」与「已打开的账单详情页 / 订单详情页」两种入口；
     * - 过滤明确未支付/退款/收入页面。
     */
    fun parseScreenNodes(packageName: String, rawNodes: List<String>): ParsedAutoLedger? {
        val nodes = rawNodes.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (nodes.size < 2) return null
        val fullText = nodes.joinToString("\n")
        val sourceApp = sourceAppOfPackage(packageName)
        val (payMode, daifuRole) = detectPayMode(fullText, sourceApp)

        val hasPaySuccess = PAY_SUCCESS_HINTS.any { fullText.contains(it) }
        val detailMarkerCount = ORDER_DETAIL_MARKERS.count { fullText.contains(it) }
        val isOrderOrBillDetail = detailMarkerCount >= 2

        if (!hasPaySuccess && !isOrderOrBillDetail) return null

        // 排除未支付 / 取消 / 退款（代付请求页除外）
        if (payMode == "normal" && UNPAID_OR_REFUND_HINTS.any { fullText.contains(it) }) {
            return null
        }
        // 排除纯收款/收入账单（如 "+50.00" 且含 "收款成功"/"已收钱"）
        if (payMode == "normal" &&
            listOf("已收钱", "收款成功", "已存入零钱", "转入成功").any { fullText.contains(it) } &&
            !listOf("支付成功", "付款成功", "实付款", "付款方式").any { fullText.contains(it) }
        ) {
            return null
        }

        val amount = extractAmount(nodes, fullText) ?: return null
        val orderNo = extractOrderNo(nodes, fullText)
        val merchant = extractLabeledValue(
            nodes, fullText, MERCHANT_LABEL_REGEX,
            listOf("收款方", "商户全称", "商户名称", "商家名称", "商户", "店铺名称", "店铺", "门店"),
        )
        var itemName = extractLabeledValue(
            nodes, fullText, ITEM_LABEL_REGEX,
            listOf("商品说明", "商品名称", "商品信息", "商品", "购买内容", "菜品", "宝贝"),
        )
        if (itemName.isEmpty()) {
            itemName = guessProductNameFromNodes(nodes, merchant, orderNo)
        }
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
        val itemName = extractLabeledValue(nodes, text, ITEM_LABEL_REGEX, listOf("商品说明", "商品", "购买内容", "菜品", "宝贝"))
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
        // 1. 带明确金额标签的行内匹配（实付款/合计/代付金额等）
        LABELED_AMOUNT_REGEX.find(fullText)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
            if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
        }
        // 2. 相邻节点：前一个节点是金额标签，后一个节点是数字/带货币符号
        val amountLabels = setOf("实付款", "实付金额", "实付", "合计", "总计", "支付金额", "付款金额", "交易金额", "代付金额", "帮付金额")
        for (i in 0 until nodes.size - 1) {
            if (amountLabels.any { nodes[i].contains(it) }) {
                parseNodeNumber(nodes[i + 1])?.let { return it }
                if (i + 2 < nodes.size && (nodes[i + 1] == "¥" || nodes[i + 1] == "￥" || nodes[i + 1] == "-")) {
                    parseNodeNumber(nodes[i + 2])?.let { return it }
                }
            }
        }
        // 3. 拆分货币节点："¥" / "￥" / "-¥" 后紧跟数字节点（淘宝/美团/抖音极常见）
        for (i in 0 until nodes.size - 1) {
            if (nodes[i] == "¥" || nodes[i] == "￥" || nodes[i] == "-¥" || nodes[i] == "-￥") {
                parseNodeNumber(nodes[i + 1])?.let { return it }
            }
        }
        // 4. 微信/支付宝账单详情的负数支出节点（如 "-38.50"）
        for (n in nodes) {
            NEGATIVE_EXPENSE_REGEX.find(n)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
                if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
            }
        }
        // 5. 带 ¥ / ￥ 符号的行内金额
        CURRENCY_AMOUNT_REGEX.find(fullText)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
            if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
        }
        // 6. 带 “元” 的金额
        YUAN_AMOUNT_REGEX.find(fullText)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
            if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
        }
        // 7. 独立两位小数节点（兜底）
        for (n in nodes) {
            BARE_AMOUNT_REGEX.find(n)?.groupValues?.getOrNull(1)?.toDoubleOrNull()?.let {
                if (it > 0 && it <= 100000000) return (it * 100.0).roundToLong() / 100.0
            }
        }
        return null
    }

    private fun parseNodeNumber(raw: String): Double? {
        val cleaned = raw.trim().replace("¥", "").replace("￥", "").replace(",", "").replace("元", "").trimStart('-').trim()
        val v = cleaned.toDoubleOrNull() ?: return null
        return if (v > 0 && v <= 100000000) (v * 100.0).roundToLong() / 100.0 else null
    }

    private fun extractOrderNo(nodes: List<String>, fullText: String): String {
        for (rx in ORDER_NO_REGEXES) {
            rx.find(fullText)?.groupValues?.getOrNull(1)?.let {
                val norm = normalizeOrderNo(it)
                if (norm.isNotEmpty()) return norm
            }
        }
        val orderLabels = setOf("订单编号", "订单号", "交易单号", "商户单号", "商家订单号", "支付单号", "流水号")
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
            "查看订单", "订单详情", "账单详情", "交易详情", "微信支付", "支付宝", "实付款", "实付", "合计",
            "美团代付", "淘宝帮付", "抖音帮付", "好友代付", "找人付", "请好友帮付", "当前状态",
            "支付时间", "付款方式", "支付方式", "交易单号", "商户单号", "订单编号", "商品说明",
            "全部账单", "常见问题", "对此订单有疑问", "再来一单", "联系商家", "申请售后",
        )
        return nodes.firstOrNull { line ->
            line.length in 4..48 &&
                line != merchant &&
                (orderNo.isEmpty() || !line.contains(orderNo)) &&
                !line.startsWith("¥") && !line.startsWith("￥") && !line.startsWith("-") &&
                !line.matches(Regex("""^[\d.:/\-\s]+$""")) &&
                stopWords.none { line == it }
        } ?: ""
    }
}

/**
 * 本地持久化配置、诊断状态、防重指纹表与待确认队列（跨 Service 与 MainActivity 共享）。
 */
object AutoLedgerStore {
    private const val PREFS = "love_auto_ledger"
    private const val KEY_ENABLED = "enabled"
    private const val KEY_AUTO_COMMIT = "auto_commit"
    private const val KEY_DEFAULT_SCOPE = "default_scope" // personal | shared
    private const val KEY_PENDING = "pending_json"
    private const val KEY_SEEN = "seen_json"
    private const val KEY_LAST_PKG = "last_pkg"
    private const val KEY_LAST_AT = "last_at"
    private const val WINDOW_MS = 180_000L

    private val lock = Any()

    private fun prefs(ctx: Context) =
        ctx.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isEnabled(ctx: Context): Boolean = prefs(ctx).getBoolean(KEY_ENABLED, false)
    fun isAutoCommit(ctx: Context): Boolean = prefs(ctx).getBoolean(KEY_AUTO_COMMIT, false)
    fun defaultScope(ctx: Context): String = prefs(ctx).getString(KEY_DEFAULT_SCOPE, "personal") ?: "personal"
    fun lastEventPkg(ctx: Context): String = prefs(ctx).getString(KEY_LAST_PKG, "") ?: ""
    fun lastEventAt(ctx: Context): Long = prefs(ctx).getLong(KEY_LAST_AT, 0L)

    fun recordHeartbeat(ctx: Context, pkg: String) {
        prefs(ctx).edit()
            .putString(KEY_LAST_PKG, AutoLedgerParser.sourceAppOfPackage(pkg))
            .putLong(KEY_LAST_AT, System.currentTimeMillis())
            .apply()
    }

    fun setConfig(ctx: Context, enabled: Boolean?, autoCommit: Boolean?, defaultScope: String? = null) {
        val ed = prefs(ctx).edit()
        if (enabled != null) ed.putBoolean(KEY_ENABLED, enabled)
        if (autoCommit != null) ed.putBoolean(KEY_AUTO_COMMIT, autoCommit)
        if (defaultScope == "personal" || defaultScope == "shared") {
            ed.putString(KEY_DEFAULT_SCOPE, defaultScope)
        }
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

    fun recordOrMerge(ctx: Context, item: ParsedAutoLedger): ParsedAutoLedger? = synchronized(lock) {
        val pending = getPending(ctx).toMutableList()
        val seen = loadSeen(ctx).toMutableList()
        val nowMs = System.currentTimeMillis()
        val amountCents = (item.amount * 100.0).roundToLong()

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
