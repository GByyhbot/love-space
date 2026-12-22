part of 'messages_page.dart';

/// 2.7.0 第③项：语音转文字结果 sheet。
/// 状态机：加载中（转圈）→ 成功（全文 SelectableText，可长按复制）→
/// 失败（错误原文 + 「重试」按钮）。已缓存的媒体二跑直接返回（秒开）。
class _AsrTextSheet extends ConsumerStatefulWidget {
  const _AsrTextSheet({required this.mediaId, required this.theme});
  final String mediaId;
  final ThemeData theme;

  @override
  ConsumerState<_AsrTextSheet> createState() => _AsrTextSheetState();
}

class _AsrTextSheetState extends ConsumerState<_AsrTextSheet> {
  String? _text;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final dio = await ref.read(dioProvider.future);
      final r = await dio.post('/api/asr',
          data: {'media_id': widget.mediaId},
          options: Options(receiveTimeout: const Duration(seconds: 45)));
      final data = r.data;
      if (mounted) {
        setState(() {
          _text = (data is Map ? data['text'] : '')?.toString() ?? '';
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = errorDetail(e);
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = widget.theme.colorScheme;
    return AppleSheetContainer(
      icon: Icons.graphic_eq_rounded,
      iconTone: AppleIconTone.blue,
      title: '语音转文字',
      onClose: () => Navigator.of(context).pop(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(
                child: SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(strokeWidth: 2.4)),
              ),
            )
          else if (_error != null) ...[
            Text('语音转文字失败，请稍后重试',
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: cs.error)),
            const SizedBox(height: 4),
            Text(_error!,
                style: widget.theme.textTheme.bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _run,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重试'),
            ),
          ] else ...[
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 320),
              child: SingleChildScrollView(
                child: SelectableText(
                  _text!.isEmpty ? '（未识别到内容）' : _text!,
                  style: widget.theme.textTheme.bodyLarge,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
