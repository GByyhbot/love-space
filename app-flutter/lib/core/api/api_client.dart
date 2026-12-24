/// 共享网络基础设施：CookieJar（唯一实例）→ Dio（拦截器定版）→ 线路选择。
/// auth_probe 实验结论直接落地（方案 v2 阶段 0 → 阶段 1）：
/// · 写请求统一注入 X-Love-Space: 1（缺头 403）
/// · 仅从安全存储恢复登录，CookieJar 只驻留内存
/// · 401 → 清会话回登录（全局回调由认证层注册）
/// · Dio 显式 DIRECT 代理（开发机 HTTP_PROXY 环境变量坑，真机默认即直连）
library;

import 'dart:io';
import 'dart:async';
import 'route_health.dart';
import 'offline_store.dart';
import 'session_keys.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';
import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'json_number.dart';
import '../config.dart';

/// 会话失效全局回调（由认证层注册：置登录态 → 路由跳登录页）
void Function()? onUnauthorized;

// 请求只属于发起时的登录会话。相同账号退出再登录也会换代。
int _sessionEpoch = 0;
void bindSessionExpiry(void Function()? handler) {
  ++_sessionEpoch;
  offlineStore.resetSession();
  onUnauthorized = handler;
}

/// 公开端点状态（无需登录态）：initialized / setup_token_required 决定认证页三态
class SpaceStatus {
  const SpaceStatus({required this.initialized, required this.setupTokenRequired});
  final bool initialized;
  final bool setupTokenRequired;

  factory SpaceStatus.fromJson(Map<String, dynamic> j) => SpaceStatus(
        initialized: j['initialized'] == true,
        setupTokenRequired: j['setup_token_required'] == true,
      );
}

final statusProvider = FutureProvider<SpaceStatus>((ref) async {
  final base = await ref.watch(baseProvider.future);
  final d = Dio(BaseOptions(
    baseUrl: base,
    followRedirects: false,
    connectTimeout: const Duration(seconds: 6),
    receiveTimeout: const Duration(seconds: 6),
    ))..httpClientAdapter = directAdapter();
  final r = await d.get('/api/status');
  return SpaceStatus.fromJson(r.data as Map<String, dynamic>);
});

/// 上传媒体文件（头像等）：multipart 字段名 file（与 Web uploadFile 一致），
/// 返回 {id, mime, name, status=pending}，转码由服务端 worker 异步完成。
/// 🔴 段 A（7-C 错误通道）：`validateAppStatus` 放行 4xx——422 校验失败 /
/// 413 超限等会作为「成功 Response」返回且 body 里没有 id，不显式判定会拿到
/// `"null"` mid = 假成功链。失败把响应包回 `DioException(badResponse)` 上抛
/// （与 5xx 同一呈现通道）：调用方既有 `catch (e) + errorDetail(e)` 即可取到
/// 服务端 `detail` **原文**，不新增异常类型（本库无法引用 chat_media 的
/// MediaValidationError，避免反向依赖）。
/// [onProgress] 2.4.10 第 05 项：真实字节进度回调（0.0–1.0，dio
/// onSendProgress 换算），null = 不回调（既有调用零改动）。错误通道不变。
Future<String> uploadMedia(Dio dio, String filename, List<int> bytes,
    {void Function(double progress)? onProgress}) async {
  final form = FormData.fromMap({
    'file': MultipartFile.fromBytes(bytes, filename: filename),
  });
  final r = await dio.post('/api/media', data: form,
      onSendProgress: onProgress == null
          ? null
          : (count, total) =>
              total > 0 ? onProgress((count / total).clamp(0.0, 1.0)) : null);
  final err = writeResponseError(r);
  if (err != null) {
    throw DioException(
      requestOptions: r.requestOptions,
      response: r,
      type: DioExceptionType.badResponse,
    );
  }
  return (r.data as Map)['id'].toString();
}

