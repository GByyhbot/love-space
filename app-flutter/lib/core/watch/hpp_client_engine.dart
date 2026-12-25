/// 手机本地 HGhub HPP 1.0 引擎（通过 MethodChannel `watch_hpp/native` 调 Android WebView + 系统网络栈，
/// 自动使用手机当前 VPN / 系统代理，无需任何额外代理配置）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config.dart';
import 'hpp_settings.dart';
import 'watch_models.dart';

const String kDefaultHppSubId = 'hghub-official';
const String kDefaultHppSubName = 'HGhub-Plugin';
const String kDefaultHppSubUrl =
    'https://raw.githubusercontent.com/poisonhs/HGhub-Plugin/main/manifest/manifest.json';

const String _kConfigPrefKey = 'watch_hpp_config_v1';
const int kDefaultHppCoverCacheMaxEntries = 80;
const int kDefaultHppCoverCacheMaxBytes = 16 * 1024 * 1024;
const String _kDefaultUa =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';
final RegExp _kPluginIdRe = RegExp(r'^[a-zA-Z0-9._-]{1,80}$');

class HppEngineException implements Exception {
  const HppEngineException(this.message, {this.code = 'UPSTREAM_ERROR'});
  final String message;
  final String code;

  @override
  String toString() => message;
}

abstract class HppNativeBridge {
  Future<void> clearCookies(String subscriptionId, String pluginId);
  Future<String> httpGetText(String url, {Map<String, String>? headers});
  Future<Uint8List> fetchBytes(
    String url, {
    Map<String, String>? headers,
    Map<String, dynamic>? transform,
  });
  Future<Map<String, dynamic>> meta(
    String code, {
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
  });
  Future<Map<String, dynamic>> invoke({
    required String pluginId,
    required String subscriptionId,
    required String code,
    required String method,
    Map<String, dynamic>? params,
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
    int timeoutMs = 35000,
  });
}

class MethodChannelHppNativeBridge implements HppNativeBridge {
  const MethodChannelHppNativeBridge();
  static const MethodChannel _channel = MethodChannel('watch_hpp/native');

  @override
  Future<void> clearCookies(String subscriptionId, String pluginId) async {
    await _channel.invokeMethod<void>('clearCookies', {
      'subscriptionId': subscriptionId,
      'pluginId': pluginId,
    });
  }

  @override
  Future<String> httpGetText(String url, {Map<String, String>? headers}) async {
    try {
      final res = await _channel.invokeMethod<String>('httpGetText', {
        'url': url,
        if (headers != null && headers.isNotEmpty) 'headers': headers,
      });
      return res ?? '';
    } on PlatformException catch (e) {
      throw HppEngineException(e.message ?? '网络请求失败', code: e.code);
    } on MissingPluginException {
      throw const HppEngineException('当前平台暂不支持本地插件引擎', code: 'UNSUPPORTED');
    }
  }

  @override
  Future<Uint8List> fetchBytes(
    String url, {
    Map<String, String>? headers,
    Map<String, dynamic>? transform,
  }) async {
    try {
      final res = await _channel.invokeMethod<Uint8List>('fetchBytes', {
        'url': url,
        if (headers != null && headers.isNotEmpty) 'headers': headers,
        'transform': ?transform,
      });
      return res ?? Uint8List(0);
    } on PlatformException catch (e) {
      throw HppEngineException(e.message ?? '资源加载失败', code: e.code);
    } on MissingPluginException {
      throw const HppEngineException('当前平台暂不支持本地资源解密', code: 'UNSUPPORTED');
    }
  }

  @override
  Future<Map<String, dynamic>> meta(
    String code, {
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
  }) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('meta', {
        'code': code,
        'settings': ?settings,
        'endpoint': ?endpoint,
      });
      return _asMap(raw);
    } on PlatformException catch (e) {
      throw HppEngineException(e.message ?? '插件解析失败', code: e.code);
    } on MissingPluginException {
      throw const HppEngineException('当前平台暂不支持本地插件解析', code: 'UNSUPPORTED');
    }
  }

  @override
  Future<Map<String, dynamic>> invoke({
    required String pluginId,
    required String subscriptionId,
    required String code,
    required String method,
    Map<String, dynamic>? params,
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
    int timeoutMs = 35000,
  }) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('invoke', {
        'pluginId': pluginId,
        'subscriptionId': subscriptionId,
        'code': code,
        'method': method,
        'params': ?params,
        'settings': ?settings,
        'endpoint': ?endpoint,
        'timeoutMs': timeoutMs,
      });
      return _asMap(raw);
    } on PlatformException catch (e) {
      throw HppEngineException(e.message ?? '插件执行失败', code: e.code);
    } on MissingPluginException {
      throw const HppEngineException('当前平台暂不支持本地插件执行', code: 'UNSUPPORTED');
    }
  }

  Map<String, dynamic> _asMap(dynamic raw) {
    final norm = _deepJson(raw);
    if (norm is Map<String, dynamic>) return norm;
    return <String, dynamic>{};
  }
}

