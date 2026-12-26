import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/ui/page_heading.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('手账页头在窄屏大字号下保留标题与操作 $brightness', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.reset);
      var taps = 0;
      for (final section in JournalChapter.values) {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(
                  size: Size(320, 640),
                  textScaler: TextScaler.linear(1.6),
                ),
                child: PageHeading(
                  chapter: section,
                  title: '把喜欢的瞬间，装进口袋',
                  subtitle: '每一张照片，都是我们走过的日子。',
                  trailing: IconButton(
                    icon: const Icon(Icons.add_a_photo_rounded),
                    onPressed: () => taps++,
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        expect(find.text('把喜欢的瞬间，装进口袋'), findsOneWidget);
        expect(
          tester
              .widget<FractionallySizedBox>(find.byType(FractionallySizedBox))
              .alignment,
          section.corner,
        );
        await tester.tap(find.byIcon(Icons.add_a_photo_rounded));
        await tester.pumpAndSettle();
      }
      expect(taps, 4);
    });
  }
}