/// 拉取媒体字节（走共享 dio：Cookie 自动附带；账号页头像用，阶段 4 换
/// cached_network_image 统一缓存）
Future<List<int>> fetchMediaBytes(Dio dio, String mid, {bool preview = true}) async {
  final r = await dio.get<List<int>>(
    '/media/$mid',
    queryParameters: preview ? {'preview': 'true'} : null,
    options: Options(responseType: ResponseType.bytes),
  );
  return r.data ?? const [];
}

/// ── 通用记录（records）──────────────────────────────────────────────
/// 首页（心情/纪念日/最新动态）与后续各页共用；body 按 kind 各自解读。
class Record {
  const Record({
    required this.id,
    required this.kind,
    required this.author,
    required this.body,
    required this.created,
    this.clientId = '',
    this.likes = const [],
    this.comments = const [],
    this.media = const [],
  });
  final String id;
  final String kind;
  final String author;
  final Map<String, dynamic> body;
  final double created;
  final String clientId;
  final List<String> likes;
  final List<Map<String, dynamic>> comments;
  final List<Map<String, dynamic>> media;

  factory Record.fromJson(Map<String, dynamic> j) => Record(
        id: (j['id'] ?? '').toString(),
        kind: (j['kind'] ?? '').toString(),
        author: (j['author'] ?? '').toString(),
        body: ((j['body'] ?? {}) as Map).cast<String, dynamic>(),
        created: jsonNumber(j['created'])?.toDouble() ?? 0,
        clientId: (j['client_id'] ?? '').toString(),
        likes: (j['likes'] is List ? j['likes'] as List : const []).map((e) => e.toString()).toList(),
        comments: (j['comments'] is List ? j['comments'] as List : const [])
            .whereType<Map>()
            .map((c) => c.cast<String, dynamic>())
            .toList(),
        media: (j['media'] is List ? j['media'] as List : const [])
            .whereType<Map>()
            .map((m) => m.cast<String, dynamic>())
            .toList(),
      );

  String get date => (body['date'] ?? '').toString();
}

/// 首页聚合数据（GET /api/dashboard）
class Dashboard {
  const Dashboard({
    required this.total,
    required this.daysTogether,
    required this.likes,
    required this.comments,
    required this.photos,
  });
  final int total;
  final int? daysTogether;
  final int likes;
  final int comments;
  final int photos;

  factory Dashboard.fromJson(Map<String, dynamic> j) => Dashboard(
        total: jsonNumber(j['total'])?.toInt() ?? 0,
        daysTogether: jsonNumber(j['days_together'])?.toInt(),
        likes: jsonNumber(j['likes'])?.toInt() ?? 0,
        comments: jsonNumber(j['comments'])?.toInt() ?? 0,
        photos: jsonNumber(j['photos'])?.toInt() ?? 0,
      );
}

