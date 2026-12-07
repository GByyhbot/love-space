import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/ui/photo_upload_feedback.dart';

void main() {
  testWidgets(
    'thumbnail uses real progress and waits for upload confirmation',
    (tester) async {
      Widget host(double progress, {bool complete = false}) => MaterialApp(
        home: Center(
          child: SizedBox.square(
            dimension: 80,
            child: PhotoUploadFeedback(progress: progress, complete: complete),
          ),
        ),
      );
      await tester.pumpWidget(host(0));
      await tester.pump();
      expect(
        tester
            .widget<CircularProgressIndicator>(
              find.byType(CircularProgressIndicator),
            )
            .value,
        isNull,
        reason: '起传/排队 0% 时显示旋转指示，避免静态 0 弧度死圈',
      );
      await tester.pumpWidget(host(0.4));
      await tester.pumpAndSettle();
      final ring = find.byType(CircularProgressIndicator);
      expect(
        tester.widget<CircularProgressIndicator>(ring).value,
        closeTo(0.4, 0.001),
      );
      expect(
        tester.widget<CircularProgressIndicator>(ring).color,
        Colors.white,
      );
      final shade = find.descendant(
        of: find.byType(PhotoUploadFeedback),
        matching: find.byType(FractionallySizedBox),
      );
      expect(
        tester.widget<FractionallySizedBox>(shade).heightFactor,
        closeTo(0.6, 0.001),
      );
      await tester.pumpWidget(host(1));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
      await tester.pumpWidget(host(1, complete: true));
      expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
      expect(ring, findsNothing);
      await tester.pumpAndSettle();
    },
  );

  test('极速上传仍按最低时长走完进度与打勾，多张并行互不串行阻塞', () async {
    expect(kUploadMinProgressDuration.inMilliseconds, greaterThanOrEqualTo(800));
    final sw = Stopwatch()..start();
    final frames = List.generate(3, (_) => <(double, bool)>[]);
    final results = await Future.wait([
      for (var i = 0; i < 3; i++)
        runUploadWithMinAnimation<String>(
          motionOn: true,
          minProgressDuration: const Duration(milliseconds: 240),
          checkHoldDuration: const Duration(milliseconds: 80),
          upload: (onProgress) async {
            onProgress(1.0);
            return 'mid-$i';
          },
          onVisualUpdate: (p, done) => frames[i].add((p, done)),
        ),
    ]);
    sw.stop();
    expect(results, ['mid-0', 'mid-1', 'mid-2']);
    // 并行执行：总耗时应远小于 3×320ms=960ms，但至少大于单张最低时长 240ms
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(240));
    expect(sw.elapsedMilliseconds, lessThan(800));
    for (var i = 0; i < 3; i++) {
      expect(
        frames[i].any((e) => !e.$2 && e.$1 > 0 && e.$1 < 1),
        isTrue,
        reason: '第 $i 张必须有中间进度帧',
      );
      expect(frames[i].last, (1.0, true), reason: '第 $i 张最终打出完成勾');
    }
  });

  test('上传失败立即上抛真实错误，绝不被动画掩盖成成功', () async {
    final frames = <(double, bool)>[];
    await expectLater(
      runUploadWithMinAnimation<String>(
        motionOn: true,
        minProgressDuration: const Duration(milliseconds: 300),
        checkHoldDuration: const Duration(milliseconds: 100),
        upload: (_) async => throw StateError('upload-boom'),
        onVisualUpdate: (p, done) => frames.add((p, done)),
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      frames.any((e) => e.$2),
      isFalse,
      reason: '失败路径绝不可出现 complete=true',
    );
  });
}
