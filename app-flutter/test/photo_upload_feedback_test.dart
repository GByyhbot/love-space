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
}