/// 汇总视图必须读完全部页。沿用服务端的 (created, id) 倒序游标，
/// 同秒创建的记录也不会漏。翻页失败时整批报错，不能把半本账当作总额。
Future<Response<dynamic>> allRecordPages(
  Dio dio, {
  required Map<String, dynamic> queryParameters,
}) async {
  final session = _sessionEpoch;
  void checkSession(Response<dynamic> response) {
    if (session != _sessionEpoch) {
      throw DioException(
        requestOptions: response.requestOptions,
        type: DioExceptionType.cancel,
        message: '登录会话已变更，请重新加载',
      );
    }
  }

  final limit = queryParameters['limit'] as int;
  if (limit < 1 || limit > 1000) throw RangeError.range(limit, 1, 1000);
  final first = await dio.get(
    '/api/records',
    queryParameters: queryParameters,
    options: Options(extra: {'collectRecordPages': true}),
  );
  checkSession(first);
  var page = readPayload<List>(first);
  // 离线结果已是整批，不再根据行数请求下一页。
  if (first.extra['offline'] == true) return first;
  if (page.length < limit) {
    OfflineStore.completePages(first, page);
    return first;
  }
  // 末页也要核对。仅检查下一次请求的游标会放过重复的短末页。
  final seen = <String>{};
  void verifyIds(List<dynamic> batch) {
    for (final record in batch) {
      final id = record is Map ? record['id'] : null;
      if (id is! String || id.trim().isEmpty || !seen.add(id)) {
        throw const FormatException('记录分页编号缺失或重复，请刷新重试');
      }
    }
  }
  verifyIds(page);
  final rows = [...page];
  num? before;
  String? beforeId;
  while (page.length >= limit) {
    final last = page.last as Map;
    final time = last['created'] as num;
    final id = last['id'] as String;
    if (id.isEmpty || time <= 0 ||
        (before != null && (time > before ||
            (time == before && id.compareTo(beforeId!) >= 0)))) {
      throw const FormatException('记录分页游标异常，请刷新重试');
    }
    before = time;
    beforeId = id;
    final next = await dio.get('/api/records', queryParameters: {
      ...queryParameters,
      'before': time,
      'before_id': id,
    });
    checkSession(next);
    page = readPayload<List>(next);
    verifyIds(page);
    rows.addAll(page);
  }
  OfflineStore.completePages(first, rows);
  first.data = rows;
  return first;
}

/// 业务接口保留 4xx 响应，读取列表和统计前先确认状态及顶层结构。
T readPayload<T>(Response<dynamic> response) {
  final status = response.statusCode ?? 0;
  if (status < 200 || status >= 300) {
    throw DioException.badResponse(
      statusCode: status,
      requestOptions: response.requestOptions,
      response: response,
    );
  }
  final data = response.data;
  if (data is! T) throw const FormatException('响应格式异常');
  return data;
}

/// 根容器跨登录存活。新会话开始时换掉依赖标识，避免复用上一账号的数据。
final sessionScopeProvider = Provider<Object>((ref) => Object());

/// 首页仅展示心情和纪念日。动态由时光页独立分页，避免在首页下载全部历史动态。
final recordsProvider = FutureProvider<List<Record>>((ref) async {
  ref.watch(sessionScopeProvider);
  final dio = await ref.watch(dioProvider.future);
  final r = await allRecordPages(dio, queryParameters: {
    'kind': 'mood,anniversary',
    'limit': 1000,
  });
  return readPayload<List>(r)
      .whereType<Map>()
      .where((e) => e['body'] == null || e['body'] is Map)
      .map((e) => Record.fromJson(e.cast<String, dynamic>()))
      .toList();
});

final dashboardProvider = FutureProvider<Dashboard>((ref) async {
  ref.watch(sessionScopeProvider);
  final dio = await ref.watch(dioProvider.future);
  final r = await dio.get('/api/dashboard');
  return Dashboard.fromJson(readPayload<Map<String, dynamic>>(r));
});

/// 生成 client_id（防重；聊天专章统一实现前，首页先走同款格式）
String newClientId() => 'fl-${DateTime.now().microsecondsSinceEpoch}';

/// PUT /api/space：全量覆盖语义——以 me.space 原样为基础，只改 name/since
/// （Web spaceForm 同款约束：name 必填，其余键原样带回，谁也不碰谁）。
///
/// 7-C 错误通道：`validateAppStatus` 会放行 4xx，必须显式判定，否则 4xx 会被
/// 当成成功。返回 null = 真成功；否则返回服务端 `detail` **原文**，由调用方
/// 展示且不得发成功通知 / 不重拉 / 不自动重试。
Future<String?> updateSpace(Dio dio, Map<String, dynamic> spaceRaw,
    {required String name, required String since}) async {
  final r = await dio.put('/api/space', data: {
    ...spaceRaw,
    'name': name,
    'since': since,
  });
  return writeResponseError(r);
}

/// 安全存储是登录令牌唯一的持久来源，冷启动时恢复到内存。
const _secureStorage = FlutterSecureStorage();
const _sessionTokenKey = SessionKeys.token;

