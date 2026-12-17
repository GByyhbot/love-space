import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart';
import 'package:love_space/core/peer/peer_report_queue.dart';
import 'package:love_space/core/sse/sse_client.dart';

class _StatusAdapter implements HttpClientAdapter {
  _StatusAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  group('Batch 2 稳定性与安全护栏', () {
    test('ReportOutbox.clear() 彻底清空持久化队列', () async {
      final dir = await Directory.systemTemp.createTemp('outbox-b2-');
      try {
        final box = ReportOutbox(dirProvider: () async => dir);
        await box.enqueue(const PendingReport(
          clientId: 'cid-1',
          scene: 'home',
          summary: '到家啦',
          createdAt: 1730000000,
        ));
        expect((await box.load()).length, 1);
        await box.clear();
        expect(await box.load(), isEmpty);
      } finally {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('SseClient 遇 401 停止重连，遇瞬态 502/网络错进入退避重试而非永久停机', () async {
      // 1) 401 → stopped
      final dio401 = Dio(BaseOptions(
        baseUrl: 'https://example.test',
        validateStatus: (s) => s != null && s < 500,
      ));
      dio401.httpClientAdapter = _StatusAdapter((_) async {
        return ResponseBody.fromString('unauthorized', 401);
      });
      final c1 = ProviderContainer(overrides: [
        dioProvider.overrideWith((_) async => dio401),
      ]);
      addTearDown(c1.dispose);
      c1.read(sseProvider.notifier).start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(c1.read(sseProvider).phase, SsePhase.stopped);
      expect(c1.read(sseProvider).lastError, contains('401'));

      // 2) 502 DioException → idle (已安排退避重连，不是 stopped)
      final dio502 = Dio(BaseOptions(
        baseUrl: 'https://example.test',
        validateStatus: (s) => s != null && s < 500,
      ));
      dio502.httpClientAdapter = _StatusAdapter((opts) async {
        throw DioException(
          requestOptions: opts,
          response: Response(requestOptions: opts, statusCode: 502),
          type: DioExceptionType.badResponse,
        );
      });
      final c2 = ProviderContainer(overrides: [
        dioProvider.overrideWith((_) async => dio502),
      ]);
      addTearDown(c2.dispose);
      c2.read(sseProvider.notifier).start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(c2.read(sseProvider).phase, SsePhase.idle);
      c2.read(sseProvider.notifier).stop();
      expect(c2.read(sseProvider).phase, SsePhase.stopped);
    });

    test('源码契约：enterShell 使用 listenManual、聊天横幅跳 /messages、登出清理原生与后台凭据', () {
      final notifyService = File('lib/core/notify/notify_service.dart').readAsStringSync();
      expect(notifyService.contains('ref.listenManual'), isTrue);
      expect(notifyService.contains('ref.listen<'), isFalse,
          reason: 'enterShell 在 Future.microtask 内，禁止调用 ref.listen');
      expect(notifyService.contains('clearTaskConfig()'), isTrue);

      final shellPage = File('lib/features/shell/shell_page.dart').readAsStringSync();
      expect(shellPage.contains("context.push('/messages')"), isTrue);
      expect(shellPage.contains("context.push('/chat')"), isFalse);

      final authState = File('lib/features/auth/auth_state.dart').readAsStringSync();
      expect(authState.contains('NotifyCoordinator.clearTaskConfig()'), isTrue);
      expect(authState.contains('peerLogoutReset()'), isTrue);
      expect(authState.contains('reportOutbox.clear()'), isTrue);

      final notifyTask = File('lib/core/notify/notify_task.dart').readAsStringSync();
      expect(notifyTask.contains('if (rsp.statusCode == 401)'), isTrue);
      expect(notifyTask.contains('followRedirects: false'), isTrue);

      final manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest.contains('android:allowBackup="false"'), isTrue);

      final filePaths =
          File('android/app/src/main/res/xml/file_paths.xml').readAsStringSync();
      expect(filePaths.contains('path="."'), isFalse,
          reason: 'FileProvider 不得暴露整个 files/cache 根目录');
    });
  });
}
