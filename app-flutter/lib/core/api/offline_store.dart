import 'dart:async';

import 'package:flutter/foundation.dart';

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'route_health.dart';

/// Only save bounded, complete summaries. Never combine pages from different snapshots.
class OfflineStore {
  OfflineStore(this.storage, this.token);
  final FlutterSecureStorage storage;
  final Future<String?> Function() token;
  String? owner;
  final status = ValueNotifier<bool>(false);
  bool get offline => status.value;
  set offline(bool value) => status.value = value;
  bool _syncing = false;
  int pending = 0;
  static String hash(String s) => sha256.convert(utf8.encode(s)).toString();
  Future<String?> scope() async {
    try {
      final t = await token();
      if (t != null && t.isNotEmpty) return hash(t);
    } catch (_) {}
    return null;
  }

  static String? slot(RequestOptions r) {
    if (r.method != 'GET') return null;
    final q = r.queryParameters;
    if (r.path == '/api/me' && r.extra['authBootstrap'] == true) return 'me';
    if (r.path == '/api/dashboard') return 'dashboard';
    if (q.containsKey('before') ||
        q.containsKey('cursor') ||
        q.containsKey('q') && q['q'] != '') {
      return null;
    }
    if (r.path == '/api/photos' && (q['album'] ?? '') == '') {
      return 'photos_${q['sort']}';
    }
    if (r.path != '/api/records') return null;
    final kind = q['kind']?.toString() ?? '';
    if (kind == 'album' || kind == 'post' && q['media_type'] == 'video') {
      return 'album_${kind}_${q['limit']}';
    }
    if (kind == 'trip' ||
        kind == 'post,mood,anniversary' ||
        kind == 'mood,anniversary' ||
        kind ==
            'mood,note,wish,anniversary,question,habit,quest,ledger,music') {
      return kind;
    }
    if (kind == 'post' &&
        q['media_type'] == null &&
        (q['author'] ?? '') == '' &&
        (q['date'] ?? '') == '') {
      return 'timeline';
    }
    return null;
  }

  Future<void> save(String scope, String key, Object? data) async {
    try {
      final raw = jsonEncode([DateTime.now().millisecondsSinceEpoch, data]);
      final id = 'summary_${scope}_$key';
      if (raw.length > 512 * 1024) {
        await storage.delete(key: id);
        return;
      }
      await storage.write(key: id, value: raw);
    } catch (_) {}
  }

  Future<Object?> get(String scope, String key) async {
    try {
      final raw = await storage.read(key: 'summary_${scope}_$key');
      if (raw == null) return null;
      final pair = jsonDecode(raw) as List;
      final age = DateTime.now().millisecondsSinceEpoch - (pair.first as int);
      if (age >= 0 && age < const Duration(days: 7).inMilliseconds) {
        return pair.last;
      }
    } catch (_) {}
    return null;
  }

  void install(Dio dio, int Function() epoch) {
    final identities = Expando<String>();
    final generations = Expando<int>();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) async {
          generations[r] = epoch();
          if (slot(r) != null) identities[r] = await scope();
          h.next(r);
        },
        onResponse: (r, h) {
          final request = r.requestOptions;
          final id = identities[request];
          final key = slot(request);
          if (id != null && key != null && generations[request] == epoch()) {
            if (r.statusCode == 200 && r.extra['offline'] != true) {
              if (key == 'me' && r.data is Map && r.data['user'] is Map) {
                owner = r.data['user']['id']?.toString();
                offline = false;
              }
              final limit = request.queryParameters['limit'];
              if (key != 'timeline' &&
                  limit is int &&
                  r.data is List &&
                  (r.data as List).length >= limit) {
                unawaited(save(id, key, null));
              } else if (r.data is List || r.data is Map) {
                unawaited(save(id, key, r.data));
              }
            }
          }
          h.next(r);
        },
        onError: (e, h) async {
          final r = e.requestOptions;
          final id = identities[r];
          final key = slot(r);
          if (id != null && key != null && transientFailure(e)) {
            if (generations[r] == epoch() && owner != null) offline = true;
            var data = await get(id, key);
            // 升级后首次启动若离线，只从同一会话旧首页缓存提取仍需要的类型。
            if (data == null && key == 'mood,anniversary') {
              final old = await get(id, 'post,mood,anniversary');
              if (old is List) {
                data = old.where((row) => row is Map &&
                    (row['kind'] == 'mood' || row['kind'] == 'anniversary')).toList();
              }
            }
            if (data != null &&
                id == await scope() &&
                generations[r] == epoch()) {
              if (key == 'me' && data is Map && data['user'] is Map) {
                owner = data['user']['id']?.toString();
              }
              offline = true;
              h.resolve(
                Response(
                  requestOptions: r,
                  statusCode: 200,
                  data: data,
                  extra: {'offline': true},
                ),
              );
              return;
            }
          }
          h.next(e);
        },
      ),
    );
  }

  String prefix(String user) => 'ledger_${hash(user)}_';
  Future<bool> enqueue(String user, Map<String, dynamic> data) async {
    if (user.isEmpty || owner != user || data['kind'] != 'ledger') return false;
    try {
      await storage.write(key: 'queue_${hash(user)}', value: '1');
      await storage.write(
        key: prefix(user) + data['client_id'],
        value: jsonEncode(data),
      );
      offline = true;
      pending++;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<int> flush(Dio dio, String user) async {
    if (_syncing || user.isEmpty || user != owner) return 0;
    _syncing = true;
    var done = 0;
    try {
      if (!await storage.containsKey(key: 'queue_${hash(user)}')) return 0;
      final items =
          (await storage.readAll()).entries
              .where((e) => e.key.startsWith(prefix(user)))
              .toList()
            ..sort((a, b) => a.key.compareTo(b.key));
      if (owner != user) return 0;
      pending = items.length;
      for (final item in items) {
        if (owner != user) break;
        final payload = jsonDecode(item.value);
        if (payload['kind'] != 'ledger' ||
            item.key != prefix(user) + payload['client_id']) {
          continue;
        }
        final r = await dio.post('/api/records', data: payload);
        if (owner != user) break;
        if (r.statusCode == 401) break;
        if (r.statusCode == 200 && r.data is Map && r.data['id'] != null) {
          await storage.delete(key: item.key);
          done++;
          pending--;
        }
      }
    } catch (_) {
      // Keep the same client_id on the next verified connection.
    } finally {
      _syncing = false;
    }
    return done;
  }
}
