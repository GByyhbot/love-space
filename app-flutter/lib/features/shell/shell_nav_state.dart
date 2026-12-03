/// Shell 首页五页签 / 个人角落子页签轻量化跨页跳转状态。
///
/// 通知中心（/notices）与系统通知栏点击（notifyNoticeTapHandler）共用本状态，
/// 跳转到「时光 / 相册 / 角落·定时惊喜 / 角落·个人心愿」时通过本 provider
/// 对齐页签，不新增路由壳，不改动五页 IndexedStack 结构。
library;

import 'package:flutter_riverpod/legacy.dart';

class ShellTabRequest {
  const ShellTabRequest({
    required this.tab,
    this.personalSubTab,
    required this.seq,
  });

  final int tab;
  final int? personalSubTab;
  final int seq;
}

final StateProvider<ShellTabRequest?> shellTabRequestProvider =
    StateProvider<ShellTabRequest?>((ref) => null);

int _shellTabSeq = 0;

ShellTabRequest nextShellTabRequest({required int tab, int? personalSubTab}) {
  _shellTabSeq += 1;
  return ShellTabRequest(
    tab: tab,
    personalSubTab: personalSubTab,
    seq: _shellTabSeq,
  );
}

/// 3.1 第一轮（UI 完善·P0 键盘与导航）：搜索态下隐藏 Dock。
///
/// 时光搜索框聚焦且键盘升起时，由时光页写入 true；键盘收起/失焦后写回 false。
/// ShellPage 据此把悬浮 Dock 转为透明 + 不可点（不收进路由栈、不动 IndexedStack），
/// 同时时光列表的底部占位随之回收。
///
/// 只服务搜索态；聊天页/评论弹层的输入贴随在覆盖页，不经此 provider。
final StateProvider<bool> shellDockHiddenProvider =
    StateProvider<bool>((ref) => false);
