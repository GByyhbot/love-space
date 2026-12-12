import 'package:flutter/material.dart';

import '../../core/ui/glass_dialog.dart';
import '../../core/ui/selection_sheet.dart';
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

  Widget _selection<T extends Object>({
    required InputDecoration decoration,
    required Map<T, String> options,
    required T? value,
    required ValueChanged<T> onChanged,
    FormFieldValidator<T>? validator,
  }) {
    return FormField<T>(
      initialValue: options.containsKey(value) ? value : null,
      validator: validator,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      builder: (field) => InkWell(
        onTap: _saving
            ? null
            : () async {
                FocusScope.of(context).unfocus();
                final picked = await showSelectionSheet<T?>(
                  context: context,
                  title: decoration.labelText!,
                  selected: field.value,
                  options: [
                    for (final entry in options.entries)
                      SelectionOption<T?>(value: entry.key, label: entry.value),
                  ],
                );
                if (!field.mounted || picked == null) return;
                field.didChange(picked);
                onChanged(picked);
              },
        child: InputDecorator(
          decoration: decoration.copyWith(
            errorText: field.errorText,
            suffixIcon: const Icon(Icons.expand_more_rounded),
          ),
          child: Text(
            options[field.value] ?? '请选择',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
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
      return _selection<Object>(
        decoration: decoration,
        value: value,
        options: options,
        onChanged: (v) => _values[key] = v,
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
                _selection<String>(
                  decoration: const InputDecoration(labelText: '服务线路'),
                  value: _endpoint ?? '',
                  options: {
                    '': '跟随插件默认线路',
                    for (final entry in config.endpoints.entries)
                      entry.key:
                          (entry.value['name'] ??
                                  entry.value['label'] ??
                                  Uri.tryParse(entry.key)?.host ??
                                  '线路')
                              .toString(),
                  },
                  onChanged: (v) => _endpoint = v.isEmpty ? null : v,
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