dynamic _deepJson(dynamic v) {
  if (v is Map) {
    final out = <String, dynamic>{};
    for (final e in v.entries) {
      out[e.key.toString()] = _deepJson(e.value);
    }
    return out;
  }
  if (v is List) {
    return v.map(_deepJson).toList();
  }
  return v;
}

final hppNativeBridgeProvider = Provider<HppNativeBridge>(
  (_) => const MethodChannelHppNativeBridge(),
);

final hppPluginsDirProvider = Provider<Future<Directory> Function()>(
  (_) => () async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}${Platform.pathSeparator}watch-plugins');
  },
);

class HppClientEngine {
  HppClientEngine(
    this._bridge, [
    Future<Directory> Function()? dirResolver,
    int maxCoverEntries = kDefaultHppCoverCacheMaxEntries,
    int maxCoverBytes = kDefaultHppCoverCacheMaxBytes,
  ])  : _dirResolver = dirResolver,
        _maxCoverEntries = maxCoverEntries,
        _maxCoverBytes = maxCoverBytes;

  final HppNativeBridge _bridge;
  final Future<Directory> Function()? _dirResolver;
  final int _maxCoverEntries;
  final int _maxCoverBytes;
  final Map<String, Uint8List> _coverCache = <String, Uint8List>{};
  int _coverCacheBytes = 0;
  final Map<String, WatchSourceHealth> _health = <String, WatchSourceHealth>{};
  Future<Map<String, dynamic>>? _inFlightSync;

  @visibleForTesting
  int get coverCacheLength => _coverCache.length;

  @visibleForTesting
  int get coverCacheBytes => _coverCacheBytes;

  void _clearCoverCache() {
    _coverCache.clear();
    _coverCacheBytes = 0;
  }

  static const _vault = FlutterSecureStorage();
  final _codeCache = <String, String>{};

