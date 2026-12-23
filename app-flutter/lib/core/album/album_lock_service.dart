/// 加密相册锁状态与系统生物识别（指纹/人脸）服务。
///
/// · 密码哈希同步存服务端（共享加密相册一套、个人私密相册每人一套），绝不落明文；
/// · 本机指纹/人脸快捷解锁开关持久化在 SharedPreferences，各设备独立；
/// · 会话解锁态仅驻留内存（[unlockedScopes]），支持一键重新上锁，重启应用自动失效；
/// · Android 端通过原生 MethodChannel(`album_lock/biometric`) 直接调系统 BiometricPrompt。
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart' as api;
import '../api/offline_store.dart' show OfflineStore;
import 'album_data.dart';

const _kBioSharedPrefKey = 'album_lock_bio_shared';
const _kBioPersonalPrefKey = 'album_lock_bio_personal';

class BiometricAvailability {
  const BiometricAvailability({
    this.available = false,
    this.hasFingerprint = false,
    this.hasFace = false,
    this.label = '指纹或人脸',
    this.reason = '',
  });

  final bool available;
  final bool hasFingerprint;
  final bool hasFace;
  final String label;
  final String reason;
}

class BiometricAuthResult {
  const BiometricAuthResult({
    required this.ok,
    this.code = '',
    this.message = '',
  });

  final bool ok;
  final String code;
  final String message;

  bool get wantsPassword => code == 'negative';
  bool get canceled => code == 'canceled';
}

/// 原生生物识别通道抽象（测试可直接 override）。
abstract class AlbumBiometricChannel {
  Future<BiometricAvailability> checkAvailability();
  Future<BiometricAuthResult> authenticate({
    required String title,
    String subtitle = '',
    String negativeButtonText = '使用相册密码',
  });
}

class MethodChannelAlbumBiometric implements AlbumBiometricChannel {
  const MethodChannelAlbumBiometric();

  static const _channel = MethodChannel('album_lock/biometric');

  @override
  Future<BiometricAvailability> checkAvailability() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'checkAvailability',
      );
      if (raw == null) return const BiometricAvailability();
      return BiometricAvailability(
        available: raw['available'] == true,
        hasFingerprint: raw['hasFingerprint'] == true,
        hasFace: raw['hasFace'] == true,
        label: (raw['label'] ?? '指纹或人脸').toString(),
        reason: (raw['reason'] ?? '').toString(),
      );
    } on MissingPluginException {
      return const BiometricAvailability(
        available: false,
        reason: '当前平台暂不支持系统生物识别',
      );
    } catch (_) {
      return const BiometricAvailability(
        available: false,
        reason: '生物识别检测失败',
      );
    }
  }

  @override
  Future<BiometricAuthResult> authenticate({
    required String title,
    String subtitle = '',
    String negativeButtonText = '使用相册密码',
  }) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'authenticate',
        {
          'title': title,
          'subtitle': subtitle,
          'negativeButtonText': negativeButtonText,
        },
      );
      if (raw == null) {
        return const BiometricAuthResult(
          ok: false,
          code: 'error',
          message: '生物识别未返回结果',
        );
      }
      return BiometricAuthResult(
        ok: raw['ok'] == true,
        code: (raw['code'] ?? '').toString(),
        message: (raw['message'] ?? '').toString(),
      );
    } on MissingPluginException {
      return const BiometricAuthResult(
        ok: false,
        code: 'unsupported',
        message: '当前平台暂不支持系统生物识别，请使用相册密码',
      );
    } catch (e) {
      return BiometricAuthResult(
        ok: false,
        code: 'error',
        message: e.toString(),
      );
    }
  }
}

final albumBiometricChannelProvider = Provider<AlbumBiometricChannel>(
  (ref) => const MethodChannelAlbumBiometric(),
);

class AlbumLockState {
  const AlbumLockState({
    this.loaded = false,
    this.sharedConfigured = false,
    this.personalConfigured = false,
    this.biometricSharedEnabled = false,
    this.biometricPersonalEnabled = false,
    this.unlockedScopes = const {},
    this.availability = const BiometricAvailability(),
  });

  final bool loaded;
  final bool sharedConfigured;
  final bool personalConfigured;
  final bool biometricSharedEnabled;
  final bool biometricPersonalEnabled;
  final Set<AlbumLockMode> unlockedScopes;
  final BiometricAvailability availability;

  bool isConfigured(AlbumLockMode mode) => switch (mode) {
        AlbumLockMode.shared => sharedConfigured,
        AlbumLockMode.personal => personalConfigured,
        AlbumLockMode.none => true,
      };

  bool isUnlocked(AlbumLockMode mode) =>
      !mode.isLocked || unlockedScopes.contains(mode);

  bool isBiometricEnabled(AlbumLockMode mode) => switch (mode) {
        AlbumLockMode.shared =>
            availability.available && biometricSharedEnabled,
        AlbumLockMode.personal =>
            availability.available && biometricPersonalEnabled,
        AlbumLockMode.none => false,
      };