Future<void> storeSessionToken(String token) =>
    _secureStorage.write(key: _sessionTokenKey, value: token);

Future<void> clearSessionToken() =>
    _secureStorage.delete(key: _sessionTokenKey);

Future<String?> readSessionToken() =>
    _secureStorage.read(key: _sessionTokenKey);

/// 上次成功线路的持久化（secure_storage）：冷启动先直连验活走快路径，
/// 失败才全量并行探测，避免每次冷启动都从头探一遍。
const _lastRouteKey = SessionKeys.lastRoute;

Future<void> storeLastRoute(String base) =>
    _secureStorage.write(key: _lastRouteKey, value: base);

Future<String?> readLastRoute() => _secureStorage.read(key: _lastRouteKey);

/// 把会话 token 播种到全部线路域名（参照旧壳 shareSessionToAll/seedCookie）。
/// 五条线路同一后端、同一 sessions 表，token 跨域通用；明文内网线路不带
/// Secure（cookie 带了 Secure 就不会随 http 请求发送，切过去等于没登录）。
Future<void> seedSessionToAllRoutes(CookieJar jar, String token) async {
  final session = _sessionEpoch;
  for (final base in AppConfig.effectiveRoutes) {
    if (session != _sessionEpoch) return;
    final uri = Uri.parse('$base/');
    final cookie = Cookie(AppConfig.sessionCookieName, token)
      ..path = '/'
      ..maxAge = AppConfig.sessionTtlDays * 86400
      ..httpOnly = true
      ..secure = uri.scheme == 'https';
    await jar.saveFromResponse(uri, [cookie]);
  }
}

/// 冷启动/换线自愈：确保 jar 里有会话 cookie。
/// ① 当前线路已有 → 直接返回；② 从其它线路的 jar 记录里找回（换线场景）；
/// ③ 从 secure_storage 正本恢复（冷启动）。找回后全线路重播。
Future<void> ensureSessionCookie(CookieJar jar, String base) async {
  final session = _sessionEpoch;
  final uri = Uri.parse('$base/');
  final existing = await jar.loadForRequest(uri);
  if (existing.any((c) => c.name == AppConfig.sessionCookieName)) return;

  String? token;
  for (final other in AppConfig.effectiveRoutes) {
    if (other == base) continue;
    final found = await jar.loadForRequest(Uri.parse('$other/'));
    for (final c in found) {
      if (c.name == AppConfig.sessionCookieName && c.value.isNotEmpty) {
        token = c.value;
        break;
      }
    }
    if (token != null) break;
  }
  token ??= await readSessionToken();
  if (session != _sessionEpoch || token == null || token.isEmpty) return;
  await seedSessionToAllRoutes(jar, token);
}

/// 登出：清全部线路的 jar 记录 + secure_storage 正本（服务端 /api/logout 删
/// sessions 行并 delete_cookie，这里负责客户端侧不留痕）。
Future<void> clearSessionEverywhere(FutureOr<CookieJar> jar) async {
  // 包含不再使用的历史线路。清理其中一项失败不能阻断另一项。
  await Future.wait<void>([
    Future<CookieJar>.value(jar).then((value) => value.deleteAll()),
    Future<void>.sync(clearSessionToken),
  ]);
}

/// 带直连代理覆写的适配器（见 auth-plan.md：Dart 默认 findProxyFromEnvironment
/// 会读 HTTP_PROXY 环境变量且不识别 NO_PROXY='*'，开发机必须显式 DIRECT）
IOHttpClientAdapter directAdapter() {
  final adapter = IOHttpClientAdapter();
  adapter.createHttpClient = () {
    final h = HttpClient();
    h.findProxy = (uri) => 'DIRECT';
    return h;
  };
  return adapter;
}

