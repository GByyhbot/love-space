/// 兼容历史接口把数字序列化成字符串，避免 NaN 和无限值进入计数与时间计算。
num? jsonNumber(Object? value) {
  final number = value is num
      ? value
      : value is String
          ? num.tryParse(value.trim())
          : null;
  return number != null && number.isFinite ? number : null;
}
