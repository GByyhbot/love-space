/// 自动记账数据模型与控制器（桥接 Android 原生无障碍/通知服务 + 后端三层防重接口）。
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_client.dart' as api;
import 'together_data.dart';
import '../../features/together/together_controller.dart';

const _autoLedgerMethodChannel = MethodChannel('auto_ledger/native');
const _autoLedgerEventChannel = EventChannel('auto_ledger/events');

/// 支付/代付类型中文标签
String payModeLabel(String mode, [String role = '']) {
  final base = switch (mode) {
    'meituan_daifu' => '美团代付',
    'taobao_daifu' => '淘宝帮付',
    'douyin_daifu' => '抖音帮付',
    'other_daifu' => '好友代付',
    _ => '',
  };
  if (base.isEmpty) return '';
  if (role == 'payer') return '$base·帮TA付';
  if (role == 'requester') return '$base·请TA付';
  return base;
}

/// 来源渠道中文标签
String sourceAppLabel(String app) => switch (app) {
      'wechat' => '微信',
      'alipay' => '支付宝',
      'meituan' => '美团',
      'taobao' => '淘宝',
      'douyin' => '抖音',
      'unionpay' => '云闪付',
      'jd' => '京东',
      'pdd' => '拼多多',
      _ => app.isEmpty ? '' : app,
    };

class AutoLedgerItem {
  const AutoLedgerItem({
    required this.id,
    required this.amount,
    required this.category,
    required this.date,
    this.orderNo = '',
    this.merchant = '',
    this.itemName = '',
    this.sourceApp = '',
    this.payMode = 'normal',
    this.daifuRole = '',
    this.content = '',
    this.capturedAt = 0,
    this.captureSource = 'screen',
    this.paymentConfirmed = false,
  });

  final String id;
  final double amount;
  final String category;
  final String date;
  final String orderNo;
  final String merchant;
  final String itemName;
  final String sourceApp;
  final String payMode;
  final String daifuRole;
  final String content;
  final double capturedAt;
  final String captureSource;
  // 历史待处理项没有付款凭证标志，只能由用户确认入账。
  final bool paymentConfirmed;

  bool get isDaifu => payMode.isNotEmpty && payMode != 'normal';

  factory AutoLedgerItem.fromMap(Map<Object?, Object?> m) {
    final cat = (m['category'] ?? '其他').toString();
    return AutoLedgerItem(
      id: (m['id'] ?? '').toString(),
      amount: (m['amount'] as num?)?.toDouble() ??
          double.tryParse('${m['amount'] ?? ''}') ??
          0.0,
      category: ledgerCategories.contains(cat) ? cat : '其他',
      date: (m['date'] ?? '').toString().isNotEmpty
          ? (m['date'] ?? '').toString()
          : todayDateStr(),
      orderNo: (m['order_no'] ?? '').toString(),
      merchant: (m['merchant'] ?? '').toString(),
      itemName: (m['item_name'] ?? '').toString(),
      sourceApp: (m['source_app'] ?? '').toString(),
      payMode: (m['pay_mode'] ?? 'normal').toString(),
      daifuRole: (m['daifu_role'] ?? '').toString(),
      content: (m['content'] ?? '').toString(),
      capturedAt: (m['captured_at'] as num?)?.toDouble() ?? 0,
      paymentConfirmed: m['payment_confirmed'] == true,
      captureSource: (m['capture_source'] ?? 'screen').toString(),
    );
  }
}

class AutoLedgerStatus {
  const AutoLedgerStatus({
    this.supported = false,
    this.enabled = false,
    this.autoCommit = false,
    this.defaultScope = 'personal',
    this.accessibilityEnabled = false,
    this.notificationEnabled = false,
    this.pendingCount = 0,
    this.lastEventPkg = '',
    this.lastEventAt = 0,
    this.lastDiag = '',
  });

  final bool supported;
  final bool enabled;
  final bool autoCommit;
  final String defaultScope; // personal | shared
  final bool accessibilityEnabled;
  final bool notificationEnabled;
  final int pendingCount;
  final String lastEventPkg;
  final double lastEventAt;
  final String lastDiag;

