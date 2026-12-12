/// Settings declared by an HPP plugin. Only scalar values may cross the form.
class HppField {
  HppField(this.key, this.spec);

  final String key;
  final Map spec;
  String get label =>
      (spec['label'] ?? spec['title'] ?? spec['name'] ?? key).toString();
  String get hint =>
      (spec['description'] ?? spec['placeholder'] ?? '').toString();
  String get type => (spec['type'] ?? '').toString().toLowerCase();
  Object? get initial => spec['default'];
  bool get secret =>
      spec['secret'] == true ||
      spec['sensitive'] == true ||
      RegExp(
        'password|secret|token|api[_.-]?key|cookie|密码|密钥',
        caseSensitive: false,
      ).hasMatch('$type $key $label');
  bool get toggle =>
      initial is bool ||
      const ['boolean', 'bool', 'switch', 'toggle'].contains(type);
  bool get numeric =>
      initial is num ||
      const ['number', 'integer', 'int', 'float'].contains(type);

  Map<Object, String> get options {
    final raw = spec['options'] ?? spec['enum'] ?? spec['choices'];
    final result = <Object, String>{};
    if (raw is List) {
      for (final opt in raw) {
        final value = opt is Map ? opt['value'] ?? opt['id'] : opt;
        if (value is String || value is num || value is bool) {
          result[value] =
              (opt is Map ? opt['label'] ?? opt['name'] ?? value : value)
                  .toString();
        }
      }
    } else if (raw is Map) {
      for (final entry in raw.entries) {
        result[entry.key.toString()] = entry.value.toString();
      }
    }
    return result;
  }

  Object? parse(Object? value) {
    if (value == null || (value is String && value.trim().isEmpty)) {
      if (spec['required'] == true && (initial == null || initial == '')) {
        throw const FormatException('请填写此项');
      }
      return null;
    }
    if (options.isNotEmpty) {
      if (!options.containsKey(value)) throw const FormatException('请重新选择');
      return value;
    }
    if (toggle) {
      if (value is! bool) throw const FormatException('请选择开关状态');
      return value;
    }
    if (numeric) {
      final n = num.tryParse(value.toString().trim());
      if (n == null ||
          !n.isFinite ||
          (const ['int', 'integer'].contains(type) && n is! int)) {
        throw const FormatException('数字格式错误');
      }
      final min = num.tryParse('${spec['min']}');
      final max = num.tryParse('${spec['max']}');
      if (min != null && n < min) throw FormatException('最小值为 $min');
      if (max != null && n > max) throw FormatException('最大值为 $max');
      return n;
    }
    final text = value.toString();
    if (type == 'url') {
      final uri = Uri.tryParse(text.trim());
      if (uri == null ||
          !['https', 'http'].contains(uri.scheme) ||
          uri.host.isEmpty) {
        throw const FormatException('请输入完整的 HTTP 或 HTTPS 地址');
      }
      return text.trim();
    }
    return text;
  }
}

class HppSettings {
  HppSettings(this.identity, this.meta, this.saved, this.endpoint);
  final String identity;
  final Map meta;
  final Map<String, dynamic> saved;
  final String? endpoint;

  late final fields = _fields();
  late final endpoints = <String, Map<String, dynamic>>{
    if (meta['endpoints'] is List)
      for (final row in (meta['endpoints'] as List).whereType<Map>())
        if (row['url'] is String && (row['url'] as String).isNotEmpty)
          row['url'] as String: row.cast<String, dynamic>(),
  };

  List<HppField> _fields() {
    final raw = meta['settings'];
    final result = <String, HppField>{};
    void add(Object? key, Object? spec) {
      if (key is! String ||
          key.isEmpty ||
          spec is! Map ||
          const ['__proto__', 'constructor', 'prototype'].contains(key)) {
        return;
      }
      if (spec['default'] is List ||
          spec['default'] is Map ||
          const ['object', 'array', 'group'].contains(spec['type'])) {
        return;
      }
      result[key] = HppField(key, spec);
    }

    if (raw is List) {
      for (final row in raw.whereType<Map>()) {
        add(row['key'], row);
      }
    } else if (raw is Map) {
      raw.forEach(add);
    }
    return result.values.toList();
  }

  Map<String, dynamic> validated(Map<String, dynamic> input) {
    final result = <String, dynamic>{};
    for (final field in fields) {
      final v = field.parse(input[field.key]);
      if (v != null && v != field.initial) result[field.key] = v;
    }
    return result;
  }
}