  AlbumLockState copyWith({
    bool? loaded,
    bool? sharedConfigured,
    bool? personalConfigured,
    bool? biometricSharedEnabled,
    bool? biometricPersonalEnabled,
    Set<AlbumLockMode>? unlockedScopes,
    BiometricAvailability? availability,
  }) =>
      AlbumLockState(
        loaded: loaded ?? this.loaded,
        sharedConfigured: sharedConfigured ?? this.sharedConfigured,
        personalConfigured: personalConfigured ?? this.personalConfigured,
        biometricSharedEnabled:
            biometricSharedEnabled ?? this.biometricSharedEnabled,
        biometricPersonalEnabled:
            biometricPersonalEnabled ?? this.biometricPersonalEnabled,
        unlockedScopes: unlockedScopes ?? this.unlockedScopes,
        availability: availability ?? this.availability,
      );
}

class AlbumLockController extends Notifier<AlbumLockState> {
  bool _disposed = false;

  int _epoch = 0;
  int _refreshSeq = 0;
  int _biometricSeq = 0;
  String? _bioOwner;

  // 旧设备级开关不包含所有者，升级后须用相册密码重新开启。
  String? _preferenceKey(AlbumLockMode scope) {
    final owner = api.offlineStore.owner;
    if (owner == null || owner.isEmpty || !scope.isLocked) return null;
    final prefix = scope == AlbumLockMode.shared
        ? _kBioSharedPrefKey
        : _kBioPersonalPrefKey;
    return '${prefix}_${OfflineStore.hash(owner)}';
  }

  @override
  AlbumLockState build() {
    ref.watch(api.sessionScopeProvider);
    ++_epoch;
    _bioOwner = null;
    _disposed = false;
    // 系统验证面板可能只触发 inactive。等应用真正不可见再撤销解锁和在途验证。
    final lifecycle = AppLifecycleListener(onHide: lockAll);
    ref.onDispose(lifecycle.dispose);
    ref.onDispose(() => _disposed = true);
    return const AlbumLockState();
  }

  /// 刷新服务端密码配置态 + 本机生物识别可用性与开关。
  Future<void> refreshStatus() async {
    final epoch = _epoch;
    final seq = ++_refreshSeq;
    var sharedConfigured = state.sharedConfigured;
    var personalConfigured = state.personalConfigured;
    var bioShared = false;
    var bioPersonal = false;
    final sharedKey = _preferenceKey(AlbumLockMode.shared);
    final personalKey = _preferenceKey(AlbumLockMode.personal);
    var avail = state.availability;

    try {
      final prefs = await SharedPreferences.getInstance();
      bioShared = sharedKey != null && prefs.getBool(sharedKey) == true;
      bioPersonal = personalKey != null && prefs.getBool(personalKey) == true;
    } catch (_) {}

    try {
      avail = await ref.read(albumBiometricChannelProvider).checkAvailability();
    } catch (_) {}

    try {
      final dio = await ref.read(api.dioProvider.future);
      final r = await dio.get('/api/album-lock/status');
      if (r.statusCode == 200 && r.data is Map) {
        final m = r.data as Map;
        sharedConfigured = m['shared_configured'] == true;
        personalConfigured = m['personal_configured'] == true;
      }
    } catch (_) {}

    if (_disposed || epoch != _epoch || seq != _refreshSeq ||
        sharedKey != _preferenceKey(AlbumLockMode.shared)) {
      return;
    }
    _bioOwner = api.offlineStore.owner;
    state = state.copyWith(
      loaded: true,
      sharedConfigured: sharedConfigured,
      personalConfigured: personalConfigured,
      biometricSharedEnabled: bioShared,
      biometricPersonalEnabled: bioPersonal,
      availability: avail,
    );
  }

