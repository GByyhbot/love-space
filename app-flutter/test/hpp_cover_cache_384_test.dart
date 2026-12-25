import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/watch/hpp_client_engine.dart';

class _FakeBridge implements HppNativeBridge {
  final Map<String, Uint8List> payloads = <String, Uint8List>{};
  final List<String> fetchedUrls = <String>[];

  @override
  Future<void> clearCookies(String subscriptionId, String pluginId) async {}

  @override
  Future<Uint8List> fetchBytes(
    String url, {
    Map<String, String>? headers,
    Map<String, dynamic>? transform,
  }) async {
    fetchedUrls.add(url);
    return payloads[url] ?? Uint8List(0);
  }

  @override
  Future<String> httpGetText(String url, {Map<String, String>? headers}) async => '';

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
  }) async =>
      const {};

  @override
  Future<Map<String, dynamic>> meta(
    String code, {
    Map<String, dynamic>? settings,
    Map<String, dynamic>? endpoint,
  }) async =>
      const {};
}

void main() {
  test('HppClientEngine 封面缓存按条数上限执行真 LRU（命中刷新顺序）', () async {
    final bridge = _FakeBridge()
      ..payloads['https://img/a'] = Uint8List.fromList([1, 2, 3, 4])
      ..payloads['https://img/b'] = Uint8List.fromList([5, 6, 7, 8])
      ..payloads['https://img/c'] = Uint8List.fromList([9, 10, 11, 12]);
    final engine = HppClientEngine(bridge, null, 2, 1024);

    await engine.fetchCoverBytes('https://img/a');
    await engine.fetchCoverBytes('https://img/b');
    expect(engine.coverCacheLength, 2);
    expect(engine.coverCacheBytes, 8);

    // 命中 a，使其刷新为最近使用；后续插入 c 时应淘汰 b 而非 a
    await engine.fetchCoverBytes('https://img/a');
    expect(bridge.fetchedUrls, ['https://img/a', 'https://img/b']);

    await engine.fetchCoverBytes('https://img/c');
    expect(engine.coverCacheLength, 2);
    expect(engine.coverCacheBytes, 8);

    // a 仍命中不回源，b 已被淘汰需重新回源
    await engine.fetchCoverBytes('https://img/a');
    expect(bridge.fetchedUrls, ['https://img/a', 'https://img/b', 'https://img/c']);

    await engine.fetchCoverBytes('https://img/b');
    expect(
      bridge.fetchedUrls,
      ['https://img/a', 'https://img/b', 'https://img/c', 'https://img/b'],
    );
  });

  test('HppClientEngine 封面缓存按字节上限淘汰最久未用项', () async {
    final bridge = _FakeBridge()
      ..payloads['https://img/1'] = Uint8List(6)
      ..payloads['https://img/2'] = Uint8List(6)
      ..payloads['https://img/3'] = Uint8List(8);
    final engine = HppClientEngine(bridge, null, 10, 12);

    await engine.fetchCoverBytes('https://img/1');
    await engine.fetchCoverBytes('https://img/2');
    expect(engine.coverCacheBytes, 12);
    expect(engine.coverCacheLength, 2);

    // 插入 8B，需先淘汰 1（剩 6B，6+8>12）再淘汰 2（剩 0B，0+8<=12）
    await engine.fetchCoverBytes('https://img/3');
    expect(engine.coverCacheLength, 1);
    expect(engine.coverCacheBytes, 8);
  });

  test('HppClientEngine 单张超限封面直接返回且不污染缓存', () async {
    final bridge = _FakeBridge()
      ..payloads['https://img/ok'] = Uint8List(4)
      ..payloads['https://img/huge'] = Uint8List(20);
    final engine = HppClientEngine(bridge, null, 4, 10);

    await engine.fetchCoverBytes('https://img/ok');
    final huge = await engine.fetchCoverBytes('https://img/huge');
    expect(huge.length, 20);
    expect(engine.coverCacheLength, 1);
    expect(engine.coverCacheBytes, 4);

    // 原有 ok 仍命中
    await engine.fetchCoverBytes('https://img/ok');
    expect(bridge.fetchedUrls, ['https://img/ok', 'https://img/huge']);
  });
}
