import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:love_space/core/theme/motion.dart';
import 'package:love_space/core/ui/glass_transition.dart';
import 'package:love_space/main.dart'
    show buildAppTheme, buildSecondaryRoutePage, routerProvider;

void main() {
  test('所有二级 GoRoute 均接入自定义转场构建器（覆盖守卫）', () {
    final container = ProviderContainer(retry: (_, _) => null);
    addTearDown(container.dispose);

    final router = container.read(routerProvider);
    final routes = router.configuration.routes.whereType<GoRoute>().toList();
    const specialPaths = {'/splash', '/login', '/home', '/album/viewer'};
    final secondary = routes.where((r) => !specialPaths.contains(r.path)).toList();

    expect(
      secondary.length,
      greaterThanOrEqualTo(40),
      reason: '二级路由数量异常偏少，请核对 routerProvider 配置',
    );
    for (final route in secondary) {
      expect(
        route.pageBuilder,
        isNotNull,
        reason: '二级路由 ${route.path} 未接入 _secondaryRoute / buildSecondaryRoutePage',
      );
    }
  });

  testWidgets('开启动效时二级页使用 GlassTransition(enableOpacity: false) 且无外层 FadeTransition', (tester) async {
    Page<void>? capturedPage;
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('root')),
        ),
        GoRoute(
          path: '/detail',
          pageBuilder: (context, state) {
            capturedPage = buildSecondaryRoutePage(
              context,
              state,
              const Scaffold(body: Text('detail-page')),
            );
            return capturedPage!;
          },
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      MaterialApp.router(
        theme: buildAppTheme(Colors.pink, Brightness.light, motion: true),
        routerConfig: router,
      ),
    );
    await tester.pumpAndSettle();

    router.push('/detail');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));

    expect(capturedPage, isA<CustomTransitionPage<void>>());
    final custom = capturedPage! as CustomTransitionPage<void>;
    expect(custom.transitionDuration, Motion.medium);
    expect(custom.reverseTransitionDuration, Motion.reverse);

    final glassFinder = find.byType(GlassTransition);
    expect(glassFinder, findsOneWidget);
    final glass = tester.widget<GlassTransition>(glassFinder);
    expect(glass.enableOpacity, isFalse);

    // GlassTransition 到目标页之间不允许存在 FadeTransition（避免 Impeller OpacityLayer 破坏折射）
    expect(
      find.descendant(
        of: glassFinder,
        matching: find.byType(FadeTransition),
      ),
      findsNothing,
    );

    await tester.pumpAndSettle();
    expect(find.text('detail-page'), findsOneWidget);

    router.pop();
    await tester.pumpAndSettle();
    expect(find.text('root'), findsOneWidget);
  });

  testWidgets('系统减弱动效时二级页退化为 NoTransitionPage 并可正常推入返回', (tester) async {
    Page<void>? capturedPage;
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('root-rm')),
        ),
        GoRoute(
          path: '/detail',
          pageBuilder: (context, state) {
            capturedPage = buildSecondaryRoutePage(
              context,
              state,
              const Scaffold(body: Text('detail-rm')),
            );
            return capturedPage!;
          },
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: MaterialApp.router(
          theme: buildAppTheme(Colors.pink, Brightness.light, motion: true),
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();

    router.push('/detail');
    await tester.pump();
    expect(capturedPage, isA<NoTransitionPage<void>>());
    expect(find.text('detail-rm'), findsOneWidget);

    router.pop();
    await tester.pump();
    expect(find.text('root-rm'), findsOneWidget);
  });

  testWidgets('应用内关闭动效（motion: false）时二级页退化为 NoTransitionPage', (tester) async {
    Page<void>? capturedPage;
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('root-off')),
        ),
        GoRoute(
          path: '/detail',
          pageBuilder: (context, state) {
            capturedPage = buildSecondaryRoutePage(
              context,
              state,
              const Scaffold(body: Text('detail-off')),
            );
            return capturedPage!;
          },
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      MaterialApp.router(
        theme: buildAppTheme(Colors.pink, Brightness.light, motion: false),
        routerConfig: router,
      ),
    );
    await tester.pumpAndSettle();

    router.push('/detail');
    await tester.pump();
    expect(capturedPage, isA<NoTransitionPage<void>>());
    expect(find.text('detail-off'), findsOneWidget);

    router.pop();
    await tester.pump();
    expect(find.text('root-off'), findsOneWidget);
  });
}
