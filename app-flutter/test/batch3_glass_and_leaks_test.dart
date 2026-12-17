import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/api/api_client.dart' as api;
import 'package:love_space/core/theme/glass_theme.dart' show GlassBackdropScope;
import 'package:love_space/core/theme/glass_tokens.dart';
import 'package:love_space/core/theme/liquid_glass_shader.dart';
import 'package:love_space/core/ui/liquid_glass.dart';
import 'package:love_space/features/settings/settings_widgets.dart'
    show OwnedDisposables;

void main() {
  group('Batch 3 液态玻璃着色器、生命周期与安全回归', () {
    test('LiquidGlassShader.debugForceReady 支持在单测中切换真机着色器路径', () {
      addTearDown(() => LiquidGlassShader.debugForceReady = null);
      LiquidGlassShader.debugForceReady = true;
      expect(LiquidGlassShader.isReady, isTrue);
      LiquidGlassShader.debugForceReady = false;
      expect(LiquidGlassShader.isReady, isFalse);
      LiquidGlassShader.debugForceReady = null;
      expect(LiquidGlassShader.isReady, isFalse);
    });

    test('LiquidGlassShader.buildFilterHandle 在降透明模式返回 null，非支持角色不崩溃', () {
      final h = LiquidGlassShader.buildFilterHandle(
        sigma: 8,
        saturation: 1.4,
        radius: 28,
        devicePixelRatio: 2.0,
        isDark: false,
        optics: LiquidGlassOptics.forRole(GlassRole.dock),
        widgetRect: const Rect.fromLTWH(0, 0, 200, 56),
        reduceTransparency: true,
      );
      expect(h, isNull);

      final fallback = LiquidGlassShader.buildFilterHandle(
        sigma: 6,
        saturation: 1.2,
        radius: 20,
        devicePixelRatio: 2.0,
        isDark: false,
        optics: LiquidGlassOptics.forRole(GlassRole.content),
        widgetRect: const Rect.fromLTWH(0, 0, 200, 56),
        reduceTransparency: false,
      );
      expect(fallback, isNotNull);
      expect(fallback!.shader, isNull);
      fallback.dispose();
    });

    testWidgets('LiquidGlassSurface(sigma: 0) 不会向子树误报 GlassBackdropScope(sampled: true)',
        (tester) async {
      bool? observedSampled;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LiquidGlassSurface(
              sigma: 0,
              child: Builder(
                builder: (ctx) {
                  observedSampled = GlassBackdropScope.isSampledOf(ctx);
                  return const SizedBox(width: 100, height: 40);
                },
              ),
            ),
          ),
        ),
      );
      expect(observedSampled, isFalse);
    });

    testWidgets('OwnedDisposables 在子树卸载时自动 dispose 全部 TextEditingController',
        (tester) async {
      final c1 = TextEditingController(text: 'a');
      final c2 = TextEditingController(text: 'b');
      final show = ValueNotifier<bool>(true);
      addTearDown(show.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: show,
            builder: (_, visible, _) => visible
                ? OwnedDisposables(
                    disposables: [c1, c2],
                    child: const SizedBox.shrink(),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      );

      // 卸载前仍可安全修改
      c1.text = 'updated';
      expect(c1.text, 'updated');

      // 卸载后应已 dispose（再次 addListener 会抛 FlutterError）
      show.value = false;
      await tester.pump();
      expect(() => c1.addListener(() {}), throwsFlutterError);
      expect(() => c2.addListener(() {}), throwsFlutterError);
    });

    testWidgets('LiquidGlassCard(role: content) 在 debugForceReady=true 时保持可读填充色',
        (tester) async {
      addTearDown(() => LiquidGlassShader.debugForceReady = null);
      LiquidGlassShader.debugForceReady = true;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LiquidGlassCard(
              role: GlassRole.content,
              child: const Text('我的账单'),
            ),
          ),
        ),
      );
      expect(find.text('我的账单'), findsOneWidget);
      final decos = tester
          .widgetList<Container>(find.descendant(
            of: find.byType(LiquidGlassCard),
            matching: find.byType(Container),
          ))
          .map((c) => c.decoration)
          .whereType<BoxDecoration>()
          .toList();
      final maxAlpha = decos.fold<double>(0.0, (best, d) {
        final colAlpha = d.color?.a ?? 0.0;
        final gradAlpha = d.gradient is LinearGradient
            ? (d.gradient! as LinearGradient)
                .colors
                .fold<double>(0.0, (m, c) => c.a > m ? c.a : m)
            : 0.0;
        final cur = colAlpha > gradAlpha ? colAlpha : gradAlpha;
        return cur > best ? cur : best;
      });
      expect(maxAlpha, greaterThanOrEqualTo(0.20));
    });

    test('api_client 502/503/504 提示文案保持通用，不再误导仅指音乐服务', () {
      final err = DioException(
        requestOptions: RequestOptions(path: '/api/records'),
        response: Response(
          requestOptions: RequestOptions(path: '/api/records'),
          statusCode: 502,
        ),
        type: DioExceptionType.badResponse,
      );
      final msg = api.errorDetail(err);
      expect(msg, isNot(contains('音乐服务')));
      expect(msg, contains('服务暂时不可用'));
    });

    test('源码护栏：HppEngineChannel 使用有界线程池与公网 SSRF 校验', () {
      final kt = File(
        'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/HppEngineChannel.kt',
      ).readAsStringSync();
      expect(kt, contains('newFixedThreadPool'));
      expect(kt, isNot(contains('newCachedThreadPool')));
      expect(kt, contains('assertPublicHost'));
    });
  });
}
