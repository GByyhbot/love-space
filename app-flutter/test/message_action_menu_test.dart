import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/features/chat/message_action_menu.dart';

void main() {
  for (final top in [40.0, 260.0]) {
    testWidgets('message menu at $top keeps composer focus and insets', (
      tester,
    ) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      tester.view.viewInsets = const FakeViewPadding(bottom: 200);
      addTearDown(tester.view.resetViewInsets);
      late BuildContext page;
      String? action;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            resizeToAvoidBottomInset: false,
            body: Builder(
              builder: (context) {
                page = context;
                return TextField(focusNode: focus, autofocus: true);
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      final insets = MediaQuery.viewInsetsOf(page);
      expect(insets.bottom, 200 / tester.view.devicePixelRatio);
      final result = showMessageActionMenu(
        page,
        anchor: Rect.fromLTWH(100, top, 110, 40),
        background: Colors.white,
        items: const [
          (value: 'copy', icon: Icons.copy, label: '复制', color: Colors.black),
          (value: 'delete', icon: Icons.delete, label: '删除', color: Colors.red),
        ],
      ).then((value) => action = value);
      await tester.pumpAndSettle();
      final copy = find.byKey(const ValueKey('message-action-copy'));
      final delete = find.byKey(const ValueKey('message-action-delete'));
      expect(tester.getSize(delete).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(delete).width, tester.getSize(copy).width);
      expect(tester.getTopLeft(copy).dy, tester.getTopLeft(delete).dy);
      if (top == 40) {
        expect(tester.getTopLeft(delete).dy, greaterThan(top + 40));
      } else {
        expect(tester.getBottomRight(delete).dy, lessThan(top));
      }
      expect(focus.hasFocus, isTrue);
      expect(MediaQuery.viewInsetsOf(page), insets);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await result;
      expect(action, 'delete');
      expect(focus.hasFocus, isTrue);
      expect(MediaQuery.viewInsetsOf(page), insets);
    });
  }
}