Future<CookieJar> createCookieJar({Directory? documents}) async {
  // 旧版文件缓存不再读取。只清理应用自己的旧 Cookie 目录，不跟随符号链接。
  try {
    final dir = documents ?? await getApplicationDocumentsDirectory();
    final path = '${dir.path}${Platform.pathSeparator}.cookies';
    if (await FileSystemEntity.type(path, followLinks: false) ==
        FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    }
  } on Exception {
    // 不回退到文件存储，下次启动再清理。
  }
  return CookieJar();
}

/// 全局状态码策略：4xx 也走「成功 Response」分支（不抛 DioException）。
///
/// 🔴 7-C 真机阻断级根因：本策略让 403 错密码 / 429 限速 / 422 校验失败 /
/// 409 client_id 冲突都作为普通 [Response] 返回，只有 5xx 才抛
/// `DioException(type: badResponse)`。任何写方法若只 `await dio.post` 而不
/// 检查 statusCode，就会把 4xx 误判成成功（弹成功通知但服务端根本没写）。
/// 因此所有写方法必须显式调用 [writeResponseError] 判定，不得依赖异常。
///
/// 生产 [buildDio] 与测试夹具**共用本函数**，杜绝「测试用 Dio 默认 <300、
/// 真机用 <500」的形状漂移——那正是 7-C 旧夹具假通过的根因（段 D 漏扩
/// 类同款教训）：测试里 4xx 抛异常恰好被 [errorDetail] 接住，掩盖了真机
/// 「4xx 作为成功 Response 返回」的形状。
// 不自动跟随重定向，避免降级到明文；304 仍是有效的缓存命中。
bool validateAppStatus(int? status) => status != null && status < 500 &&
    !const {301, 302, 303, 307, 308}.contains(status);

Dio buildDio(String baseUrl, CookieJar jar, {bool authHeader = true}) {
  final dio = Dio(BaseOptions(
    baseUrl: baseUrl,
    followRedirects: false,
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 20),
    // 401 也走响应分支，由拦截器统一处理会话失效
    validateStatus: validateAppStatus,
  ));
  dio.httpClientAdapter = directAdapter();
  final epochs = Expando<int>();
  void checkSession(Response<dynamic>? r) {
    if (r == null || r.statusCode != 401 ||
        epochs[r.requestOptions] != _sessionEpoch ||
        r.requestOptions.extra['authBootstrap'] == true) {
      return;
    }
    final data = r.data;
    // 仅识别应用后端的会话失效，登录失败、插件和代理的 401 各自处理。
    if (r.requestOptions.uri.path.startsWith('/api/') &&
        (r.requestOptions.uri.origin == Uri.parse(baseUrl).origin ||
         (r.requestOptions.extra['rerouted']==true && AppConfig.effectiveRoutes.contains(r.requestOptions.uri.origin))) &&
        data is Map && data['detail'] == '请先登录') {
      final expire = onUnauthorized;
      if (expire != null) {
        expire();
      } else {
        unawaited(clearSessionEverywhere(jar).catchError((Object _) {}));
      }
    }
  }

  dio.interceptors.add(InterceptorsWrapper(
    onRequest: (options, handler) {
      epochs[options] = _sessionEpoch;
      if(options.extra['authBootstrap']==true){
        options.connectTimeout=AppConfig.probeTimeout;
        options.receiveTimeout=AppConfig.probeTimeout;
      }
      if (!AppConfig.allowsApiUri(options.uri)) {
        handler.reject(DioException(requestOptions: options, message: '此线路需要 HTTPS'));
        return;
      }
      handler.next(options);
    },
  ));
  dio.interceptors.add(CookieManager(jar));
  dio.interceptors.add(InterceptorsWrapper(
    onRequest: (options, handler) {
      if (authHeader &&
          ['POST', 'PUT', 'PATCH', 'DELETE'].contains(options.method.toUpperCase())) {
        options.headers['X-Love-Space'] = '1';
      }
      handler.next(options);
    },
    onResponse: (r, handler) {
      checkSession(r);
      handler.next(r);
    },
    onError: (e, handler) {
      checkSession(e.response);
      handler.next(e);
    },
  ));
  return dio;
}

