import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:file/memory.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/cache/low_freq_cache.dart';
import 'package:love_space/core/chat/chat_db.dart';
import 'package:love_space/core/chat/chat_models.dart';
import 'package:love_space/core/watch/hpp_client_engine.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingCacheManager extends Fake implements CacheManager {
  int emptyCalls = 0;

  @override
  Future<void> emptyCache() async {
    emptyCalls += 1;
  }

  @override
  Future<FileInfo> downloadFile(
    String url, {
    String? key,
    Map<String, String>? authHeaders,
    bool force = false,
  }) async {
    final fs = MemoryFileSystem();
    final file = fs.file('/fake');
    return FileInfo(file, FileSource.Online, DateTime.now(), key ?? url);
  }
}

class _CookieRecordingBridge implements HppNativeBridge {
  final List<String> cleared = <String>[];

  @override
  Future<void> clearCookies(String subscriptionId, String pluginId) async {
    cleared.add('$subscriptionId:$pluginId');
  }

  @override
  Future<Uint8List> fetchBytes(
    String url, {
    Map<String, String>? headers,
    Map<String, dynamic>? transform,
  }) async =>
      Uint8List.fromList([1, 2, 3]);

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
  TestWidgetsFlutterBinding.ensureInitialized();

  test('LowFreqCache.clearAllForLogout 清空内存槽位并清空两个磁盘图片缓存管理器', () async {
    final lowFreqMgr = _RecordingCacheManager();
    final defaultMgr = _RecordingCacheManager();
    final saved = <String, String>{};

    await LowFreqCache.retainLatest(
      'avatar_u1',
      'https://example.com/media/1',
      manager: lowFreqMgr,
      previousLookup: (slot) async => saved[slot],
      previousSaver: (slot, url) async => saved[slot] = url,
    );
    LowFreqCache.clearSlotMemory();

    await LowFreqCache.clearAllForLogout(
      lowFreqManager: lowFreqMgr,
      defaultManager: defaultMgr,
    );

    expect(LowFreqCache.lastUrlOf('avatar_u1'), isNull);
    expect(lowFreqMgr.emptyCalls, 1);
    expect(defaultMgr.emptyCalls, 1);
  });

  test('HppClientEngine.clearAllForLogout 清 Cookie、移除订阅配置并清空封面缓存', () async {
    SharedPreferences.setMockInitialValues({
      'watch_hpp_config_v1': jsonEncode({
        'subscriptions': [],
        'plugins': {
          'demo.plugin': {
            'id': 'demo.plugin',
            'sub_id': 'sub-1',
            'name': 'Demo',
            'meta': {},
          },
        },
      }),
    });
    final bridge = _CookieRecordingBridge();
    final engine = HppClientEngine(bridge);
    await engine.fetchCoverBytes('https://img/cover');
    expect(engine.coverCacheLength, 1);

    await engine.clearAllForLogout();

    expect(bridge.cleared, ['sub-1:demo.plugin']);
    expect(engine.coverCacheLength, 0);
    expect(engine.coverCacheBytes, 0);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('watch_hpp_config_v1'), isNull);
  });

  test('ChatDatabase.purgeAccountData 物理删除账号聊天表/待发表并清理表情包', () async {
    const owner = 'user-123';
    final hash = sha256.convert(utf8.encode(owner)).toString();
    final executor = NativeDatabase.memory();
    final db = ChatDatabase(executor, ownerId: owner);

    await db.saveRecords([
      ChatRecord(
        id: 'm1',
        author: owner,
        created: 100,
        updated: 100,
        clientId: 'c1',
        body: const ChatBody(content: 'hello'),
        media: const [],
      ),
    ]);
    await db.savePending(
      const ChatPending(
        clientId: 'p1',
        content: 'unsent',
        createdAt: 101,
        failed: true,
      ),
    );
    await db.saveMySticker(owner, 'mid-1', 'smile');

    // 先验证表存在
    final beforeTables = (await db
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type='table' "
              "AND (name = ? OR name = ?)",
              variables: [
                Variable.withString('chat_messages_$hash'),
                Variable.withString('chat_pending_$hash'),
              ],
            )
            .get())
        .map((r) => r.data['name'].toString())
        .toSet();
    expect(beforeTables, {'chat_messages_$hash', 'chat_pending_$hash'});

    await db.purgeOwnerTables(ownerId: owner);

    final afterTables = (await db
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type='table' "
              "AND (name LIKE 'chat_messages%' OR name LIKE 'chat_pending%')",
            )
            .get())
        .toList();
    expect(afterTables, isEmpty);
    expect(await db.loadMyStickers(owner), isEmpty);
    await db.close();
  });

  test('AuthNotifier.clearSensitivePreferencesForLogout 清除敏感业务偏好键', () async {
    SharedPreferences.setMockInitialValues({
      'album_lock_bio_shared_abc': true,
      'album_lock_bio_personal_abc': true,
      'album_grid_cols': 4,
      'album_longpress_hint_dismissed': true,
      'chat_bubble_pref': 'skin-1',
      'watch_hpp_config_v1': '{"plugins":{}}',
      'theme_mode': 'dark',
    });

    await AuthNotifier.clearSensitivePreferencesForLogout();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.get('album_lock_bio_shared_abc'), isNull);
    expect(prefs.get('album_lock_bio_personal_abc'), isNull);
    expect(prefs.get('album_grid_cols'), isNull);
    expect(prefs.get('album_longpress_hint_dismissed'), isNull);
    expect(prefs.get('chat_bubble_pref'), isNull);
    expect(prefs.get('watch_hpp_config_v1'), isNull);
    // 非敏感设备偏好保留
    expect(prefs.getString('theme_mode'), 'dark');
  });
}