  AutoLedgerStatus copyWith({
    bool? supported,
    bool? enabled,
    bool? autoCommit,
    String? defaultScope,
    bool? accessibilityEnabled,
    bool? notificationEnabled,
    int? pendingCount,
    String? lastEventPkg,
    double? lastEventAt,
    String? lastDiag,
  }) =>
      AutoLedgerStatus(
        supported: supported ?? this.supported,
        enabled: enabled ?? this.enabled,
        autoCommit: autoCommit ?? this.autoCommit,
        defaultScope: defaultScope ?? this.defaultScope,
        accessibilityEnabled: accessibilityEnabled ?? this.accessibilityEnabled,
        notificationEnabled: notificationEnabled ?? this.notificationEnabled,
        pendingCount: pendingCount ?? this.pendingCount,
        lastEventPkg: lastEventPkg ?? this.lastEventPkg,
        lastEventAt: lastEventAt ?? this.lastEventAt,
        lastDiag: lastDiag ?? this.lastDiag,
      );
}

class AutoLedgerState {
  const AutoLedgerState({
    this.status = const AutoLedgerStatus(),
    this.pending = const [],
    this.loading = false,
  });

  final AutoLedgerStatus status;
  final List<AutoLedgerItem> pending;
  final bool loading;

  AutoLedgerState copyWith({
    AutoLedgerStatus? status,
    List<AutoLedgerItem>? pending,
    bool? loading,
  }) =>
      AutoLedgerState(
        status: status ?? this.status,
        pending: pending ?? this.pending,
        loading: loading ?? this.loading,
      );
}

class AutoLedgerCommitResult {
  const AutoLedgerCommitResult({
    this.ok = false,
    this.duplicate = false,
    this.enriched = false,
    this.error,
  });
  final bool ok;
  final bool duplicate;
  final bool enriched;
  final String? error;
}

class AutoLedgerController extends Notifier<AutoLedgerState> {
  StreamSubscription<dynamic>? _eventSub;
  bool _disposed = false;

  @override
  AutoLedgerState build() {
    ref.watch(api.sessionScopeProvider);
    ref.onDispose(() {
      _disposed = true;
      _eventSub?.cancel();
    });
    _listenEvents();
    return const AutoLedgerState();
  }

  void _listenEvents() {
    try {
      _eventSub?.cancel();
      _eventSub = _autoLedgerEventChannel.receiveBroadcastStream().listen(
        (event) {
          if (_disposed || event is! Map) return;
          final item = AutoLedgerItem.fromMap(event);
          if (item.amount <= 0) return;
          if (state.status.enabled && state.status.autoCommit && item.paymentConfirmed) {
            unawaited(commitItem(item));
          } else {
            unawaited(refresh());
          }
        },
        onError: (_) {},
      );
    } catch (_) {
      // 非 Android 或单测无原生通道时静默忽略
    }
  }

  Future<void> refresh() async {
    if (_disposed) return;
    state = state.copyWith(loading: true);
    try {
      final rawStatus =
          await _autoLedgerMethodChannel.invokeMethod<Map>('getStatus');
      final rawPending =
          await _autoLedgerMethodChannel.invokeMethod<List>('getPending');
      if (_disposed) return;
      final status = AutoLedgerStatus(
        supported: true,
        enabled: rawStatus?['enabled'] == true,
        autoCommit: rawStatus?['autoCommit'] == true,
        defaultScope: (rawStatus?['defaultScope'] ?? 'personal').toString(),
        accessibilityEnabled: rawStatus?['accessibilityEnabled'] == true,
        notificationEnabled: rawStatus?['notificationEnabled'] == true,
        pendingCount: (rawStatus?['pendingCount'] as num?)?.toInt() ?? 0,
        lastEventPkg: (rawStatus?['lastEventPkg'] ?? '').toString(),
        lastEventAt: (rawStatus?['lastEventAt'] as num?)?.toDouble() ?? 0,
        lastDiag: (rawStatus?['lastDiag'] ?? '').toString(),
      );
      final pending = [
        for (final e in rawPending ?? const [])
          if (e is Map) AutoLedgerItem.fromMap(e),
      ];
      state = state.copyWith(status: status, pending: pending, loading: false);
      if (status.enabled && status.autoCommit && pending.isNotEmpty) {
        for (final it in pending) {
          if (it.paymentConfirmed) await commitItem(it);
        }
      }
    } on MissingPluginException {
      if (!_disposed) {
        state = state.copyWith(
          status: const AutoLedgerStatus(supported: false),
          pending: const [],
          loading: false,
        );
      }
    } catch (_) {
      if (!_disposed) state = state.copyWith(loading: false);
    }
  }

