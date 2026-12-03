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

/// 时光搜索框的焦点状态。壳层结合当前 tab 和键盘 insets 决定 Dock 是否隐藏。
final StateProvider<bool> timelineSearchFocusedProvider =
    StateProvider<bool>((ref) => false);
