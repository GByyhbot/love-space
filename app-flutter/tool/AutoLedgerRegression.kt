package cn.iepose.lovespace.love_space

// 独立 JVM 回归，不启动 Android 服务，也不写真实账本。
fun main() {
    val parser = AutoLedgerParser
    fun screen(vararg nodes: String) = parser.parseScreenNodes("com.taobao.taobao", nodes.toList())
    fun notice(text: String) = parser.parseNotification("com.tencent.mm", "微信支付", text)
    val blocked = listOf(
        listOf("购物车", "去结算", "帮我付", "合计￥59.90"),
        listOf("商品详情", "支付成功后发货", "￥59.90"),
        listOf("加入购物车", "交易成功", "￥59.90"),
        listOf("确认订单", "订单编号 123456789", "付款方式", "找人付", "实付款 59.90"),
        listOf("订单详情", "订单编号 123456789", "付款方式", "实付款 59.90"),
        listOf("账单详情", "当前状态", "￥59.90"),
        listOf("支付失败", "代付成功", "￥59.90"),
        listOf("代付成功", "订单编号 123456789", "2026"),
        listOf("交易成功", "收款成功", "￥59.90"),
        listOf("支付成功", "￥19.90", "￥59.90"),
    )
    for (nodes in blocked) check(screen(*nodes.toTypedArray()) == null) { nodes }
    check(screen("支付成功", "￥59.90")?.amount == 59.9)
    check(screen("账单详情", "当前状态：交易成功", "交易金额 ￥1234.50")?.amount == 1234.5)
    check(screen("代付成功", "帮付金额 30.00")?.amount == 30.0)
    check(screen("付款成功", "￥", "58.20")?.amount == 58.2)
    for (s in listOf("支付优惠 50元", "帮我付 58元", "支付成功后返 10元", "待付款 39元", "退款成功 30元", "支付验证码 123456")) {
        check(notice(s) == null) { s }
    }
    check(notice("支付成功 ￥38.80")?.amount == 38.8)
    check(notice("您已支付 29.90元")?.amount == 29.9)
    check(parser.parseScreenNodes("com.tencent.mm", listOf("支付成功", "￥58.20", "按住说话")) == null)
    check(parser.parseNotification("com.tencent.mm", "好友", "支付成功 ￥38.80") == null)
    check(parser.parseNotification("other.app", "支付成功", "￥38.80")?.paymentConfirmed == false)
    val record = checkNotNull(screen("付款成功", "￥58.20"))
    check(ParsedAutoLedger.fromJson(record.toJson()).paymentConfirmed)
    check(!ParsedAutoLedger.fromJson(record.toJson().apply { remove("payment_confirmed") }).paymentConfirmed)
    println("AutoLedger regression passed")
}