/// 兜底错误文案（仅在服务端未提供 detail 时使用）
const String genericErrorText = '出了点小问题，稍后再试';

/// 从响应体提取服务端错误文案**原文**（FastAPI 两种形状）：
/// · `{"detail": "中文原文"}`（手动 HTTPException / 业务校验，如 403/429/422）
/// · `[{"msg": "..."}]`（Pydantic Field 校验型 422）
/// 返回 null 表示响应体里没有可用文案。
/// 2.8.8 汉化批：把 Pydantic 风格的校验错误（`detail` 为数组）翻成中文。
///
/// 背景：老服务端 / 未装新处理器的环境下 422 会回 `[{loc,msg,type,input}]`，
/// 旧实现把 `msg` 原样上屏（英文 "String should have at least 10 characters"），
/// 且 `detail.toString()` 会把整串结构连同 input 一起打到界面。
/// 这里只认「字段 + 类型」两件事，产出与后端 `app/validation.py` 同口径的中文，
/// **既不回显 input，也不回显英文原文**。
const Map<String, String> _fieldZh = <String, String>{
  'username': '账号',
  'password': '密码',
  'name': '昵称',
  'title': '标题',
  'content': '内容',
  'text': '内容',
  'emoji': '表情',
  'kind': '渠道类型',
  'endpoint': '地址',
  'events': '提醒类型',
  'start': '开始日期',
  'length': '持续天数',
  'cycle': '周期天数',
  'date': '日期',
};

String _zhFieldOf(Object? loc) {
  if (loc is List) {
    for (final p in loc.reversed) {
      if (p is String && p != 'body') return _fieldZh[p] ?? '该字段';
    }
  }
  return '该字段';
}

String zhValidationMessage(Object? errors) {
  if (errors is! List || errors.isEmpty) return genericErrorText;
  final first = errors.first;
  if (first is! Map) return genericErrorText;
  final field = _zhFieldOf(first['loc']);
  final type = (first['type'] ?? '').toString();
  final ctx = first['ctx'] is Map ? first['ctx'] as Map : const {};
  switch (type) {
    case 'missing':
      return '请填写$field';
    case 'string_too_short':
      final n = ctx['min_length'];
      return n == null ? '$field太短' : '$field至少 $n 个字符';
    case 'string_too_long':
      final n = ctx['max_length'];
      return n == null ? '$field太长' : '$field最多 $n 个字符';
    case 'string_pattern_mismatch':
      return '$field格式不正确';
    case 'int_parsing':
    case 'float_parsing':
      return '$field必须是数字';
    case 'bool_parsing':
      return '$field取值不正确';
    case 'greater_than':
    case 'greater_than_equal':
    case 'less_than':
    case 'less_than_equal':
      return '$field超出允许范围';
    default:
      break;
  }
  // 服务端已给中文 msg 时直接用它（新处理器就是这条路），英文一律不展示
  final msg = (first['msg'] ?? '').toString();
  if (msg.isNotEmpty && !msg.contains(RegExp(r'[A-Za-z]{3,}'))) return msg;
  return genericErrorText;
}

String? responseDetail(Object? data) {
  if (data is Map && data['detail'] != null) {
    final d = data['detail'];
    if (d is String) return d.isEmpty ? null : d;
    // 列表型 detail（Pydantic 原生 422）：只取中文文案，不许整串 toString 上屏
    return zhValidationMessage(d);
  }
  if (data is List && data.isNotEmpty) return zhValidationMessage(data);
  return null;
}

