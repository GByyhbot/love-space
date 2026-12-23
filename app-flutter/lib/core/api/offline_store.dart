import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'route_health.dart';

/// Only save bounded, complete summaries. Never combine pages from different snapshots.
class OfflineStore {
  OfflineStore(this.storage, this.token, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  static const _maxBytes = 512 * 1024;
  static const _refresh = Duration(minutes: 10);
  static const _lifetime = Duration(days: 7);
  final _reads = <String, Future<String?>>{};
  final _writes = <String, Future<void>>{};
  final _recent = <String, (String, int)>{};
  final _accepted = <String, int>{};
  int _serial = 0;
  int _session = 0;
  int get session => _session;

  void resetSession() {
    _session++;
    _upload?.cancel('session changed');
    _upload = null;
    _reads.clear();
    _accepted.clear();
    _recent.clear();
    owner = null;
    pending = 0;
    offline = false;
  }

  // 仅在内存关联首个响应，不将回调写入请求头、日志或快照。
  static final _finish = Expando<void Function(List<dynamic>)>();

  static void completePages(Response<dynamic> first, List<dynamic> rows) {
    final finish = _finish[first];
    _finish[first] = null;
    finish?.call(rows);
  }

  final FlutterSecureStorage storage;
  final Future<String?> Function() token;
  String? owner;
  final status = ValueNotifier<bool>(false);
  bool get offline => status.value;
  set offline(bool value) => status.value = value;
  CancelToken? _upload;
  Future<void> _queueTail = Future<void>.value();

  // 仅串行化本地队列读写，网络上传不能阻塞新账单入队。
  Future<T> _queue<T>(Future<T> Function() action) {
    final result = _queueTail.then((_) => action());
    _queueTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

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
        q.containsKey('before_id') ||
        (q['author'] ?? '') != '' ||
        (q['date'] ?? '') != '' ||
        (q['exclude'] ?? '') != '' ||
        !const [null, false, 0, '0', 'false'].contains(q['trash']) ||
        !const [
          null,
          false,
          0,
          '0',
          'false',
        ].contains(q['include_album_only']) ||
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
    if ((q['media_type'] ?? '') != '') return null;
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

  Future<void> save(String scope, String key, Object? data) {
    final id = 'summary_${scope}_$key';
    final session = _session;
    final now = _clock().millisecondsSinceEpoch;
    // 立即序列化，调用方稍后可能合并分页、修改列表或释放响应。
    String? raw;
    String? fingerprint;
    try {
      if (data != null) {
        final body = jsonEncode(data);
        if (body.length <= _maxBytes) {
          final bytes = utf8.encode(body);
          if (bytes.length + now.toString().length + 3 <= _maxBytes) {
            raw = '[$now,$body]';
            fingerprint = sha256.convert(bytes).toString();
          }
        }
      }
    } catch (_) {
      return Future.value();
    }
    // 同一槽位串行，避免较慢的旧写入覆盖新响应。只缓存摘要，不驻留明文。
    final previous = _writes[id] ?? Future<void>.value();
    late final Future<void> task;
    task = previous
        .then((_) async {
          if (_session != session) return;
          final last = _recent[id];
          if (last != null &&
              fingerprint == last.$1 &&
              now >= last.$2 &&
              now - last.$2 < _refresh.inMilliseconds) {
            return;
          }
          _recent.remove(id);
          if (raw == null) {
            await storage.delete(key: id);
          } else {
            await storage.write(key: id, value: raw);
            if (_session == session) {
              _recent[id] = (fingerprint!, now);
              if (_recent.length > 64) _recent.remove(_recent.keys.first);
            }
          }
        })
        .catchError((Object _) {
          // 离线缓存失败不阻断在线请求，下次相同内容仍然尝试写入。
        })
        .whenComplete(() {
          if (identical(_writes[id], task)) _writes.remove(id);
        });
    _reads.remove(id);
    _writes[id] = task;
    return task;
  }

  Future<Object?> get(String scope, String key) async {
    final id = 'summary_${scope}_$key';
    final session = _session;
    try {
      // 并发读取共享一次解密。独立解码，调用方修改列表不会污染其他页面。
      while (_writes.containsKey(id)) {
        await _writes[id];
        if (session != _session) return null;
      }
      late final Future<String?> read;
      read = _reads[id] ??= storage.read(key: id).then<String?>((value) {
        // 同槽已收到更新或清除请求时，丢弃稍后返回的旧快照。
        return identical(_reads[id], read) ? value : null;
      }).whenComplete(() {
        if (identical(_reads[id], read)) _reads.remove(id);
      });
      final raw = await read;
      if (session != _session || raw == null) return null;
      final pair = jsonDecode(raw) as List;
      if (pair.length != 2) return null;
      final age = _clock().millisecondsSinceEpoch - (pair.first as int);
      if (age >= 0 && age < _lifetime.inMilliseconds) return pair.last;
    } catch (_) {
      // 兼容旧版快照，单个槽位损坏按未命中处理。
    }
    return null;
  }

  // 换线属于同一笔读取，不能因二次发起而覆盖稍后启动的刷新。
  final _orders = Expando<int>();
  void inheritOrder(RequestOptions original, RequestOptions retry) {
    _orders[retry] = _orders[original];
  }

  // 只标记旅记请求，避免同路径其他类型的写入清除旅记离线数据。
  static bool _tripWrite(RequestOptions request) {
    final body = request.data;
    if (request.method == 'DELETE') {
      return request.path.startsWith('/api/trips/') &&
          request.path.contains('/revisions/');
    }
    return (request.method == 'POST' || request.method == 'PUT') &&
        (request.path == '/api/records' || request.path.startsWith('/api/records/')) &&
        body is Map && body['kind'] == 'trip';
  }

  void install(Dio dio, int Function() epoch) {
    final identities = Expando<String>();
    final generations = Expando<int>();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (r, h) async {
          generations[r] = epoch();
          _orders[r] ??= ++_serial;
          if (slot(r) != null || _tripWrite(r)) identities[r] = await scope();
          h.next(r);
        },
        onResponse: (r, h) {
          final request = r.requestOptions;
          final id = identities[request];
          final key = slot(request);
          final status = r.statusCode ?? 0;
          if (id != null && generations[request] == epoch() &&
              _tripWrite(request) &&
              ((status >= 200 && status < 300) || status == 409 || status == 404)) {
            // 旧分页即便在写入后才返回也不能把过期旅记重新存回去。
            _accepted['${id}_trip'] = ++_serial;
            unawaited(save(id, 'trip', null));
          }
          if (id != null && key != null && generations[request] == epoch()) {
            if (r.statusCode == 200 && r.extra['offline'] != true) {
              final order = _orders[request]!;
              final slotId = '${id}_$key';
              void accept(Object? data) {
                if (generations[request] != epoch() ||
                    order <= (_accepted[slotId] ?? 0)) {
                  return;
                }
                _accepted[slotId] = order;
                if (key == 'me' && data is Map && data['user'] is Map) {
                  owner = data['user']['id']?.toString();
                  offline = false;
                }
                unawaited(save(id, key, data));
              }

              final limit = request.queryParameters['limit'];
              if (request.extra['collectRecordPages'] == true &&
                  r.data is List) {
                _finish[r] ??= accept;
              } else if (key != 'timeline' &&
                  limit is int &&
                  limit > 0 &&
                  r.data is List &&
                  (r.data as List).length >= limit) {
                accept(null);
              } else if (r.data is List || r.data is Map) {
                accept(r.data);
              }
            }
          }
          h.next(r);
        },
        onError: (e, h) async {
          final r = e.requestOptions;
          final id = identities[r];
          final key = slot(r);
          bool eligible() =>
              generations[r] == epoch() &&
              transientFailure(e) &&
              (_orders[r] ?? 0) > (_accepted['${id}_$key'] ?? 0);
          if (id != null && key != null && eligible()) {
            var data = await get(id, key);
            // 升级后首次启动若离线，只从同一会话旧首页缓存提取仍需要的类型。
            if (data == null && key == 'mood,anniversary') {
              final old = await get(id, 'post,mood,anniversary');
              if (old is List) {
                data = old
                    .where(
                      (row) =>
                          row is Map &&
                          (row['kind'] == 'mood' ||
                              row['kind'] == 'anniversary'),
                    )
                    .toList();
              }
            }
            if (id != await scope() || !eligible()) {
              h.next(e);
              return;
            }
            if (owner != null) offline = true;
            if (data != null) {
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

  // 在线首发与离线补传共用同一份后端回执契约。
  bool confirmsLedger(Response<dynamic> response, String user, String clientId) {
    final ack = response.data;
    if (response.statusCode != 200 || ack is! Map || response.extra['offline'] == true) {
      return false;
    }
    final id = ack['id'];
    return id is String && id.trim().isNotEmpty &&
        ack['deleted'] == null && ack['kind'] == 'ledger' && ack['author'] == user &&
        ack['client_id'] == clientId;
  }

  String prefix(String user) => 'ledger_${hash(user)}_';
  Future<bool> enqueue(String user, Map<String, dynamic> data) async {
    final session = _session;
    final clientId = data['client_id'];
    if (user.isEmpty ||
        owner != user ||
        data['kind'] != 'ledger' ||
        clientId is! String ||
        clientId.trim().isEmpty) {
      return false;
    }
    try {
      final key = prefix(user) + clientId;
      final encoded = jsonEncode(data);
      return await _queue(() async {
        if (session != _session || user != owner) return false;
        final previous = await storage.read(key: key);
        if (session != _session || user != owner) return false;
        if (previous != null && previous != encoded) return false;
        await storage.write(key: 'queue_${hash(user)}', value: '1');
        if (session != _session || user != owner) return false;
        if (previous == null) await storage.write(key: key, value: encoded);
        if (session != _session || user != owner) return false;
        offline = true;
        if (previous == null) pending++;
        return true;
      });
    } catch (_) {
      return false;
    }
  }

  Future<int> flush(Dio dio, String user) async {
    if (_upload != null || user.isEmpty || user != owner) return 0;
    final cancel = CancelToken();
    _upload = cancel;
    final session = _session;
    final marker = 'queue_${hash(user)}';
    final userPrefix = prefix(user);
    bool current() => _session == session && owner == user;
    var done = 0;
    try {
      final items = await _queue(() async {
        if (!current() || !await storage.containsKey(key: marker)) {
          return <MapEntry<String, String>>[];
        }
        final rows =
            (await storage.readAll()).entries
                .where((e) => e.key.startsWith(userPrefix))
                .toList()
              ..sort((a, b) => a.key.compareTo(b.key));
        if (current()) {
          pending = rows.length;
          if (rows.isEmpty) await storage.delete(key: marker);
        }
        return rows;
      });
      for (final item in items) {
        if (!current()) break;
        Object? payload;
        try {
          payload = jsonDecode(item.value);
        } on FormatException {
          continue; // 保留损坏记录供后续处理，不阻断其他账单。
        }
        if (payload is! Map || payload['kind'] != 'ledger') continue;
        final clientId = payload['client_id'];
        if (clientId is! String ||
            clientId.trim().isEmpty ||
            item.key != prefix(user) + clientId) {
          continue;
        }
        final r = await dio.post(
          '/api/records',
          data: payload,
          cancelToken: cancel,
        );
        if (!current() ||
            r.statusCode == 401 ||
            r.statusCode == 429 ||
            (r.statusCode ?? 0) >= 500) {
          break;
        }
        if (!confirmsLedger(r, user, clientId)) continue;
        await _queue(() async {
          if (!current() || await storage.read(key: item.key) != item.value) {
            return;
          }
          if (!current()) return;
          await storage.delete(key: item.key);
          if (!current()) return;
          done++;
          if (pending > 0) pending--;
          if (pending == 0) await storage.delete(key: marker);
        });
      }
    } catch (_) {
      // Keep the same client_id on the next verified connection.
    } finally {
      if (identical(_upload, cancel)) _upload = null;
    }
    return current() ? done : 0;
  }
}
