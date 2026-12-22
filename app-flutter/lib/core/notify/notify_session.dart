import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../api/session_keys.dart';
import '../config.dart';

/// 只在服务运行期间持有凭据。禁止输出字段到诊断日志。
final class NotifySession {
  const NotifySession(this.base, this.token, this.myId, this.partner);
  final String base;
  final String token;
  final String myId;
  final String partner;
}

/// 只有主引擎写入身份配置。后台引擎只读已有安全正本，不另存 token。
final class NotifySessionStore {
  NotifySessionStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static final instance = NotifySessionStore();
  static const profileKey = 'notify_profile_v1';
  final FlutterSecureStorage _storage;
  Future<void> _tail = Future<void>.value();
  int _revision = 0;

  static String fingerprint(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  static bool _valid(String? value) =>
      value != null &&
      value.isNotEmpty &&
      !RegExp(r'[\s;\x00-\x1f\x7f]').hasMatch(value);

  // 旧配置只删除，绝不从普通偏好设置导入身份或凭据。
  static Future<void> removeLegacy({
    Future<void> Function(String)? remove,
  }) async {
    for (final key in const [
      'notify_token',
      'notify_base',
      'notify_myid',
      'notify_partner',
    ]) {
      try {
        if (remove != null) {
          await remove(key);
        } else {
          await FlutterForegroundTask.removeData(key: key);
        }
      } catch (_) {
        // 各键独立清理。主引擎和服务每次启动均重试。
      }
    }
  }

  Future<bool> _replace(Future<String?> Function() build) {
    final revision = ++_revision;
    final result = _tail.then((_) async {
      if (revision != _revision) return false;
      try {
        final value = await build();
        if (revision != _revision) return false;
        if (value != null) {
          await _storage.write(key: profileKey, value: value);
          return revision == _revision;
        }
      } catch (_) {
        // 安全存储不可用时禁止回退到明文。
      }
      try {
        await _storage.delete(key: profileKey);
      } catch (_) {}
      return false;
    });
    _tail = result.then<void>((_) {});
    return result;
  }

  Future<void> clear() async {
    await _replace(() async => null);
  }

  Future<bool> bind(String myId, String partner) {
    return _replace(() async {
      final token = await _storage.read(key: SessionKeys.token);
      if (!_valid(token) || myId.trim().isEmpty) return null;
      return jsonEncode({
        'myId': myId,
        'partner': partner.isEmpty ? '对方' : partner,
        'binding': fingerprint(token!),
      });
    });
  }

  Future<NotifySession?> read() async {
    final revision = _revision;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (revision != _revision) return null;
      try {
        final session = await _readOnce();
        return revision == _revision ? session : null;
      } on FormatException {
        return null;
      } catch (_) {
        // 仅在安全存储抛错时短暂重试，缺失、已退出和身份不匹配立即停止。
        if (attempt == 2) return null;
        await Future<void>.delayed(Duration(milliseconds: 200 << attempt));
      }
    }
    return null;
  }

  Future<NotifySession?> _readOnce() async {
    final raw = await _storage.read(key: profileKey);
    if (raw == null) return null;
    final profile = jsonDecode(raw);
    if (profile is! Map) return null;
    final id = profile['myId'];
    final partner = profile['partner'];
    if (id is! String || id.trim().isEmpty || partner is! String) return null;
    final base = await _storage.read(key: SessionKeys.lastRoute);
    if (base == null || !AppConfig.effectiveRoutes.contains(base)) {
      return null;
    }
    final token = await _storage.read(key: SessionKeys.token);
    if (!_valid(token) || profile['binding'] != fingerprint(token!)) {
      return null;
    }
    if (await _storage.read(key: profileKey) != raw) return null;
    return NotifySession(base, token, id, partner);
  }
}
