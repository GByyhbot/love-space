/// 自检面板定位源显示修复（Muse 2026-12-01 修复令）。
///
/// 事故：原生 `diagnostics()` 把 locationSource / amapNewFixes / amapDropped 放在
/// **顶层**，Dart 却从 `m['map']` 子 Map 读 → 恒空/恒 0，页面显示「未知 / 0/0」。
/// 本用例把「从顶层读」这件事钉死，防再读错格子。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:love_space/core/peer/peer_permissions.dart';

void main() {
  test('顶层三项被正确读出（amap + 非零计数）', () {
    final snap = PeerDiagnosticsSnapshot.fromMap(<Object?, Object?>{
      // 原生 diagnostics() 的真实形状：地图子 Map 里**没有**这三项
      'map': <Object?, Object?>{'status': 'ready', 'errorCode': '', 'toleratedCount': 3},
      // 三项在顶层
      'locationSource': 'amap',
      'amapNewFixes': 42,
      'amapDropped': 7,
    });
    expect(snap.locationSource, 'amap');
    expect(snap.amapNewFixes, 42);
    expect(snap.amapDropped, 7);
    // 地图子 Map 的字段不受影响
    expect(snap.mapStatus, 'ready');
    expect(snap.mapTolerated, 3);
  });

  test('原生回退态也能读出（native 不是"未知"）', () {
    final snap = PeerDiagnosticsSnapshot.fromMap(<Object?, Object?>{
      'locationSource': 'native',
      'amapNewFixes': 0,
      'amapDropped': 0,
    });
    expect(snap.locationSource, 'native');
    expect(snap.amapNewFixes, 0);
  });

  test('旧包/无这三项时落空串与 0，不抛异常', () {
    final snap = PeerDiagnosticsSnapshot.fromMap(<Object?, Object?>{
      'map': <Object?, Object?>{'status': 'ready'},
    });
    expect(snap.locationSource, '');
    expect(snap.amapNewFixes, 0);
    expect(snap.amapDropped, 0);
  });

  test('子 Map 里同名键不会被误读（防串格回潮）', () {
    // 只有 map 子 Map 带这三项、顶层没有 → 必须读不到（旧 bug 会读到这里）
    final snap = PeerDiagnosticsSnapshot.fromMap(<Object?, Object?>{
      'map': <Object?, Object?>{
        'status': 'ready',
        'locationSource': 'amap',
        'amapNewFixes': 99,
        'amapDropped': 9,
      },
    });
    expect(snap.locationSource, '');
    expect(snap.amapNewFixes, 0);
    expect(snap.amapDropped, 0);
  });
}
