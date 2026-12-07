/// 🔴 版本命名铁律护栏（2026-11-21 主人明令，永久生效）：
/// 版本名称与 VC 逐字镜像，名称永远由 VC 推导、不单独计数。
/// 公式：名称 = 2.<(VC−200) div 10>.<(VC−200) mod 10>；个位永远一位 0–9，
/// 满 10 进位，不存在 2.5.10 这类两位数个位。
/// 例：VC259=2.5.9、VC260=2.6.0、VC261=2.6.1。
/// 镜像标签同规：镜像版本 = git tag 去 v 前缀，与 App 同名。
/// 任何两位个位的命名（2.5.10 之流）在门禁阶段就出不去。
/// 里程碑例外（2026-12-04 3.0.0 发版令）：VC 每满 100 为主版本里程碑，
/// 名称跳主版本（3.0.0 / 4.0.0…），公式体系仅约束非里程碑，见 isMilestone。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 公式本体（唯一事实源，pubspec 断言与未来工具共用此推导）
/// 3.0.0 起统一为百进制镜像：major = VC ~/ 100，minor = (VC ~/ 10) % 10，patch = VC % 10
/// 例：200=2.0.0、259=2.5.9、260=2.6.0、299=2.9.9、300=3.0.0、301=3.0.1、310=3.1.0。
String versionNameFor(int vc) {
  if (vc < 200) throw ArgumentError('VC 必须 ≥ 200（2.0.0 起）');
  final major = vc ~/ 100;
  final minor = (vc ~/ 10) % 10;
  final patch = vc % 10;
  return '$major.$minor.$patch';
}

/// 里程碑例外（2026-12-04 3.0.0 发版令，已自然纳入百进制镜像公式）
bool isMilestone(int vc) => vc >= 300 && vc % 100 == 0;

String milestoneNameFor(int vc) => '${vc ~/ 100}.0.0';

void main() {
  test('公式自证：既有里程碑与 3.x 版本全部命中', () {
    expect(versionNameFor(200), '2.0.0');
    expect(versionNameFor(225), '2.2.5');
    expect(versionNameFor(255), '2.5.5');
    expect(versionNameFor(258), '2.5.8');
    expect(versionNameFor(259), '2.5.9');
    expect(versionNameFor(260), '2.6.0', reason: '满 10 进位，个位只有一位');
    expect(versionNameFor(261), '2.6.1');
    expect(versionNameFor(299), '2.9.9');
    expect(versionNameFor(300), '3.0.0', reason: '满 100 进主版本');
    expect(versionNameFor(301), '3.0.1');
    expect(versionNameFor(310), '3.1.0');
  });

  test('pubspec 的 version 严格等于由 VC 推导的结果（不等即红）', () {
    final raw = File('pubspec.yaml').readAsStringSync();
    final m = RegExp(r'^version:\s*(\S+)\s*$', multiLine: true).firstMatch(raw);
    expect(m, isNotNull, reason: 'pubspec.yaml 必须有 version 行');
    final v = m!.group(1)!;
    final parts = v.split('+');
    expect(parts.length, 2, reason: 'version 格式必须为 X.Y.Z+VC：$v');
    final vc = int.parse(parts[1]);
    final name = parts[0];
    final expectName = isMilestone(vc) ? milestoneNameFor(vc) : versionNameFor(vc);
    expect(name, expectName,
        reason: '版本名称必须由 VC 推导：VC$vc 应为 $expectName，'
            '实为 $name——两位个位（如 2.5.10）或手改名称都是违规');
    // 名称三段、个位一位：正结构校验（双保险，防止未来公式被改坏）
    final segs = name.split('.');
    expect(segs.length, 3, reason: '名称固定三段');
    expect(int.parse(segs[0]), vc ~/ 100,
        reason: '主版本 = VC div 100');
    expect(segs[1].length, 1, reason: '次版本一位 0–9');
    expect(segs[2].length, 1, reason: '个位永远一位 0–9，两位个位违规');
  });
}