/// 🔴 7-C 返修核心：判定「被 [validateAppStatus] 放行」的写请求 [Response]
/// 是否真的成功。
///
/// 生产 4xx 不抛 DioException、而是作为成功 Response 返回；所有写方法必须
/// 显式调用本函数，否则 403/429/422/409 会被当成成功（真机阻断级）。
/// 返回 null = 真成功（2xx）；否则返回服务端 `data['detail']` **原文**
/// （不是 [genericErrorText] 兜底文案），拿不到原文时才退兜底。
/// 与 [errorDetail] 互补：后者只处理**已抛出的** DioException（5xx / 网络层 /
/// 测试夹具使用 Dio 默认 validateStatus 的场景），本函数处理**成功返回的 4xx**。
String? writeResponseError(Response<dynamic> response) {
  final status = response.statusCode ?? 0;
  if (status >= 200 && status < 300) return null;
  return responseDetail(response.data) ?? genericErrorText;
}

/// 提取服务端中文错误文案（detail 直通 UI）：仅用于**已抛出的** DioException。
/// 4xx 被 [validateAppStatus] 放行的场景请用 [writeResponseError]。
String errorDetail(Object? e) {
  if (e is DioException) {
    final detail = responseDetail(e.response?.data);
    if (detail != null) return detail;
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.connectionTimeout) {
      return '网络连接不上，稍后再试';
    }
    if (e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.sendTimeout) {
      return '服务器响应超时，请稍后再试';
    }
    final status = e.response?.statusCode ?? 0;
    if (status == 502 || status == 503 || status == 504) {
      return '服务暂时不可用，请稍后再试';
    }
  }
  return genericErrorText;
}

/// CookieJar（App 全局唯一实例；ApiClient 与 SSE 共用）
final cookieJarProvider = FutureProvider<CookieJar>((_) => createCookieJar());

/// 线路选择（三层，预算内收敛）：
/// ① 快路径：上次成功线路直连验活（多数冷启动只此一步）；
/// ② 并行探测（单条 3s 硬超时），自动选线取首个成功结果，保留手动优先；
/// ③ 全部不可达：回退上次线路或首选，让业务请求自然失败触发「网络连接不上」。
final offlineStore=OfflineStore(_secureStorage,readSessionToken);
final routeHealthProvider=Provider<RouteHealth>((ref)=>RouteHealth(AppConfig.effectiveRoutes,_reachable));

final baseProvider = FutureProvider<String>((ref) async {
  final routes = AppConfig.effectiveRoutes.where((s) => AppConfig.allowsApiUri(Uri.parse(s))).toList();
  if (routes.isEmpty) throw StateError('未配置可用的 HTTPS 或家庭内网线路');
  final health=ref.read(routeHealthProvider);
  if(health.next!=null && routes.contains(health.next)){
    final base=health.next!;
    health.next=null;
    return base;
  }
  await health.restore();
  final last = await readLastRoute();
  // 先给上次线路 350 ms 独占窗口。慢线不阻塞其余探测，优先线路可用即返回。
  final preferred=last!=null && routes.contains(last)?last:routes.first;
  final first=health.test(preferred);
  if(await first.timeout(const Duration(milliseconds:350),onTimeout:()=>false)){
    unawaited(health.save());
    if(preferred!=routes.first && health.reason!='手动选线')health.switched=DateTime.now();
    if (last != preferred && ref.mounted) {
      try {
        await storeLastRoute(preferred);
      } catch (_) {
        // 存储异常不能阻塞已连通的前台线路。
      }
    }
    return preferred;
  }
  final probes={for(final route in routes)route:route==preferred?first:health.test(route)};
  unawaited(Future.wait(probes.values).then((_)=>health.save()));
  final route = await firstHealthyRoute(
    probes,
    manual: health.reason == '手动选线' ? last : null,
  );
  if (route != null) {
    if (route != last && health.reason == '手动选线') {
      health.reason = '手动线路不可用，已自动切换';
      unawaited(health.save());
    }
    if (route != routes.first && (route != last || health.reason != '手动选线')) {
      health.switched = DateTime.now();
    }
    if (ref.mounted) {
      try {
        await storeLastRoute(route);
      } catch (_) {
        // 选线已成功，写入上次线路失败不应阻塞本次联网。
      }
    }
    return route;
  }
  health.allFailed();
  return preferred;
});

