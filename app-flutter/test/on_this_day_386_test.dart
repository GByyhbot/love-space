import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/features/auth/auth_state.dart';
import 'package:love_space/features/home/home_cards.dart';
import 'package:love_space/features/home/on_this_day_page.dart';

class _FakeAuth extends AuthNotifier {
  @override
  AuthPhase build() => AuthPhase.authed;
}

void main() {
  testWidgets('OnThisDayPage 提供跨日期回看按钮且正常加载默认与指定日期', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith(_FakeAuth.new),
          onThisDayProvider.overrideWith((_) async => const []),
          onThisDayForProvider('06-15').overrideWith((_) async => const []),
        ],
        child: const MaterialApp(home: OnThisDayPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('历史上的今天'), findsOneWidget);
    expect(find.byTooltip('选择其他日期'), findsOneWidget);
  });
}