  /// 设置或修改对应作用域密码。返回 null=成功，否则为错误文案。
  Future<String?> setPassword(
    AlbumLockMode scope, {
    required String password,
    String? oldPassword,
  }) async {
    if (!scope.isLocked) return '无效的加密类型';
    final epoch = _epoch;
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (_disposed || epoch != _epoch) return '验证已失效，请重试';
      final r = await dio.post('/api/album-lock/password', data: {
        'scope': scope.wire,
        'password': password,
        if (oldPassword != null && oldPassword.isNotEmpty)
          'old_password': oldPassword,
      });
      if (_disposed || epoch != _epoch) return '验证已失效，请重试';
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '设置失败，请重试';
      }
      final m = r.data;
      final field = scope == AlbumLockMode.shared
          ? 'shared_configured'
          : 'personal_configured';
      if (r.statusCode != 200 || m is! Map || m['ok'] != true ||
          m[field] != true || r.extra['offline'] == true) {
        return '未收到有效的密码设置回执，请刷新后核对';
      }
      ++_refreshSeq;
      state = state.copyWith(
        loaded: true,
        sharedConfigured: m['shared_configured'] == true || state.sharedConfigured,
        personalConfigured: m['personal_configured'] == true || state.personalConfigured,
        unlockedScopes: {...state.unlockedScopes, scope},
      );
      return null;
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  /// 校验密码，成功则标记该作用域在本次会话已解锁。返回 null=通过，否则错误文案。
  Future<String?> verifyPassword(AlbumLockMode scope, String password) async {
    if (!scope.isLocked) return null;
    final epoch = _epoch;
    try {
      final dio = await ref.read(api.dioProvider.future);
      if (_disposed || epoch != _epoch) return '验证已失效，请重试';
      final r = await dio.post('/api/album-lock/verify', data: {
        'scope': scope.wire,
        'password': password,
      });
      if (_disposed || epoch != _epoch) return '验证已失效，请重试';
      if ((r.statusCode ?? 500) >= 400) {
        final d = r.data;
        if (d is Map && d['detail'] != null) return d['detail'].toString();
        return '验证失败，请重试';
      }
      final m = r.data is Map ? r.data as Map : const {};
      if (r.statusCode == 200 && m['ok'] == true && r.extra['offline'] != true) {
        if (!_disposed) {
          state = state.copyWith(
            unlockedScopes: {...state.unlockedScopes, scope},
          );
        }
        return null;
      }
      return (m['detail'] ?? '密码不正确').toString();
    } catch (e) {
      return api.errorDetail(e);
    }
  }

  /// 调起系统指纹/人脸验证，通过则标记该作用域已解锁。
  Future<BiometricAuthResult> authenticateBiometric(
    AlbumLockMode scope, {
    String? albumTitle,
  }) async {
    if (_disposed || _bioOwner != api.offlineStore.owner || !state.isConfigured(scope) ||
        !state.isBiometricEnabled(scope) || _preferenceKey(scope) == null) {
      return const BiometricAuthResult(ok: false, code: 'negative');
    }
    final epoch = _epoch;
    final seq = ++_biometricSeq;
    final key = _preferenceKey(scope);
    final res = await ref.read(albumBiometricChannelProvider).authenticate(
          title: albumTitle != null && albumTitle.isNotEmpty
              ? '解锁「$albumTitle」'
              : '解锁${scope.scopeTitle}',
          subtitle: '使用系统${state.availability.label}验证身份',
          negativeButtonText: '使用相册密码',
        );
    if (_disposed || epoch != _epoch || seq != _biometricSeq ||
        key != _preferenceKey(scope) || !state.isBiometricEnabled(scope)) {
      return const BiometricAuthResult(ok: false, code: 'canceled');
    }
    if (res.ok && scope.isLocked) {
      state = state.copyWith(
        unlockedScopes: {...state.unlockedScopes, scope},
      );
    }
    return res;
  }

  /// 开关本机系统生物识别快捷解锁（按作用域独立保存）。
  Future<bool> setBiometricEnabled(AlbumLockMode scope, bool enabled) async {
    final key = _preferenceKey(scope);
    if (_disposed || key == null) return false;
    final epoch = _epoch;
    final seq = ++_biometricSeq;
    bool current() => !_disposed && epoch == _epoch &&
        seq == _biometricSeq && key == _preferenceKey(scope);
    try {
      if (enabled) {
        if (!state.isUnlocked(scope) || !state.isConfigured(scope) ||
            !state.availability.available) {
          return false;
        }
        final result = await ref.read(albumBiometricChannelProvider).authenticate(
          title: '开启${scope.scopeTitle}快捷解锁',
          subtitle: '使用系统${state.availability.label}验证身份',
          negativeButtonText: '取消',
        );
        if (!current() || !result.ok) return false;
      }
      final prefs = await SharedPreferences.getInstance();
      if (!current()) return false;
      ++_refreshSeq;
      if (!await prefs.setBool(key, enabled) || !current()) return false;
      ++_refreshSeq;
      _bioOwner = api.offlineStore.owner;
      state = state.copyWith(
        biometricSharedEnabled: scope == AlbumLockMode.shared
            ? enabled : state.biometricSharedEnabled,
        biometricPersonalEnabled: scope == AlbumLockMode.personal
            ? enabled : state.biometricPersonalEnabled,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 手动立即上锁某个作用域（退出加密相册后再次进入需重新验证）。
  void lockScope(AlbumLockMode scope) {
    ++_epoch;
    if (_disposed || !state.unlockedScopes.contains(scope)) return;
    final next = {...state.unlockedScopes}..remove(scope);
    state = state.copyWith(unlockedScopes: next);
  }

  /// 全部加密相册重新上锁。
  void lockAll() {
    ++_epoch;
    if (_disposed || state.unlockedScopes.isEmpty) return;
    state = state.copyWith(unlockedScopes: const {});
  }
}

final albumLockProvider = NotifierProvider<AlbumLockController, AlbumLockState>(
  AlbumLockController.new,
);