Future<bool> _reachable(String base) async {
  Dio? d;
  try {
    d = Dio(BaseOptions(
      baseUrl: base,
      followRedirects: false,
      connectTimeout: AppConfig.probeTimeout,
      receiveTimeout: AppConfig.probeTimeout,
      ))..httpClientAdapter = directAdapter();
    // 外层 .timeout 兜底：连接层挂死时也能在硬超时内返回
    final r = await d.get('/api/status').timeout(AppConfig.probeTimeout);
    return r.statusCode == 200 && r.data is Map && r.data['initialized'] is bool;
  } catch (_) {
    return false;
  } finally {
    d?.close(force:true);
  }
}

/// 主 Dio 实例（登录态请求全部走它；SSE 用同一 CookieJar 自建流式实例）。
/// 构建前先恢复会话，覆盖冷启动和换线。
final dioProvider = FutureProvider<Dio>((ref) async {
  final jar = await ref.watch(cookieJarProvider.future);
  final base = await ref.watch(baseProvider.future);
  await ensureSessionCookie(jar, base);
  final dio=buildDio(base, jar);
  final health=ref.read(routeHealthProvider);
  bool published = false;
  Future<void> publish(String dest, int revision) async {
    if (!ref.mounted || dest == base || published || revision != health.revision) return;
    published = true;
    health.next=dest;
    ref.invalidate(baseProvider);
    try {await storeLastRoute(dest);}catch(_){}
  }
  final starts=Expando<int>();
  dio.interceptors.add(InterceptorsWrapper(
    onRequest:(r,h){starts[r]=_sessionEpoch;h.next(r);},
    onResponse:(r,h){
      h.next(r);
      if(ref.mounted && r.statusCode==200 && r.requestOptions.baseUrl==base && health.switched!=null){
        final session = starts[r.requestOptions];
        if (session != _sessionEpoch || published) return;
        final selection = health.choose(base, recovery: true);
        final revision = health.revision;
        unawaited(selection.then((dest) async {
          if (dest != null && session == _sessionEpoch) {
            await publish(dest, revision);
          }
        }));
      }
    },
    onError:(e,h) async {
      final r=e.requestOptions;
      if(!ref.mounted || starts[r]!=_sessionEpoch || !transientFailure(e) ||
         r.extra['rerouted']==true || r.baseUrl!=base || !r.path.startsWith('/api/')){
        h.next(e);return;
      }
      try{
        final selection = health.choose(base);
        final revision = health.revision;
        bool current() => ref.mounted && starts[r] == _sessionEpoch &&
            revision == health.revision && r.cancelToken?.isCancelled != true;
        final dest = await selection;
        if (dest != null && current()) {
          await ensureSessionCookie(jar, dest);
          if (!current()) {
            h.next(e);
            return;
          }
          // 无限流由 SSE 自己重建，否则换线通知和通用重放会同时开流。
          final retry = r.path == AppConfig.ssePath ? null : routeReplay(r, dest);
          if (retry != null) {
            offlineStore.inheritOrder(r, retry);
            final Response<dynamic> result;
            try {
              result = await dio.fetch<dynamic>(retry);
            } on DioException catch (failure) {
              if (!published && current() && transientFailure(failure)) {
                health.replayFailed(dest, revision);
              }
              rethrow;
            }
            if (starts[r] != _sessionEpoch || r.cancelToken?.isCancelled == true) {
              h.next(DioException(requestOptions: r, type: DioExceptionType.cancel));
              return;
            }
            if (result.extra['offline'] == true) {
              if (!published && current()) health.replayFailed(dest, revision);
            } else {
              await publish(dest, revision);
            }
            h.resolve(result);
            return;
          }
          await publish(dest, revision);
        }
      }on DioException catch(err){h.next(err);return;}catch(_){}
      h.next(e);
    },
  ));
  offlineStore.install(dio,()=>_sessionEpoch);
  return dio;
});
