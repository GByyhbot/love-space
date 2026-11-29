/// 2.8.8 1B 源码守卫：三类「未开通计费能力」提示性异常必须就地消化，
/// 不许再把整页降级画布；其余异常仍走致命路径并落原生诊断日志。
///
/// 为什么是源码守卫：这是 Kotlin 侧的异常分流，flutter test 跑不到；
/// 与既有 `glass_batch_287_test.dart`（AmapTrackPlatformView 源码守卫）同法，
/// 直接读文件断言关键分支与顺序。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String rel) => File(rel).readAsStringSync();

void main() {
  final src = _read(
      'android/app/src/main/kotlin/cn/iepose/lovespace/love_space/AmapTrackPlatformView.kt');

  test('三类提示性异常进了白名单，且命中即 return（不 recordError、不 emit）', () {
    expect(src.contains('FEATURE_TERRAIN_NOT_SUPPORT'), isTrue);
    expect(src.contains('FEATURE_GLTF_NOT_SUPPORT'), isTrue);
    expect(src.contains('FEATURE_MVT_NOT_SUPPORT'), isTrue);

    final i = src.indexOf('toleratedFeatures.any');
    expect(i, greaterThan(0), reason: 'onException 必须按白名单分流');
    final tail = src.substring(i, i + 700);
    expect(tail.contains('return'), isTrue, reason: '命中后必须直接 return');
    final beforeReturn = tail.substring(0, tail.indexOf('return'));
    expect(beforeReturn.contains('recordError'), isFalse,
        reason: '消化分支不许 recordError（否则自检行假红 + Dart 降级画布）');
  });

  test('其余异常仍走致命路径，并写原生诊断日志（消息 + 堆栈）', () {
    expect(src.contains('writeNativeDiag("fatal"'), isTrue);
    expect(src.contains('writeNativeDiag("tolerated"'), isTrue);
    expect(src.contains('stackTraceToString()'), isTrue,
        reason: '堆栈必须落盘，不能只进 logcat');
    expect(src.contains('map-diag.log'), isTrue);

    final fatal = src.indexOf('writeNativeDiag("fatal"');
    final rec = src.indexOf('recordError(code, callback, msg)', fatal);
    expect(rec, greaterThan(fatal), reason: '致命路径：先落盘再 recordError');
  });

  test('诊断快照暴露消化计数，供自检面板显示', () {
    expect(src.contains('"toleratedCount" to toleratedCount'), isTrue);
    expect(src.contains('"lastTolerated" to lastTolerated'), isTrue);
  });

  test('成功加载会清错误态（自检行回到正常）', () {
    final i = src.indexOf('fun recordLoaded()');
    final seg = src.substring(i, i + 220);
    expect(seg.contains('status = "loaded"'), isTrue);
    expect(seg.contains('errorCode = ""'), isTrue);
  });
}
