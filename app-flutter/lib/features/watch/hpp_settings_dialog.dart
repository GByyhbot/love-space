import 'package:flutter/material.dart';

import '../../core/ui/glass_dialog.dart';
import '../../core/watch/hpp_client_engine.dart';
import '../../core/watch/hpp_settings.dart';
import '../../core/watch/watch_models.dart';

class HppSettingsDialog extends StatefulWidget {
  const HppSettingsDialog({
    super.key,
    required this.plugin,
    required this.engine,
    required this.config,
  });
  final HppPlugin plugin;
  final HppClientEngine engine;
  final HppSettings config;

  @override
  State<HppSettingsDialog> createState() => _HppSettingsDialogState();
}

class _HppSettingsDialogState extends State<HppSettingsDialog> {
  final _form = GlobalKey<FormState>();
  late final _values = Map<String, dynamic>.of(widget.config.saved);
  late String? _endpoint =
      widget.config.endpoints.containsKey(widget.config.endpoint)
      ? widget.config.endpoint
      : null;
  bool _saving = false;
  String? _error;

  Future<void> _save({bool reset = false}) async {
    if (_saving || (!reset && !_form.currentState!.validate())) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.engine.savePluginSettings(
        widget.plugin.id,
        widget.config,
        _values,
        _endpoint,
        reset: reset,
      );
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e is HppEngineException ? e.message : '保存失败，请检查设备安全存储后重试';
        });
      }
    }
  }

  Widget _field(HppField field) {
    final key = field.key;
    final value = _values[key] ?? field.initial;
    final decoration = InputDecoration(
      labelText: field.label,
      helperText: field.hint.isEmpty ? null : field.hint,
      helperMaxLines: 3,
    );
    String? validate(Object? v) {
      try {
        field.parse(v);
        return null;
      } on FormatException catch (e) {
        return e.message;
      }
    }

    final options = field.options;
    if (options.isNotEmpty) {
      return DropdownButtonFormField<Object>(
        isExpanded: true,
        initialValue: options.containsKey(value) ? value : null,
        decoration: decoration,
        items: [
          for (final option in options.entries)
            DropdownMenuItem(
              value: option.key,
              child: Text(option.value, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (v) => setState(() => _values[key] = v),
        validator: validate,
      );
    }
    if (field.toggle) {
      _values.putIfAbsent(key, () => value == true);
      return SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: Text(field.label),
        subtitle: field.hint.isEmpty ? null : Text(field.hint),
        value: value == true,
        onChanged: (v) => setState(() => _values[key] = v),
      );
    }
    return TextFormField(
      initialValue: value?.toString() ?? '',
      obscureText: field.secret,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: !field.secret,
      decoration: decoration,
      keyboardType: field.numeric
          ? const TextInputType.numberWithOptions(signed: true, decimal: true)
          : field.type == 'url'
          ? TextInputType.url
          : TextInputType.text,
      validator: validate,
      onChanged: (v) => _values[key] = v,
    );
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    return GlassDialog(
      title: Text('${widget.plugin.name} · 设置'),
      content: SingleChildScrollView(
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '参数保存在本机，运行时会提供给此插件。请仅向可信插件填写密钥。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (config.endpoints.length > 1)
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: _endpoint ?? '',
                  decoration: const InputDecoration(labelText: '服务线路'),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('跟随插件默认线路')),
                    for (final entry in config.endpoints.entries)
                      DropdownMenuItem(
                        value: entry.key,
                        child: Text(
                          (entry.value['name'] ??
                                  entry.value['label'] ??
                                  Uri.tryParse(entry.key)?.host ??
                                  '线路')
                              .toString(),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) => _endpoint = v,
                ),
              for (final field in config.fields)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: _field(field),
                ),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (_saving) const LinearProgressIndicator(),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => _save(reset: true),
          child: const Text('恢复默认'),
        ),
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : () => _save(),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