  Future<void> setConfig(
      {bool? enabled, bool? autoCommit, String? defaultScope}) async {
    try {
      await _autoLedgerMethodChannel.invokeMethod('setConfig', {
        'enabled': ?enabled,
        'autoCommit': ?autoCommit,
        'defaultScope': ?defaultScope,
      });
    } catch (_) {}
    state = state.copyWith(
      status: state.status.copyWith(
        enabled: enabled,
        autoCommit: autoCommit,
        defaultScope: defaultScope,
      ),
    );
    await refresh();
  }

  Future<void> openAccessibilitySettings() async {
    try {
      await _autoLedgerMethodChannel.invokeMethod('openAccessibilitySettings');
    } catch (_) {}
  }

  Future<void> openNotificationListenerSettings() async {
    try {
      await _autoLedgerMethodChannel
          .invokeMethod('openNotificationListenerSettings');
    } catch (_) {}
  }

  Future<void> dismissItem(String id) async {
    try {
      await _autoLedgerMethodChannel.invokeMethod('removePending', {'id': id});
    } catch (_) {}
    if (!_disposed) {
      final next = state.pending.where((e) => e.id != id).toList();
      state = state.copyWith(
        pending: next,
        status: state.status.copyWith(pendingCount: next.length),
      );
    }
  }

  /// 调用后端 POST /api/ledger/auto（含三层订单号/时间窗防重与信息补全）。
  Future<AutoLedgerCommitResult> commitItem(
    AutoLedgerItem item, {
    double? amount,
    String? category,
    String? date,
    String? content,
    String? scope,
  }) async {
    try {
      final dio = await ref.read(api.dioProvider.future);
      final targetScope = scope ?? state.status.defaultScope;
      final r = await dio.post('/api/ledger/auto', data: {
        'amount': amount ?? item.amount,
        'category': category ?? item.category,
        'date': date ?? item.date,
        'content': content ?? item.content,
        'order_no': item.orderNo,
        'merchant': item.merchant,
        'item_name': item.itemName,
        'source_app': item.sourceApp,
        'pay_mode': item.payMode,
        'daifu_role': item.daifuRole,
        'scope': targetScope,
        if (item.capturedAt > 0) 'occurred_at': item.capturedAt,
      });
      final err = api.writeResponseError(r);
      if (err != null) {
        return AutoLedgerCommitResult(ok: false, error: err);
      }
      final data = r.data is Map ? (r.data as Map) : const {};
      final duplicate = data['duplicate'] == true;
      final enriched = data['enriched'] == true;
      if (item.id.isNotEmpty) {
        await dismissItem(item.id);
      }
      await ref.read(togetherControllerProvider.notifier).load();
      return AutoLedgerCommitResult(
        ok: true,
        duplicate: duplicate,
        enriched: enriched,
      );
    } catch (e) {
      return AutoLedgerCommitResult(ok: false, error: api.errorDetail(e));
    }
  }

  /// 解析粘贴的账单/代付文本（优先走后端 /api/ledger/parse，离线兜底走原生解析器）。
  Future<AutoLedgerItem?> parseBillText(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.post('/api/ledger/parse', data: {'text': trimmed});
      if (r.statusCode != null &&
          r.statusCode! >= 200 &&
          r.statusCode! < 300 &&
          r.data is Map &&
          (r.data as Map)['matched'] == true) {
        return AutoLedgerItem.fromMap(r.data as Map);
      }
    } catch (_) {}
    try {
      final raw = await _autoLedgerMethodChannel
          .invokeMethod<Map>('parseText', {'text': trimmed});
      if (raw != null) return AutoLedgerItem.fromMap(raw);
    } catch (_) {}
    return null;
  }
}

final autoLedgerControllerProvider =
    NotifierProvider<AutoLedgerController, AutoLedgerState>(
        AutoLedgerController.new);
