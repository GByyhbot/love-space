import 'dart:async';

/// 同一轮事件共享刷新。请求发出后到达的变化由下一轮读取，不能用旧响应确认。
class RefreshBatch {
  RefreshBatch(this._refresh);

  final Future<void> Function() _refresh;
  Completer<void>? _pending;
  bool _running = false;

  Future<void> request() {
    final pending = _pending;
    if (pending != null) return pending.future;
    final batch = _pending = Completer<void>();
    if (!_running) scheduleMicrotask(() => _run(batch));
    return batch.future;
  }

  /// 会话退出或页面释放时，取消尚未开始的刷新。在途响应由调用方检查会话。
  void clear() {
    _pending?.complete();
    _pending = null;
  }

  Future<void> _run(Completer<void> batch) async {
    if (!identical(_pending, batch)) return;
    _pending = null;
    _running = true;
    try {
      await _refresh();
      batch.complete();
    } catch (error, stack) {
      batch.completeError(error, stack);
    } finally {
      _running = false;
      final next = _pending;
      if (next != null) scheduleMicrotask(() => _run(next));
    }
  }
}