  String _identity(Map info) => 'hpp_${sha256.convert(utf8.encode(jsonEncode([
        info['sub_id'] ?? kDefaultHppSubId, info['id'],
      ])))}';

  Future<HppSettings> _settingsFor(Map info) async {
    final meta = info['meta'] is Map ? info['meta'] as Map : const {};
    final key = _identity(info);
    final configured = meta['settings'] != null || (meta['endpoints'] is List && meta['endpoints'].length > 1);
    final raw = configured ? await _vault.read(key: key) : null;
    final data = raw == null ? const {} : jsonDecode(raw) as Map;
    final values = data['values'] ?? info['user_settings'];
    return HppSettings(key, meta, values is Map ? Map<String, dynamic>.from(values) : {}, data['endpoint'] as String?);
  }

  Future<HppSettings> pluginSettings(String id) async {
    final cfg = await _loadRawConfig();
    final info = cfg['plugins'][id];
    if (info is! Map) throw const HppEngineException('插件已移除', code: 'NOT_FOUND');
    return _settingsFor(info);
  }

  Future<void> clearPluginCookies(String id) async {
    final cfg = await _loadRawConfig();
    final info = cfg['plugins'][id];
    if (info is! Map) throw const HppEngineException('插件已移除', code: 'NOT_FOUND');
    await _bridge.clearCookies((info['sub_id'] ?? kDefaultHppSubId).toString(), id);
    _clearCoverCache();
  }

  Future<void> savePluginSettings(String id, HppSettings original, Map<String, dynamic> input,
      String? endpoint, {bool reset = false}) async {
    final cfg = await _loadRawConfig();
    final info = cfg['plugins'][id];
    if (info is! Map || _identity(info) != original.identity || jsonEncode(info['meta']) != jsonEncode(original.meta)) {
      throw const HppEngineException('插件已更新，请重新打开设置', code: 'CONFLICT');
    }
    final values = reset ? const <String, dynamic>{} : original.validated(input);
    final selected = !reset && original.endpoints.containsKey(endpoint) ? endpoint : null;
    await _vault.write(key: original.identity, value: jsonEncode({'values': values, 'endpoint': selected}));
    if (info['user_settings'] is Map && (info['user_settings'] as Map).isNotEmpty) {
      info['user_settings'] = <String, dynamic>{};
      await _saveRawConfig(cfg);
    }
    _health.remove(id);
    _clearCoverCache();
  }

  /// 登出/换号清理：清除全部插件 Cookie、敏感设置、订阅目录与内存缓存。
  Future<void> clearAllForLogout({FlutterSecureStorage? vault}) async {
    final store = vault ?? _vault;
    try {
      final cfg = await _loadRawConfig();
      final plugins = cfg['plugins'];
      if (plugins is Map) {
        for (final entry in plugins.entries) {
          final info = entry.value;
          if (info is! Map) continue;
          final pluginId = (info['id'] ?? entry.key).toString();
          final subId = (info['sub_id'] ?? kDefaultHppSubId).toString();
          try {
            await _bridge.clearCookies(subId, pluginId);
          } catch (_) {}
          try {
            await store.delete(key: _identity(info));
          } catch (_) {}
        }
      }
    } catch (_) {}
    try {
      final all = await store.readAll();
      for (final key in all.keys) {
        if (key.startsWith('hpp_')) {
          await store.delete(key: key);
        }
      }
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kConfigPrefKey);
    } catch (_) {}
    _clearCoverCache();
    _health.clear();
    _codeCache.clear();
  }

  Future<Directory> _pluginsDir() async {
    final dir = _dirResolver != null
        ? await _dirResolver()
        : Directory('${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}watch-plugins');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<File> _pluginFile(String pluginId) async {
    if (!_kPluginIdRe.hasMatch(pluginId) || pluginId.contains('..')) {
      throw const HppEngineException('插件 ID 不合法', code: 'INVALID_ARGUMENT');
    }
    final dir = await _pluginsDir();
    return File('${dir.path}${Platform.pathSeparator}$pluginId.js');
  }

  Future<Map<String, dynamic>> _loadRawConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final rawStr = prefs.getString(_kConfigPrefKey);
    Map<String, dynamic> cfg = {};
    if (rawStr != null && rawStr.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawStr);
        if (decoded is Map) cfg = _deepJson(decoded) as Map<String, dynamic>;
      } catch (_) {}
    }
    final subs = ((cfg['subscriptions'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => e.cast<String, dynamic>())
        .toList();
    if (!subs.any((s) => s['id'] == kDefaultHppSubId)) {
      subs.insert(0, {
        'id': kDefaultHppSubId,
        'name': kDefaultHppSubName,
        'url': kDefaultHppSubUrl,
        'updated_at': 0,
        'error': '',
      });
    }
    final plugins = (cfg['plugins'] is Map)
        ? (cfg['plugins'] as Map).cast<String, dynamic>()
        : <String, dynamic>{};
    return {
      'subscriptions': subs,
      'plugins': plugins,
    };
  }

  Future<void> _saveRawConfig(Map<String, dynamic> cfg) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kConfigPrefKey, jsonEncode(cfg));
  }

  Future<({List<HppSubscription> subscriptions, List<HppPlugin> plugins})> getCatalog() async {
    final cfg = await _loadRawConfig();
    final subs = (cfg['subscriptions'] as List)
        .whereType<Map<String, dynamic>>()
        .map(HppSubscription.fromJson)
        .toList();
    final rawPlugins = cfg['plugins'] as Map<String, dynamic>;
    final plugins = <HppPlugin>[];
    for (final e in rawPlugins.entries) {
      if (e.value is! Map) continue;
      final p = Map<String, dynamic>.from(e.value as Map);
      final pid = (p['id'] ?? e.key).toString();
      p['id'] = pid;
      final h = _health[pid];
      plugins.add(HppPlugin.fromJson({
        ...p,
        if (h != null) 'health': {'ok': h.ok, 'error': h.error, 'at': h.at, 'ms': h.ms},
      }));
    }
    plugins.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return (subscriptions: subs, plugins: plugins);
  }

  Future<void> ensureSyncedIfEmpty() async {
    final cat = await getCatalog();
    if (cat.plugins.isEmpty && cat.subscriptions.isNotEmpty) {
      await syncSubscriptions();
    }
  }

  Future<Map<String, dynamic>> syncSubscriptions({String subId = ''}) async {
    if (_inFlightSync != null) {
      return _inFlightSync!;
    }
    final fut = _doSyncSubscriptions(subId: subId);
    _inFlightSync = fut;
    try {
      return await fut;
    } finally {
      if (identical(_inFlightSync, fut)) _inFlightSync = null;
    }
  }

  Future<Map<String, dynamic>> _doSyncSubscriptions({String subId = ''}) async {
    final cfg = await _loadRawConfig();
    final subs = (cfg['subscriptions'] as List)
        .whereType<Map<String, dynamic>>()
        .map((s) => Map<String, dynamic>.from(s))
        .toList();
    final targets = subs.where((s) => subId.isEmpty || s['id'] == subId).toList();
    if (targets.isEmpty) {
      throw const HppEngineException('找不到对应的订阅源', code: 'NOT_FOUND');
    }

    final pluginsMap = Map<String, dynamic>.from(cfg['plugins'] as Map<String, dynamic>);
    var syncedCount = 0;
    final errors = <String>[];

    for (final sub in targets) {
      final subUrl = (sub['url'] ?? '').toString().trim();
      try {
        _checkPluginDownload(subUrl);
        final text = await _bridge.httpGetText(subUrl, headers: const {
          'Accept': 'application/json, text/javascript, */*',
        });
        final isSingleJs = subUrl.toLowerCase().endsWith('.js') || !text.trimLeft().startsWith('{');
        final entries = <Map<String, String>>[];
        if (isSingleJs) {
          entries.add({'url': subUrl, 'id': '', 'name': (sub['name'] ?? '').toString()});
        } else {
          final manifest = jsonDecode(text);
          if (manifest is Map) {
            if ((manifest['name'] ?? '').toString().isNotEmpty) {
              sub['name'] = manifest['name'].toString();
            }
            final baseUri = Uri.parse(subUrl);
            for (final item in (manifest['plugins'] as List?) ?? const []) {
              if (item is Map && (item['url'] ?? '').toString().trim().isNotEmpty) {
                final resolved = baseUri.resolve(item['url'].toString().trim()).toString();
                entries.add({
                  'id': (item['id'] ?? '').toString().trim(),
                  'name': (item['name'] ?? '').toString().trim(),
                  'version': (item['version'] ?? '').toString().trim(),
                  'description': (item['description'] ?? '').toString().trim(),
                  'url': resolved,
                });
              }
            }
          }
        }

        final subErrs = <String>[];
        var okCnt = 0;
        const chunkSize = 5;
        for (var i = 0; i < entries.length; i += chunkSize) {
          final slice = entries.sublist(i, (i + chunkSize).clamp(0, entries.length));
          await Future.wait(slice.map((entry) async {
            try {
              final pid = await _installOnePlugin(entry, sub['id'].toString(), pluginsMap);
              if (pid.isNotEmpty) okCnt++;
            } catch (e) {
              subErrs.add(e.toString());
            }
          }));
        }
        syncedCount += okCnt;
        sub['updated_at'] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        sub['error'] = subErrs.take(3).join('; ');
        if (subErrs.isNotEmpty && okCnt == 0) {
          errors.addAll(subErrs.take(3));
        }
      } catch (e) {
        sub['error'] = e.toString();
        errors.add('${sub['name'] ?? subUrl}: $e');
      }
    }

    // Re-read latest config to preserve user switches toggled during sync
    final latest = await _loadRawConfig();
    final latestPlugins = Map<String, dynamic>.from(latest['plugins'] as Map<String, dynamic>);
    final mergedPlugins = <String, dynamic>{...latestPlugins, ...pluginsMap};
    for (final entry in latestPlugins.entries) {
      if (mergedPlugins[entry.key] is Map && entry.value is Map) {
        final oldMap = entry.value as Map;
        if (oldMap.containsKey('enabled')) {
          (mergedPlugins[entry.key] as Map)['enabled'] = oldMap['enabled'];
        }
      }
    }
    final byId = {for (final s in subs) s['id']: s};
    final updatedSubs = [
      for (final s in (latest['subscriptions'] as List).whereType<Map<String, dynamic>>())
        byId[s['id']] ?? s,
    ];
    await _saveRawConfig({'subscriptions': updatedSubs, 'plugins': mergedPlugins});
    return {
      'ok': errors.isEmpty || syncedCount > 0,
      'synced': syncedCount,
      'total_plugins': mergedPlugins.length,
      'errors': errors,
    };
  }

  Future<String> _installOnePlugin(
    Map<String, String> entry,
    String subId,
    Map<String, dynamic> pluginsMap,
  ) async {
    final u = entry['url'] ?? '';
    _checkPluginDownload(u);
    final code = await _bridge.httpGetText(u);
    final parsed = await _bridge.meta(code);
    final meta = (parsed['meta'] is Map) ? (parsed['meta'] as Map).cast<String, dynamic>() : const {};
    final pid = (meta['id'] ?? entry['id'] ?? '').toString().trim();
    if (!_kPluginIdRe.hasMatch(pid)) {
      throw HppEngineException('插件 ID 非法: $pid', code: 'INVALID_ARGUMENT');
    }
    final declared = entry['id'] ?? '';
    if (declared.isNotEmpty && declared != pid) {
      throw HppEngineException('清单与插件 ID 不一致: $pid', code: 'INVALID_ARGUMENT');
    }
    final prev = pluginsMap[pid] is Map ? (pluginsMap[pid] as Map).cast<String, dynamic>() : const {};
    if (prev.isNotEmpty && (prev['sub_id'] ?? kDefaultHppSubId) != subId) {
      throw HppEngineException('其他订阅已安装此插件: $pid', code: 'CONFLICT');
    }
    final file = await _pluginFile(pid);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(code, flush: true);
    await temp.rename(file.path);
    final defHeaders = meta['defaultHeaders'] is Map ? meta['defaultHeaders'] : const {};
    pluginsMap[pid] = {
      'id': pid,
      'code_hash': sha256.convert(utf8.encode(code)).toString(),
      'name': (meta['name'] ?? entry['name'] ?? pid).toString(),
      'version': (meta['version'] ?? entry['version'] ?? '1.0.0').toString(),
      'description': (meta['description'] ?? entry['description'] ?? '').toString(),
      'url': u,
      'sub_id': subId,
      'enabled': prev['enabled'] != false,
      'mature': meta['mature'] == true,
      'caps': ((parsed['caps'] as List?) ?? const []).map((e) => e.toString()).toList(),
      'default_headers': defHeaders,
      'meta': {
        'defaultHeaders': defHeaders,
        'endpoints': meta['endpoints'] is List ? meta['endpoints'] : const [],
        'settings': meta['settings'],
      },
      'user_settings': prev['user_settings'] is Map ? prev['user_settings'] : const {},
      'updated_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    };
    return pid;
  }

  void _checkPluginDownload(String address) {
    final uri = Uri.tryParse(address);
    if (uri == null || !AppConfig.allowsApiUri(uri, matchPort: false)) {
      throw const HppEngineException('外部插件和订阅需要 HTTPS 地址', code: 'INVALID_ARGUMENT');
    }
  }

  Future<void> addSubscription(String rawUrl, {String name = ''}) async {
    final url = rawUrl.trim();
    _checkPluginDownload(url);
    final uri = Uri.parse(url);
    final cfg = await _loadRawConfig();
    final subs = (cfg['subscriptions'] as List)
        .whereType<Map<String, dynamic>>()
        .map((s) => Map<String, dynamic>.from(s))
        .toList();
    var target = subs.where((s) => s['url'] == url).firstOrNull;
    if (target == null) {
      final sid = 'sub-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
      target = {
        'id': sid,
        'name': name.trim().isNotEmpty ? name.trim() : uri.host,
        'url': url,
        'updated_at': 0,
        'error': '',
      };
      subs.add(target);
      await _saveRawConfig({'subscriptions': subs, 'plugins': cfg['plugins']});
    }
    await syncSubscriptions(subId: target['id'].toString());
  }

  Future<void> removeSubscription(String subId) async {
    if (subId == kDefaultHppSubId) {
      throw const HppEngineException('默认 HGhub-Plugin 订阅源不可删除', code: 'INVALID_ARGUMENT');
    }
    final cfg = await _loadRawConfig();
    final subs = (cfg['subscriptions'] as List)
        .whereType<Map<String, dynamic>>()
        .where((s) => s['id'] != subId)
        .toList();
    final plugins = Map<String, dynamic>.from(cfg['plugins'] as Map<String, dynamic>);
    final toRemove = <String>[];
    plugins.forEach((pid, val) {
      if (val is Map && val['sub_id'] == subId) toRemove.add(pid);
    });
    for (final pid in toRemove) {
      final removed = plugins.remove(pid);
      if (removed is Map) {
        final identity = _identity(removed);
        await _bridge.clearCookies(subId, pid);
        await _vault.delete(key: identity);
        _codeCache.removeWhere((key, _) => key.startsWith('$identity:'));
      }
      try {
        final f = await _pluginFile(pid);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    await _saveRawConfig({'subscriptions': subs, 'plugins': plugins});
  }

  Future<void> setPluginEnabled(String pluginId, bool enabled) async {
    final cfg = await _loadRawConfig();
    final plugins = Map<String, dynamic>.from(cfg['plugins'] as Map<String, dynamic>);
    final p = plugins[pluginId];
    if (p is! Map) {
      throw const HppEngineException('插件不存在', code: 'NOT_FOUND');
    }
    plugins[pluginId] = {...p.cast<String, dynamic>(), 'enabled': enabled};
    await _saveRawConfig({'subscriptions': cfg['subscriptions'], 'plugins': plugins});
  }

  Future<({Map<String, dynamic> info, String code})> _requirePlugin(String pluginId) async {
    final cfg = await _loadRawConfig();
    final plugins = cfg['plugins'] as Map<String, dynamic>;
    final raw = plugins[pluginId];
    if (raw is! Map) {
      throw const HppEngineException('插件未安装，请先同步订阅', code: 'NOT_FOUND');
    }
    final info = raw.cast<String, dynamic>();
    if (info['enabled'] == false) {
      throw const HppEngineException('该插件已禁用', code: 'FORBIDDEN');
    }
    final hash = info['code_hash'] as String?;
    final key = '${_identity(info)}:$hash';
    final hit = _codeCache.remove(key);
    if (hit != null) {
      _codeCache[key] = hit;
      return (info: info, code: hit);
    }
    final file = await _pluginFile(pluginId);
    String code;
    if (await file.exists()) {
      code = await file.readAsString();
    } else {
      final url = (info['url'] ?? '').toString();
      if (url.isEmpty) {
        throw const HppEngineException('插件文件缺失，请重新同步', code: 'NOT_FOUND');
      }
      _checkPluginDownload(url);
      code = await _bridge.httpGetText(url);
    }
    if (hash != null) {
      if (sha256.convert(utf8.encode(code)).toString() != hash) {
        throw const HppEngineException('插件内容已变化，请重新同步', code: 'CONFLICT');
      }
      if (code.length <= 512 * 1024) {
        if (_codeCache.length >= 8) _codeCache.remove(_codeCache.keys.first);
        _codeCache[key] = code;
      }
    }
    if (!await file.exists()) await file.writeAsString(code);
    return (info: info, code: code);
  }

  Map<String, String> _defaultHeadersOf(Map<String, dynamic> info) {
    final raw = info['default_headers'] ?? (info['meta'] is Map ? (info['meta'] as Map)['defaultHeaders'] : null);
    if (raw is! Map) return const {};
    return {
      for (final e in raw.entries)
        if (e.value != null) e.key.toString(): e.value.toString(),
    };
  }

  Future<Map<String, dynamic>> _callPlugin(
    String pluginId,
    String method, {
    Map<String, dynamic>? params,
    int timeoutMs = 35000,
  }) async {
    final loaded = await _requirePlugin(pluginId);
    final info = loaded.info;
    final metaMap = info['meta'] is Map ? (info['meta'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    final endpoints = metaMap['endpoints'] is List ? (metaMap['endpoints'] as List) : const [];
    final config = await _settingsFor(info);
    final endpointObj = config.endpoints[config.endpoint] ??
        (endpoints.isNotEmpty && endpoints.first is Map ? (endpoints.first as Map).cast<String, dynamic>() : null);
    final settings = config.saved;

    final sw = Stopwatch()..start();
    try {
      final res = await _bridge.invoke(
        pluginId: pluginId,
        subscriptionId: (info['sub_id'] ?? kDefaultHppSubId).toString(),
        code: loaded.code,
        method: method,
        params: params ?? const {},
        settings: settings,
        endpoint: endpointObj,
        timeoutMs: timeoutMs,
      );
      sw.stop();
      _health[pluginId] = WatchSourceHealth(
        ok: true,
        at: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ms: sw.elapsedMilliseconds,
      );
      return res;
    } catch (e) {
      sw.stop();
      _health[pluginId] = WatchSourceHealth(
        ok: false,
        error: e.toString(),
        at: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ms: sw.elapsedMilliseconds,
      );
      rethrow;
    }
  }

  ({String url, Map<String, String> headers, Map<String, dynamic>? transform}) _normalizeResource(
    dynamic ref,
    Map<String, String> defaultHeaders,
  ) {
    if (ref == null) {
      return (url: '', headers: const {}, transform: null);
    }
    if (ref is String) {
      final u = ref.trim();
      if (!u.startsWith('http://') && !u.startsWith('https://')) {
        return (url: '', headers: const {}, transform: null);
      }
      return (url: u, headers: _mergeExternalHeaders(defaultHeaders, null), transform: null);
    }
    if (ref is Map) {
      final u = (ref['url'] ?? '').toString().trim();
      if (!u.startsWith('http://') && !u.startsWith('https://')) {
        return (url: '', headers: const {}, transform: null);
      }
      final own = ref['headers'] is Map ? (ref['headers'] as Map) : null;
      final transform = ref['transform'] is Map ? (ref['transform'] as Map).cast<String, dynamic>() : null;
      return (url: u, headers: _mergeExternalHeaders(defaultHeaders, own), transform: transform);
    }
    return (url: '', headers: const {}, transform: null);
  }

  Map<String, String> _mergeExternalHeaders(Map<String, String> baseHeaders, Map? ownHeaders) {
    final merged = <String, String>{'User-Agent': _kDefaultUa};
    for (final layer in [baseHeaders, ownHeaders]) {
      if (layer == null) continue;
      for (final e in layer.entries) {
        if (e.value == null) continue;
        final k = e.key.toString();
        final kl = k.toLowerCase();
        if (kl == 'range' || kl == 'cookie' || kl == 'authorization') continue;
        merged[k] = e.value.toString();
      }
    }
    return merged;
  }

  WatchMediaItem _normalizeMediaItem(dynamic raw, Map<String, String> defaultHeaders) {
    final m = raw is Map ? raw.cast<String, dynamic>() : const <String, dynamic>{};
    final cov = _normalizeResource(m['cover'], defaultHeaders);
    final bg = _normalizeResource(m['backdrop'], defaultHeaders);
    return WatchMediaItem(
      id: (m['id'] ?? '').toString(),
      title: (m['title'] ?? '').toString(),
      type: (m['type'] ?? 'other').toString(),
      cover: cov.url,
      coverHeaders: cov.headers,
      coverTransform: cov.transform,
      backdrop: bg.url,
      description: (m['description'] ?? '').toString(),
      badge: (m['badge'] ?? '').toString(),
      score: watchMediaNumber(m['score'])?.toDouble(),
      year: watchMediaNumber(m['year'])?.toInt(),
      tags: ((m['tags'] as List?) ?? const []).map((e) => e.toString()).toList(),
    );
  }

  Future<List<WatchHomeSection>> home(String pluginId) async {
    final loaded = await _requirePlugin(pluginId);
    final defHeaders = _defaultHeadersOf(loaded.info);
    final res = await _callPlugin(pluginId, 'home.getSections');
    final rawItems = (res['items'] as List?) ?? const [];
    return [
      for (final sec in rawItems.whereType<Map>())
        WatchHomeSection(
          id: (sec['id'] ?? '').toString(),
          title: (sec['title'] ?? '').toString(),
          more: sec['more'] == true,
          items: [
            for (final it in (sec['items'] as List?) ?? const [])
              _normalizeMediaItem(it, defHeaders),
          ],
        ),
    ];
  }

  Future<List<WatchCategory>> categories(String pluginId) async {
    final res = await _callPlugin(pluginId, 'catalog.getCategories');
    return ((res['items'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => WatchCategory.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  Future<({List<WatchMediaItem> items, String? next})> list(
    String pluginId, {
    String category = '',
    String section = '',
    String cursor = '',
  }) async {
    final loaded = await _requirePlugin(pluginId);
    final defHeaders = _defaultHeadersOf(loaded.info);
    final params = <String, dynamic>{};
    if (category.isNotEmpty) params['categoryId'] = category;
    if (section.isNotEmpty) params['sectionId'] = section;
    if (cursor.isNotEmpty) params['cursor'] = cursor;
    final res = await _callPlugin(pluginId, 'catalog.list', params: params);
    final items = [
      for (final it in (res['items'] as List?) ?? const [])
        _normalizeMediaItem(it, defHeaders),
    ];
    return (items: items, next: res['next']?.toString());
  }

  Future<({List<WatchMediaItem> items, String? next})> search(
    String pluginId,
    String query, {
    String cursor = '',
  }) async {
    final loaded = await _requirePlugin(pluginId);
    final defHeaders = _defaultHeadersOf(loaded.info);
    final res = await _callPlugin(pluginId, 'search.search', params: {
      'query': query,
      if (cursor.isNotEmpty) 'cursor': cursor,
    });
    final items = [
      for (final it in (res['items'] as List?) ?? const [])
        _normalizeMediaItem(it, defHeaders),
    ];
    return (items: items, next: res['next']?.toString());
  }

  Future<WatchMediaDetail> detail(String pluginId, String itemId) async {
    final loaded = await _requirePlugin(pluginId);
    final defHeaders = _defaultHeadersOf(loaded.info);
    final res = await _callPlugin(pluginId, 'media.getDetail', params: {'id': itemId});
    final cov = _normalizeResource(res['cover'], defHeaders);
    final playlists = <WatchPlaylist>[];
    for (final pl in ((res['playlists'] as List?) ?? const []).whereType<Map>()) {
      final eps = <WatchEpisode>[];
      for (final ep in ((pl['episodes'] as List?) ?? const []).whereType<Map>()) {
        eps.add(WatchEpisode(
          id: (ep['id'] ?? '').toString(),
          index: watchMediaNumber(ep['index'])?.toInt() ?? (eps.length + 1),
          label: (ep['label'] ?? ep['title'] ?? '第${eps.length + 1}集').toString(),
          episodeNumber: watchMediaNumber(ep['episodeNumber']),
        ));
      }
      playlists.add(WatchPlaylist(
        id: (pl['id'] ?? 'main').toString(),
        label: (pl['label'] ?? '默认线路').toString(),
        kind: (pl['kind'] ?? 'main').toString(),
        episodes: eps,
      ));
    }
    return WatchMediaDetail(
      id: (res['id'] ?? itemId).toString(),
      title: (res['title'] ?? '').toString(),
      type: (res['type'] ?? 'other').toString(),
      cover: cov.url,
      coverHeaders: cov.headers,
      coverTransform: cov.transform,
      description: (res['description'] ?? '').toString(),
      tags: ((res['tags'] as List?) ?? const []).map((e) => e.toString()).toList(),
      score: watchMediaNumber(res['score'])?.toDouble(),
      year: watchMediaNumber(res['year'])?.toInt(),
      playlists: playlists,
    );
  }

  Future<WatchPlaybackInfo> playback(
    String pluginId,
    String mediaId, {
    String playlistId = '',
    String episodeId = '',
    String serverId = '',
    String reason = '',
  }) async {
    final loaded = await _requirePlugin(pluginId);
    final defHeaders = _defaultHeadersOf(loaded.info);
    final params = <String, dynamic>{
      'mediaId': mediaId,
      if (playlistId.isNotEmpty) 'playlistId': playlistId,
      if (episodeId.isNotEmpty) 'episodeId': episodeId,
      if (serverId.isNotEmpty) 'serverId': serverId,
      if (reason.isNotEmpty) 'reason': reason,
    };
    final res = await _callPlugin(pluginId, 'media.resolvePlayback', params: params);
    final servers = [
      for (final s in ((res['servers'] as List?) ?? const []).whereType<Map>())
        WatchServerOption(
          id: (s['id'] ?? '').toString(),
          label: (s['label'] ?? s['id'] ?? '').toString(),
        ),
    ];
    final streams = <WatchStreamOption>[];
    for (final s in ((res['streams'] as List?) ?? const []).whereType<Map>()) {
      final url = (s['url'] ?? '').toString().trim();
      if (url.isEmpty) continue;
      final kind = (s['kind'] ?? 'media').toString();
      if (kind == 'external') {
        streams.add(WatchStreamOption(
          kind: 'external',
          format: (s['format'] ?? '').toString(),
          label: (s['label'] ?? '').toString(),
          externalUrl: url,
          serverId: (s['serverId'] ?? '').toString(),
          height: watchMediaNumber(s['height'])?.toInt(),
        ));
      } else {
        final ownHdrs = s['headers'] is Map ? (s['headers'] as Map) : null;
        streams.add(WatchStreamOption(
          kind: 'media',
          format: (s['format'] ?? '').toString(),
          label: (s['label'] ?? '').toString(),
          url: url,
          headers: _mergeExternalHeaders(defHeaders, ownHdrs),
          serverId: (s['serverId'] ?? '').toString(),
          height: watchMediaNumber(s['height'])?.toInt(),
        ));
      }
    }
    return WatchPlaybackInfo(streams: streams, servers: servers);
  }

  Future<List<AggregateSearchGroup>> aggregateSearch(String query) async {
    final cat = await getCatalog();
    final searchable = cat.plugins.where((p) => p.enabled && p.supportsSearch).toList();
    if (searchable.isEmpty) return const [];
    final groups = <AggregateSearchGroup>[];
    const chunkSize = 4;
    for (var i = 0; i < searchable.length; i += chunkSize) {
      final slice = searchable.sublist(i, (i + chunkSize).clamp(0, searchable.length));
      await Future.wait(slice.map((p) async {
        try {
          final res = await search(p.id, query).timeout(const Duration(seconds: 10));
          if (res.items.isNotEmpty) {
            groups.add(AggregateSearchGroup(
              sourceType: 'hpp',
              key: 'hpp:${p.id}',
              name: p.name,
              pluginId: p.id,
              items: res.items.take(12).toList(),
            ));
          }
        } catch (_) {}
      }));
    }
    return groups;
  }

  Future<Uint8List> fetchCoverBytes(
    String url, {
    Map<String, String>? headers,
    Map<String, dynamic>? transform,
  }) async {
    final cacheKey = sha256.convert(utf8.encode(jsonEncode([url, headers, transform]))).toString();
    final hit = _coverCache[cacheKey];
    if (hit != null) {
      // 命中刷新 LRU 顺序，避免高频封面被先淘汰
      _coverCache.remove(cacheKey);
      _coverCache[cacheKey] = hit;
      return hit;
    }
    final bytes = await _bridge.fetchBytes(
      url,
      headers: headers,
      transform: transform,
    );
    if (_maxCoverEntries > 0 && bytes.length <= _maxCoverBytes) {
      while (_coverCache.isNotEmpty &&
          (_coverCache.length >= _maxCoverEntries ||
              _coverCacheBytes + bytes.length > _maxCoverBytes)) {
        final oldestKey = _coverCache.keys.first;
        final removed = _coverCache.remove(oldestKey);
        if (removed != null) _coverCacheBytes -= removed.length;
      }
      _coverCache[cacheKey] = bytes;
      _coverCacheBytes += bytes.length;
    }
    return bytes;
  }
}

final hppClientEngineProvider = Provider<HppClientEngine>(
  (ref) => HppClientEngine(
    ref.watch(hppNativeBridgeProvider),
    ref.watch(hppPluginsDirProvider),
  ),
);
